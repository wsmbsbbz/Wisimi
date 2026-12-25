import CryptoKit
import Foundation
import os
import OSLog
import WisimiCore

nonisolated struct SubtitleRequestFailure: Error {
    let key: String
    let cause: Error

    static func wrap(_ error: Error, key: String?) -> Error {
        guard let key, BackgroundAIRequestTransport.jobID != nil, !(error is CancellationError) else { return error }
        return SubtitleRequestFailure(key: key, cause: error)
    }
}

nonisolated protocol AIRequestTransport: Sendable {
    func send(_ request: URLRequest, taskKey: String) async throws -> (Data, URLResponse)
    func clearCachedResponse(for taskKey: String) async
    func acknowledgeDelivery(for key: String)
}

extension AIRequestTransport {
    func clearCachedResponse(for taskKey: String) async {}
    func acknowledgeDelivery(for key: String) {}
}

nonisolated struct SubtitleTokenUsage: Equatable {
    let input: Int?
    let output: Int?
    let reasoning: Int?
    let cached: Int?

    private static let logger = Logger(subsystem: "com.wsmbsbbz.wisimi", category: "AISubtitle")

    static func parse(_ data: Data) -> Self? {
        typealias Object = [String: Any]
        let payload: Object?
        do {
            payload = try JSONSerialization.jsonObject(with: data) as? Object
        } catch {
            return nil
        }
        guard let usage = (payload?["usage"] as? Object) ?? (payload?["usageMetadata"] as? Object) else { return nil }

        func count(_ name: String, in object: Object? = usage) -> Int? {
            guard let number = object?[name] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let value = number as? Int, value >= 0 else { return nil }
            return value
        }

        return Self(
            input: count("input_tokens") ?? count("prompt_tokens") ?? count("promptTokenCount"),
            output: count("output_tokens") ?? count("completion_tokens") ?? count("candidatesTokenCount"),
            reasoning: count("reasoning_tokens", in: usage["output_tokens_details"] as? Object)
                ?? count("reasoning_tokens", in: usage["completion_tokens_details"] as? Object)
                ?? count("thoughtsTokenCount"),
            cached: count("cached_tokens", in: usage["input_tokens_details"] as? Object)
                ?? count("cached_tokens", in: usage["prompt_tokens_details"] as? Object)
                ?? count("cachedContentTokenCount")
        )
    }

    static func log(_ data: Data, key: String) {
        let usage = parse(data)
        func value(_ count: Int?) -> String { count.map(String.init) ?? "?" }
        let counts = "input=\(value(usage?.input)) output=\(value(usage?.output)) reasoning=\(value(usage?.reasoning)) cached=\(value(usage?.cached))"
        logger.info("Subtitle tokens request=\(key, privacy: .private(mask: .hash)) \(counts, privacy: .public)")
        DiagnosticLogService.shared.record(
            level: .info,
            category: "AISubtitle",
            message: "Subtitle tokens request=\(DiagnosticRedactor.shortHash(key)) \(counts)"
        )
    }
}

nonisolated struct DirectAIRequestTransport: AIRequestTransport {
    let session: URLSession

    func send(_ request: URLRequest, taskKey: String) async throws -> (Data, URLResponse) {
        let result = try await AISubtitleNetworkSession.performWithTransientRetry(using: session, request: request)
        SubtitleTokenUsage.log(result.0, key: taskKey)
        return result
    }
}

