import Foundation
import os

nonisolated enum DataLoadError: LocalizedError, Equatable {
    case fileTooLarge(limitBytes: Int)

    var errorDescription: String? {
        switch self {
        case .fileTooLarge(let limitBytes):
            if limitBytes >= 1_000_000 {
                return "文件超过 \(limitBytes / 1_000_000) MB，暂不支持加载。"
            }
            return "文件超过 \(max(limitBytes / 1_000, 1)) KB，暂不支持加载。"
        }
    }
}

extension Data {
    /// Loads bytes from a local file URL off the main actor or from an HTTP(S) URL with status validation and optional byte cap.
    nonisolated static func load(
        from url: URL,
        session: URLSession = .shared,
        maxBytes: Int? = nil
    ) async throws -> Data {
        if url.isFileURL {
            try Task.checkCancellation()
            let task = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                if let maxBytes {
                    guard maxBytes >= 0 else {
                        throw DataLoadError.fileTooLarge(limitBytes: maxBytes)
                    }
                    let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
                    if let size, size > maxBytes {
                        throw DataLoadError.fileTooLarge(limitBytes: maxBytes)
                    }
                    try Task.checkCancellation()
                    let handle = try FileHandle(forReadingFrom: url)
                    defer { try? handle.close() }
                    let readLimit = maxBytes == Int.max ? Int.max : maxBytes + 1
                    let data = try handle.read(upToCount: readLimit) ?? Data()
                    try Task.checkCancellation()
                    guard data.count <= maxBytes else {
                        throw DataLoadError.fileTooLarge(limitBytes: maxBytes)
                    }
                    return data
                }
                return try Data(contentsOf: url, options: .mappedIfSafe)
            }
            return try await withTaskCancellationHandler {
                do {
                    let data = try await task.value
                    try Task.checkCancellation()
                    return data
                } catch {
                    try Task.checkCancellation()
                    throw error
                }
            } onCancel: {
                task.cancel()
            }
        }
        return try await loadRemote(from: url, session: session, maxBytes: maxBytes) { status in
            URLError(status == 401 ? .userAuthenticationRequired : .badServerResponse)
        }
    }

    nonisolated static func loadRemote(
        from url: URL,
        session: URLSession,
        maxBytes: Int?,
        statusError: @Sendable @escaping (Int) -> Error
    ) async throws -> Data {
        let config = session.configuration.copy() as? URLSessionConfiguration ?? .default
        let loader = BoundedRemoteDataLoader(
            maxBytes: maxBytes,
            statusError: statusError
        )
        return try await loader.load(from: url, configuration: config)
    }
}

nonisolated private struct LoaderState: Sendable {
    var buffer = Data()
    var continuation: CheckedContinuation<Data, Error>?
    var activeTask: URLSessionDataTask?
    var finished = false
}

nonisolated private final class BoundedRemoteDataLoader: NSObject, URLSessionDataDelegate {
    private let maxBytes: Int?
    private let statusError: @Sendable (Int) -> Error
    private let state = OSAllocatedUnfairLock(initialState: LoaderState())

    init(
        maxBytes: Int?,
        statusError: @Sendable @escaping (Int) -> Error
    ) {
        self.maxBytes = maxBytes
        self.statusError = statusError
    }

    func load(from url: URL, configuration: URLSessionConfiguration) async throws -> Data {
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let task = session.dataTask(with: url)
                let alreadyFinished = state.withLock { current in
                    if current.finished {
                        return true
                    }
                    current.continuation = continuation
                    current.activeTask = task
                    return false
                }
                if alreadyFinished {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                task.resume()
            }
        } onCancel: {
            let task = state.withLock { $0.activeTask }
            task?.cancel()
            complete(with: .failure(CancellationError()))
        }
    }

    private func complete(with result: Result<Data, Error>) {
        let cont: CheckedContinuation<Data, Error>? = state.withLock { current in
            guard !current.finished else { return nil }
            current.finished = true
            current.buffer = Data()
            let saved = current.continuation
            current.continuation = nil
            current.activeTask = nil
            return saved
        }
        cont?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            complete(with: .failure(URLError(.badServerResponse)))
            return
        }
        guard (200..<300).contains(http.statusCode) else {
            completionHandler(.cancel)
            complete(with: .failure(statusError(http.statusCode)))
            return
        }
        if let maxBytes, response.expectedContentLength > Int64(maxBytes) {
            completionHandler(.cancel)
            complete(with: .failure(DataLoadError.fileTooLarge(limitBytes: maxBytes)))
            return
        }
        if let maxBytes, response.expectedContentLength > 0 {
            let reserve = Swift.min(Int(response.expectedContentLength), maxBytes)
            state.withLock { current in
                current.buffer.reserveCapacity(reserve)
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let exceeded: Bool = state.withLock { current in
            guard !current.finished else { return false }
            if let maxBytes, current.buffer.count + data.count > maxBytes {
                return true
            }
            current.buffer.append(data)
            return false
        }
        if exceeded, let maxBytes {
            dataTask.cancel()
            complete(with: .failure(DataLoadError.fileTooLarge(limitBytes: maxBytes)))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            complete(with: .failure(error))
            return
        }
        let contAndData: (CheckedContinuation<Data, Error>, Data)? = state.withLock { current in
            guard !current.finished, let cont = current.continuation else { return nil }
            current.finished = true
            let result = current.buffer
            current.buffer = Data()
            current.continuation = nil
            current.activeTask = nil
            return (cont, result)
        }
        if let (cont, data) = contAndData {
            cont.resume(returning: data)
        }
    }
}

extension Double {
    nonisolated var formattedDuration: String {
        guard isFinite, self >= 0, self < Double(Int.max) - 1 else { return "0m 0s" }
        let totalSeconds = Int(rounded())
        let hours = totalSeconds / 3600
        let minutes = totalSeconds % 3600 / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        return "\(minutes)m \(seconds)s"
    }
}

extension Optional where Wrapped == Double {
    nonisolated var formattedDuration: String {
        self?.formattedDuration ?? "-"
    }
}

extension Int64 {
    nonisolated var formattedFileSize: String {
        guard self > 0 else { return "0 KB" }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false
        return formatter.string(fromByteCount: self)
    }
}

nonisolated extension Error {
    var userFacingMessage: String {
        if self is DecodingError { return "服务器返回的数据无法识别，请稍后重试" }
        guard let error = self as? URLError else { return localizedDescription }
        switch error.code {
        case .notConnectedToInternet: return "网络未连接，请检查网络后重试"
        case .timedOut: return "请求超时，请稍后重试"
        case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
            return "暂时无法连接服务器，请稍后重试"
        case .networkConnectionLost: return "网络连接中断，请重试"
        default: return localizedDescription
        }
    }
}
