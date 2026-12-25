import Foundation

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
            return try await Task.detached(priority: .userInitiated) {
                if let maxBytes {
                    let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
                    if let size, size > maxBytes {
                        throw DataLoadError.fileTooLarge(limitBytes: maxBytes)
                    }
                    let handle = try FileHandle(forReadingFrom: url)
                    defer { try? handle.close() }
                    let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
                    guard data.count <= maxBytes else {
                        throw DataLoadError.fileTooLarge(limitBytes: maxBytes)
                    }
                    return data
                }
                return try Data(contentsOf: url, options: .mappedIfSafe)
            }.value
        }
        return try await loadRemote(from: url, session: session, maxBytes: maxBytes) { status in
            URLError(status == 401 ? .userAuthenticationRequired : .badServerResponse)
        }
    }

    nonisolated static func loadRemote(
        from url: URL,
        session: URLSession,
        maxBytes: Int?,
        statusError: @Sendable (Int) -> Error
    ) async throws -> Data {
        guard let maxBytes else {
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse else {
                throw URLError(.badServerResponse)
            }
            guard (200..<300).contains(http.statusCode) else {
                throw statusError(http.statusCode)
            }
            return data
        }

        let (bytes, response) = try await session.bytes(from: url)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw statusError(http.statusCode)
        }
        if response.expectedContentLength > Int64(maxBytes) {
            throw DataLoadError.fileTooLarge(limitBytes: maxBytes)
        }
        var data = Data()
        if response.expectedContentLength > 0 {
            data.reserveCapacity(Swift.min(Int(response.expectedContentLength), maxBytes))
        }
        for try await byte in bytes {
            if data.count >= maxBytes {
                throw DataLoadError.fileTooLarge(limitBytes: maxBytes)
            }
            data.append(byte)
        }
        return data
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
