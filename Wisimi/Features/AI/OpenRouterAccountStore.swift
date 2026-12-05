import Foundation
import Observation

nonisolated struct OpenRouterKeyInfo: Codable, Equatable, Sendable {
    let label: String?
    let limit: Double?
    let limitRemaining: Double?
    let limitReset: String?
    let usage: Double?
    let isFreeTier: Bool?

    enum CodingKeys: String, CodingKey {
        case label
        case limit
        case limitRemaining = "limit_remaining"
        case limitReset = "limit_reset"
        case usage
        case isFreeTier = "is_free_tier"
    }

    var summaryText: String {
        var parts: [String] = []
        if let limitRemaining {
            parts.append(String(format: "剩余额度 $%.2f", limitRemaining))
        } else if limit == nil {
            parts.append("无限额 Key")
        }
        if let usage {
            parts.append(String(format: "已用 $%.2f", usage))
        }
        if isFreeTier == true, limitRemaining == nil {
            parts.append("免费层")
        }
        return parts.isEmpty ? "Key 验证通过" : parts.joined(separator: " · ")
    }
}

nonisolated enum OpenRouterAccountValidationState: Equatable, Sendable {
    case idle
    case verifying
    case valid(OpenRouterKeyInfo)
    case invalid(String)
}

@MainActor
@Observable
final class OpenRouterAccountStore {
    static let shared = OpenRouterAccountStore()
    static let credentialDidChangeNotification = Notification.Name("OpenRouterAccountStore.credentialDidChange")

    private static let keyEndpoint = URL(string: "https://openrouter.ai/api/v1/key")!

    private(set) var isConfigured: Bool
    private(set) var credentialRevision = 0
    private(set) var keyInfo: OpenRouterKeyInfo?
    private(set) var validationState: OpenRouterAccountValidationState = .idle

    @ObservationIgnored private let tokenStore: OpenRouterTokenStore
    @ObservationIgnored private let session: URLSession

    init(
        tokenStore: OpenRouterTokenStore? = nil,
        session: URLSession = .shared
    ) {
        let store = tokenStore ?? OpenRouterTokenStore()
        self.tokenStore = store
        self.session = session
        try? store.prepareForBackgroundAccess()
        self.isConfigured = store.isConfigured
    }

    func token() throws -> String? {
        try tokenStore.load()
    }

    func verifyAndSave(candidateToken: String? = nil) async {
        let trimmedCandidate = candidateToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedToken: String
        if let trimmedCandidate, !trimmedCandidate.isEmpty {
            resolvedToken = trimmedCandidate
        } else {
            do {
                guard let stored = try tokenStore.load(), !stored.isEmpty else {
                    validationState = .invalid("请先输入 OpenRouter API Key")
                    return
                }
                resolvedToken = stored
            } catch {
                validationState = .invalid(error.userFacingMessage)
                return
            }
        }

        validationState = .verifying
        do {
            let info = try await fetchKeyInfo(credential: resolvedToken)
            if let trimmedCandidate, !trimmedCandidate.isEmpty {
                try tokenStore.save(trimmedCandidate)
            }
            isConfigured = true
            keyInfo = info
            validationState = .valid(info)
            credentialRevision += 1
            NotificationCenter.default.post(name: Self.credentialDidChangeNotification, object: self)
        } catch let error as OpenRouterAccountError {
            validationState = .invalid(error.localizedDescription)
        } catch {
            validationState = .invalid(error.userFacingMessage)
        }
    }

    func refreshKeyInfoIfConfigured() async {
        guard isConfigured, let stored = try? tokenStore.load(), !stored.isEmpty else { return }
        if let info = try? await fetchKeyInfo(credential: stored) {
            keyInfo = info
            if case .valid = validationState {
                validationState = .valid(info)
            }
        }
    }

    func deleteToken() throws {
        try tokenStore.delete()
        isConfigured = false
        keyInfo = nil
        validationState = .idle
        credentialRevision += 1
        NotificationCenter.default.post(name: Self.credentialDidChangeNotification, object: self)
    }

    func syncFromKeychain() {
        isConfigured = tokenStore.isConfigured
        if !isConfigured {
            keyInfo = nil
            validationState = .idle
        }
        credentialRevision += 1
        NotificationCenter.default.post(name: Self.credentialDidChangeNotification, object: self)
    }

    private func fetchKeyInfo(credential: String) async throws -> OpenRouterKeyInfo {
        var request = URLRequest(url: Self.keyEndpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            throw OpenRouterAccountError.timeout
        } catch {
            throw OpenRouterAccountError.network
        }

        guard let http = response as? HTTPURLResponse else {
            throw OpenRouterAccountError.invalidResponse
        }
        switch http.statusCode {
        case 200..<300:
            break
        case 401, 403:
            throw OpenRouterAccountError.invalidToken
        default:
            throw OpenRouterAccountError.server(http.statusCode)
        }

        do {
            let envelope = try JSONDecoder().decode(KeyInfoEnvelope.self, from: data)
            return envelope.data
        } catch {
            throw OpenRouterAccountError.invalidResponse
        }
    }
}

nonisolated private struct KeyInfoEnvelope: Decodable {
    let data: OpenRouterKeyInfo
}

nonisolated private enum OpenRouterAccountError: LocalizedError {
    case invalidToken
    case timeout
    case network
    case invalidResponse
    case server(Int)

    var errorDescription: String? {
        switch self {
        case .invalidToken: "API Key 无效或已失效"
        case .timeout: "验证超时，请检查网络连接后重试"
        case .network: "网络请求失败，无法连接 OpenRouter"
        case .invalidResponse: "OpenRouter 返回数据异常"
        case .server(let code): "OpenRouter 服务异常（HTTP \(code)）"
        }
    }
}
