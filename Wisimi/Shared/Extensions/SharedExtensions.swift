import Foundation

extension Data {
    /// Loads bytes from a local file URL off the main actor or from an HTTP(S) URL with status validation.
    nonisolated static func load(from url: URL, session: URLSession = .shared) async throws -> Data {
        if url.isFileURL {
            return try await Task.detached(priority: .userInitiated) {
                try Data(contentsOf: url, options: .mappedIfSafe)
            }.value
        }
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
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
