import CryptoKit
import Foundation
import os
import OSLog
import WisimiCore

nonisolated protocol OpenRouterRequestTransport: Sendable {
    func send(_ request: URLRequest, taskKey: String) async throws -> (Data, URLResponse)
    func clearCachedResponse(for taskKey: String) async
}

extension OpenRouterRequestTransport {
    func clearCachedResponse(for taskKey: String) async {}
}

nonisolated struct DirectOpenRouterTransport: OpenRouterRequestTransport {
    let session: URLSession

    func send(_ request: URLRequest, taskKey: String) async throws -> (Data, URLResponse) {
        try await AISubtitleNetworkSession.performWithTransientRetry(using: session, request: request)
    }
}

nonisolated final class BackgroundOpenRouterTransport: NSObject, OpenRouterRequestTransport, URLSessionDataDelegate, Sendable {
    static let sessionIdentifier = "\(Bundle.main.bundleIdentifier ?? "com.wsmbsbbz.wisimi").aiSubtitle.openRouter"
    static let shared = BackgroundOpenRouterTransport()

    private static let logger = Logger(subsystem: "com.wsmbsbbz.wisimi", category: "OpenRouterBackgroundTransport")

    private struct CachedResponsePayload: Codable {
        let statusCode: Int
        let urlString: String
        let bodyBase64: String
    }

    private struct TransportState: Sendable {
        var session: URLSession?
        var continuationsByTaskID: [Int: CheckedContinuation<(Data, URLResponse), Error>] = [:]
        var activeTasksByAttempt: [UUID: URLSessionTask] = [:]
        var taskIDByAttempt: [UUID: Int] = [:]
        var cancelledAttempts: Set<UUID> = []
        var taskKeyByTaskID: [Int: String] = [:]
        var responseDataByTaskID: [Int: Data] = [:]
        var requestFilesByTaskID: [Int: URL] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: TransportState())
    private let cacheDirectory: URL

    @MainActor var backgroundCompletion: (() -> Void)?

    init(cacheDirectory: URL? = nil) {
        self.cacheDirectory = cacheDirectory
            ?? URL.applicationSupportDirectory.appendingPathComponent("AISubtitleBackground", isDirectory: true)
        super.init()
    }

    private func getOrCreateSession() -> URLSession {
        state.withLock { locked in
            if let existing = locked.session {
                return existing
            }
            let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
            config.isDiscretionary = false
            config.sessionSendsLaunchEvents = true
            config.waitsForConnectivity = true
            config.timeoutIntervalForRequest = 180
            config.timeoutIntervalForResource = 600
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
        let digest = SHA256.hash(data: Data(identifier.utf8))
        let hex = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        return "\(prefix)-\(hex)"
    }

    @MainActor
    func attachBackgroundCompletion(_ completion: @escaping () -> Void) {
        backgroundCompletion = completion
        _ = getOrCreateSession()
    }

    func clearCachedResponse(for taskKey: String) async {
        Self.removeFileIfExists(cachedResponseURL(for: taskKey))
    }

    func send(_ request: URLRequest, taskKey: String) async throws -> (Data, URLResponse) {
        if let cached = loadCachedResponse(for: taskKey, fallbackURL: request.url) {
            Self.logger.debug("Reused persisted background OpenRouter response for \(taskKey, privacy: .public)")
            return cached
        }

        try Task.checkCancellation()

        let attemptID = UUID()
        let reqFileURL = requestFileURL(for: taskKey, attemptID: attemptID)
        let bodyData = request.httpBody ?? Data()
        try bodyData.write(to: reqFileURL, options: .atomic)

        var strippedRequest = request
        strippedRequest.httpBody = nil
        strippedRequest.httpBodyStream = nil

        let activeSession = getOrCreateSession()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let preCancelled = state.withLock { locked -> Bool in
                    if locked.cancelledAttempts.remove(attemptID) != nil || Task.isCancelled {
                        return true
                    }
                    let task = activeSession.uploadTask(with: strippedRequest, fromFile: reqFileURL)
                    task.taskDescription = taskKey
                    let taskID = task.taskIdentifier
                    locked.continuationsByTaskID[taskID] = continuation
                    locked.activeTasksByAttempt[attemptID] = task
                    locked.taskIDByAttempt[attemptID] = taskID
                    locked.taskKeyByTaskID[taskID] = taskKey
                    locked.responseDataByTaskID[taskID] = Data()
                    locked.requestFilesByTaskID[taskID] = reqFileURL
                    task.resume()
                    return false
                }
                if preCancelled {
                    Self.removeFileIfExists(reqFileURL)
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let (taskToCancel, cancelledContinuation) = state.withLock { locked -> (URLSessionTask?, CheckedContinuation<(Data, URLResponse), Error>?) in
                guard let taskID = locked.taskIDByAttempt.removeValue(forKey: attemptID) else {
                    locked.cancelledAttempts.insert(attemptID)
                    return (nil, nil)
                }
                let task = locked.activeTasksByAttempt.removeValue(forKey: attemptID)
                let cont = locked.continuationsByTaskID.removeValue(forKey: taskID)
                return (task, cont)
            }
            taskToCancel?.cancel()
            Self.removeFileIfExists(reqFileURL)
            cancelledContinuation?.resume(throwing: CancellationError())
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
        let (taskKey, data, reqFile, continuation): (String?, Data, URL?, CheckedContinuation<(Data, URLResponse), Error>?) = state.withLock { locked in
            let key = locked.taskKeyByTaskID.removeValue(forKey: taskID) ?? taskDescription
            let collected = locked.responseDataByTaskID.removeValue(forKey: taskID) ?? Data()
            let fileURL = locked.requestFilesByTaskID.removeValue(forKey: taskID)
            let cont = locked.continuationsByTaskID.removeValue(forKey: taskID)
            if let attemptID = locked.taskIDByAttempt.first(where: { $0.value == taskID })?.key {
                locked.taskIDByAttempt.removeValue(forKey: attemptID)
                locked.activeTasksByAttempt.removeValue(forKey: attemptID)
            }
            return (key, collected, fileURL, cont)
        }

        if let reqFile {
            Self.removeFileIfExists(reqFile)
        } else if let taskKey {
            removeOrphanedRequestFiles(for: taskKey)
        }

        if let error {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                continuation?.resume(throwing: CancellationError())
            } else {
                continuation?.resume(throwing: error)
            }
            return
        }

        guard let http = response as? HTTPURLResponse else {
            continuation?.resume(returning: (data, response ?? URLResponse()))
            return
        }

        if let taskKey, (200..<300).contains(http.statusCode) {
            saveCachedResponse(data: data, response: http, for: taskKey)
        }
        continuation?.resume(returning: (data, http))
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            let completion = self.backgroundCompletion
            self.backgroundCompletion = nil
            completion?()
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

    private func removeOrphanedRequestFiles(for taskKey: String) {
        let prefix = "\(sanitizedFileKey(taskKey))."
        do {
            let files = try FileManager.default.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: nil)
            for file in files where file.lastPathComponent.hasPrefix(prefix) && file.lastPathComponent.hasSuffix(".req.json") {
                Self.removeFileIfExists(file)
            }
        } catch {
            Self.logger.debug("Failed to scan orphaned request files: \(error.localizedDescription, privacy: .public)")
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

    private func saveCachedResponse(data: Data, response: HTTPURLResponse, for taskKey: String) {
        let payload = CachedResponsePayload(
            statusCode: response.statusCode,
            urlString: response.url?.absoluteString ?? OpenRouterMultimodalSubtitleEngine.endpoint.absoluteString,
            bodyBase64: data.base64EncodedString()
        )
        do {
            let encoded = try JSONEncoder().encode(payload)
            try encoded.write(to: cachedResponseURL(for: taskKey), options: .atomic)
        } catch {
            Self.logger.debug("Failed to persist background response cache for \(taskKey, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    private func loadCachedResponse(for taskKey: String, fallbackURL: URL?) -> (Data, URLResponse)? {
        let url = cachedResponseURL(for: taskKey)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let raw = try Data(contentsOf: url)
            let payload = try JSONDecoder().decode(CachedResponsePayload.self, from: raw)
            guard let body = Data(base64Encoded: payload.bodyBase64),
                  let responseURL = URL(string: payload.urlString) ?? fallbackURL,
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
            Self.logger.debug("Failed to read background response cache for \(taskKey, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}