nonisolated final class BackgroundAIRequestTransport: NSObject, AIRequestTransport, URLSessionDataDelegate, Sendable {
    static let sessionIdentifier = "\(Bundle.main.bundleIdentifier ?? "com.wsmbsbbz.wisimi").aiSubtitle.cloud"
    static let shared = BackgroundAIRequestTransport()
    @TaskLocal static var jobID: UUID?

    private static let logger = Logger(subsystem: "com.wsmbsbbz.wisimi", category: "BackgroundAIRequestTransport")

    private struct CachedResponsePayload: Codable {
        let statusCode: Int
        let urlString: String
        let bodyBase64: String
    }

    private struct TaskWaiter: Sendable {
        let attemptID: UUID
        let continuation: CheckedContinuation<(Data, URLResponse), Error>
    }

    private struct TransportState: Sendable {
        var session: URLSession?
        var undelivered: [String: Result<(Data, URLResponse), Error>] = [:]
        var waitersByTaskID: [Int: [TaskWaiter]] = [:]
        var tasksByTaskID: [Int: URLSessionTask] = [:]
        var taskIDByAttempt: [UUID: Int] = [:]
        var cancelledAttempts: Set<UUID> = []
        var cancelledTaskIDs: Set<Int> = []
        var completedTaskIDs: Set<Int> = []
        var taskKeyByTaskID: [Int: String] = [:]
        var responseDataByTaskID: [Int: Data] = [:]
        var requestFilesByTaskID: [Int: URL] = [:]

    }

    private let state = OSAllocatedUnfairLock(initialState: TransportState())
    private let cacheDirectory: URL

    @MainActor private var backgroundCompletions: [() -> Void] = []
    @MainActor private weak var wakingStore: AISubtitleStore?

    var hasInFlightUpload: Bool {
        state.withLock { $0.tasksByTaskID.values.contains { $0.state == .running } }
    }

    init(cacheDirectory: URL? = nil, configuration: URLSessionConfiguration? = nil) {
        self.cacheDirectory = cacheDirectory
            ?? URL.applicationSupportDirectory.appendingPathComponent("AISubtitleBackground", isDirectory: true)
        super.init()
        if let configuration {
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
            state.withLock { $0.session = session }
        }
    }

    func getOrCreateSession() -> URLSession {
        state.withLock { locked in
            if let existing = locked.session {
                return existing
            }
            let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
            config.httpMaximumConnectionsPerHost = 2
            config.isDiscretionary = false
            config.sessionSendsLaunchEvents = true
            config.waitsForConnectivity = true
            config.timeoutIntervalForRequest = 180
            config.timeoutIntervalForResource = 240
            config.allowsCellularAccess = true
            config.allowsConstrainedNetworkAccess = true
            config.allowsExpensiveNetworkAccess = true
            let created = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            locked.session = created
            return created
        }
    }

    private func ensureCacheDirectory() -> URL {
        do {
            try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        } catch {
            Self.logger.error("Failed to create AISubtitleBackground directory: \(error.localizedDescription, privacy: .public)")
        }
        return cacheDirectory
    }

    static func scopedTaskKey(prefix: String, identifier: String) -> String {
        let scoped = (jobID?.uuidString ?? "") + identifier
        let digest = SHA256.hash(data: Data(scoped.utf8))
        let hex = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        return "\(prefix)-\(hex)"
    }

    @MainActor
    func attachBackgroundCompletion(store: AISubtitleStore? = nil, _ completion: @escaping () -> Void) {
        wakingStore = store
        backgroundCompletions.append(completion)
        _ = getOrCreateSession()
    }

    func clearCachedResponse(for taskKey: String) async {
        state.withLock { _ = $0.undelivered.removeValue(forKey: taskKey) }
        Self.removeFileIfExists(cachedResponseURL(for: taskKey))
        Self.removeFileIfExists(pendingResponseURL(for: taskKey))
    }

    func send(_ request: URLRequest, taskKey: String) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        if let response = state.withLock({ $0.undelivered.removeValue(forKey: taskKey) }) {
            return try response.get()
        }
        if let cached = loadResponse(at: cachedResponseURL(for: taskKey), fallbackURL: request.url) { return cached }
        let session = getOrCreateSession()
        let candidates = await session.allTasks
        try Task.checkCancellation()
        let attempt = UUID()
        let file = requestFileURL(for: taskKey, attemptID: attempt)
        try (request.httpBody ?? Data()).write(to: file, options: .atomic)
        var upload = request
        upload.httpBody = nil
        upload.httpBodyStream = nil
        let stripped = upload
        return try await withTaskCancellationHandler {
            defer { state.withLock { _ = $0.cancelledAttempts.remove(attempt) } }
            return try await withCheckedThrowingContinuation { continuation in
                let task = state.withLock { locked -> URLSessionTask? in
                    guard !Task.isCancelled, !locked.cancelledAttempts.contains(attempt) else {
                        continuation.resume(throwing: CancellationError())
                        return nil
                    }
                    if let response = locked.undelivered.removeValue(forKey: taskKey) {
                        continuation.resume(with: response)
                        return nil
                    }
                    let pending = pendingResponseURL(for: taskKey)
                    if let result = loadResponse(at: pending, fallbackURL: request.url) {
                        continuation.resume(returning: result)
                        return nil
                    }
                    if let cached = loadResponse(at: cachedResponseURL(for: taskKey), fallbackURL: request.url) {
                        continuation.resume(returning: cached)
                        return nil
                    }
                    let existing = (Array(locked.tasksByTaskID.values) + candidates).first { task in
                        let id = task.taskIdentifier
                        return Self.identity(task.taskDescription)?.key == taskKey
                            && !locked.cancelledTaskIDs.contains(id)
                            && !locked.completedTaskIDs.contains(id)
                            && task.state != .canceling
                    }
                    let task = existing ?? session.uploadTask(with: stripped, fromFile: file)
                    let id = task.taskIdentifier
                    if existing == nil {
                        task.taskDescription = "\(taskKey):\(attempt.uuidString)"
                        locked.requestFilesByTaskID[id] = file
                    } else {
                        Self.removeFileIfExists(file)
                    }
                    locked.waitersByTaskID[id, default: []].append(TaskWaiter(attemptID: attempt, continuation: continuation))
                    locked.tasksByTaskID[id] = task
                    locked.taskIDByAttempt[attempt] = id
                    locked.taskKeyByTaskID[id] = taskKey
                    return task
                }
                if let task {
                    if task.state == .suspended { task.resume() }
                } else {
                    Self.removeFileIfExists(file)
                }
            }
        } onCancel: {
            self.cancelAttempt(attempt)
        }
    }

    private static func identity(_ description: String?) -> (key: String, attempt: UUID)? {
        guard let parts = description?.split(separator: ":"), parts.count == 2,
              let attempt = UUID(uuidString: String(parts[1])) else { return nil }
        return (String(parts[0]), attempt)
    }

    private func cancelAttempt(_ attempt: UUID) {
        let task = state.withLock { locked -> URLSessionTask? in
            guard let id = locked.taskIDByAttempt.removeValue(forKey: attempt) else {
                locked.cancelledAttempts.insert(attempt)
                return nil
            }
            guard var waiters = locked.waitersByTaskID[id], let index = waiters.firstIndex(where: { $0.attemptID == attempt }) else { return nil }
            waiters.remove(at: index).continuation.resume(throwing: CancellationError())
            locked.waitersByTaskID[id] = waiters
            guard waiters.isEmpty else { return nil }
            locked.cancelledTaskIDs.insert(id)
            return locked.tasksByTaskID[id]
        }
        task?.cancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        if totalBytesExpectedToSend > 0, totalBytesSent > totalBytesExpectedToSend {
            let msg = "检测到重复上传，停止任务 \(task.taskIdentifier)"
            Self.logger.error("\(msg, privacy: .public)")
            DiagnosticLogService.shared.record(level: .error, category: "BackgroundAIRequestTransport", message: msg)
            state.withLock { _ = $0.cancelledTaskIDs.insert(task.taskIdentifier) }
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        appendReceivedData(data, forTaskID: dataTask.taskIdentifier)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        handleCompletedTask(
            taskID: task.taskIdentifier,
            taskDescription: task.taskDescription,
            response: task.response,
            error: error
        )
    }

    func appendReceivedData(_ data: Data, forTaskID taskID: Int) {
        state.withLock { locked in
            locked.responseDataByTaskID[taskID, default: Data()].append(data)
        }
    }

    func handleCompletedTask(
        taskID: Int,
        taskDescription: String?,
        response: URLResponse?,
        error: Error?
    ) {
        let identity = Self.identity(taskDescription)
        let (data, reqFile, waiters, wasCancelled, didProcess): (
            Data, URL?, [TaskWaiter], Bool, Bool
        ) = state.withLock { locked in
            guard locked.completedTaskIDs.insert(taskID).inserted else {
                locked.cancelledTaskIDs.remove(taskID)
                return (Data(), nil, [], false, false)
            }
            let cancelled = locked.cancelledTaskIDs.remove(taskID) != nil
            locked.tasksByTaskID.removeValue(forKey: taskID)
            let key = locked.taskKeyByTaskID.removeValue(forKey: taskID) ?? identity?.key
            let collected = locked.responseDataByTaskID.removeValue(forKey: taskID) ?? Data()
            let fileURL = locked.requestFilesByTaskID.removeValue(forKey: taskID)
            let pendingWaiters = locked.waitersByTaskID.removeValue(forKey: taskID) ?? []
            for waiter in pendingWaiters {
                locked.taskIDByAttempt.removeValue(forKey: waiter.attemptID)
            }
            if !cancelled, error == nil, let key, let http = response as? HTTPURLResponse,
               (200..<300).contains(http.statusCode), Self.isReusable(collected, key: key) {
                saveResponse(data: collected, response: http, to: cachedResponseURL(for: key))
            } else if !cancelled, let key {
                if let error, pendingWaiters.isEmpty {
                    locked.undelivered[key] = .failure(error)
                } else if error == nil, let http = response as? HTTPURLResponse {
                    saveResponse(data: collected, response: http, to: pendingResponseURL(for: key))
                }
            }
            return (collected, fileURL, pendingWaiters, cancelled, true)
        }
        guard didProcess else { return }

        if error == nil, let identity {
            SubtitleTokenUsage.log(data, key: identity.key)
        }
        if let file = reqFile ?? identity.map({ requestFileURL(for: $0.key, attemptID: $0.attempt) }) {
            Self.removeFileIfExists(file)
        }

        if let error {
            let nsError = error as NSError
            let isURLCancelled = nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
            let thrownError: Error = (wasCancelled && isURLCancelled) ? CancellationError() : error
            for waiter in waiters {
                waiter.continuation.resume(throwing: thrownError)
            }
            return
        }

        guard let http = response as? HTTPURLResponse else {
            let resolvedResponse = response ?? URLResponse()
            for waiter in waiters {
                waiter.continuation.resume(returning: (data, resolvedResponse))
            }
            return
        }

        for waiter in waiters {
            waiter.continuation.resume(returning: (data, http))
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            let completions = self.backgroundCompletions
            self.backgroundCompletions.removeAll()
            if let store = self.wakingStore, !completions.isEmpty {
                self.wakingStore = nil
                store.resumeSystemSuspended()
                store.startProcessingIfNeeded()
                store.backgroundExecutor.ensureGraceWindowIfNeeded()
                let deadline = ContinuousClock.now.advanced(by: .seconds(20))
                while store.processingTask != nil, !self.hasInFlightUpload, ContinuousClock.now < deadline {
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { break }
                }
            }
            for completion in completions { completion() }
        }
    }

    private func requestFileURL(for taskKey: String, attemptID: UUID) -> URL {
        ensureCacheDirectory().appendingPathComponent("\(sanitizedFileKey(taskKey)).\(attemptID.uuidString).req.json")
    }

    private func cachedResponseURL(for taskKey: String) -> URL {
        ensureCacheDirectory().appendingPathComponent("\(sanitizedFileKey(taskKey)).resp.json")
    }

    private func sanitizedFileKey(_ raw: String) -> String {
        raw.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
    }

    private static func isReusable(_ data: Data, key: String) -> Bool {
        let parts = key.split(separator: "-")
        guard parts.count >= 4, let wire = AIWireProtocol(rawValue: String(parts[1])) else { return false }
        do {
            switch parts[0] {
            case "tr":
                let items = try CloudTranslationEngine.parseTranslationResponse(data: data)
                guard let count = Int(parts[2]), items.count == count else { return false }
                return (0..<count).allSatisfy { index in
                    guard let text = items[index] else { return false }
                    return !text.isEmpty && !RefusalDetector.isRefusalText(text)
                }
            case "mm":
                _ = try OpenAICompatibleAudioWireAdapter.parseResponse(data: data, expectTranslation: parts[2] == "zh")
                return true
            default: return false
            }
        } catch {
            return false
        }
    }

    private static func removeFileIfExists(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            logger.debug("Failed to remove temporary background file \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    func acknowledgeDelivery(for key: String) {
        Self.removeFileIfExists(pendingResponseURL(for: key))
    }

    private func pendingResponseURL(for key: String) -> URL {
        ensureCacheDirectory().appendingPathComponent("\(sanitizedFileKey(key)).pending.json")
    }

    private func saveResponse(data: Data, response: HTTPURLResponse, to url: URL) {
        let payload = CachedResponsePayload(
            statusCode: response.statusCode,
            urlString: response.url?.absoluteString ?? "",
            bodyBase64: data.base64EncodedString()
        )
        do {
            let encoded = try JSONEncoder().encode(payload)
            try encoded.write(to: url, options: .atomic)
        } catch {
            Self.logger.debug("Failed to persist background response cache for \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    private func loadResponse(at url: URL, fallbackURL: URL?) -> (Data, URLResponse)? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let raw = try Data(contentsOf: url)
            let payload = try JSONDecoder().decode(CachedResponsePayload.self, from: raw)
            guard let body = Data(base64Encoded: payload.bodyBase64),
                  let responseURL = (payload.urlString.isEmpty ? nil : URL(string: payload.urlString)) ?? fallbackURL,
                  let response = HTTPURLResponse(
                      url: responseURL,
                      statusCode: payload.statusCode,
                      httpVersion: "HTTP/1.1",
                      headerFields: nil
                  ) else {
                return nil
            }
            return (body, response)
        } catch {
            Self.logger.debug("Failed to read background response cache for \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}
