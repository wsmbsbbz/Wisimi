import Foundation
import Observation
import OSLog
import WisimiCore

nonisolated struct AIProviderKeyInfo: Codable, Equatable, Sendable {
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

nonisolated enum AIProviderValidationState: Equatable, Sendable {
    case idle
    case verifying
    case valid(summary: String, keyInfo: AIProviderKeyInfo?)
    case needsChatProbe(String)
    case invalid(String)
}

nonisolated struct AIProviderStoredConfig: Codable, Equatable, Sendable {
    var activeProviderID: AIProviderID
    var customBaseURLString: String
    var customWireProtocol: AIWireProtocol

    enum CodingKeys: String, CodingKey {
        case activeProviderID
        case customBaseURLString
        case customWireProtocol
    }

    init(
        activeProviderID: AIProviderID,
        customBaseURLString: String,
        customWireProtocol: AIWireProtocol = .openAICompatible
    ) {
        self.activeProviderID = activeProviderID
        self.customBaseURLString = customBaseURLString
        self.customWireProtocol = Self.normalizedCustomProtocol(customWireProtocol)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        activeProviderID = try container.decodeIfPresent(AIProviderID.self, forKey: .activeProviderID) ?? .openRouter
        customBaseURLString = try container.decodeIfPresent(String.self, forKey: .customBaseURLString) ?? ""
        let decodedProtocol = try container.decodeIfPresent(AIWireProtocol.self, forKey: .customWireProtocol) ?? .openAICompatible
        customWireProtocol = Self.normalizedCustomProtocol(decodedProtocol)
    }

    static func normalizedCustomProtocol(_ wireProtocol: AIWireProtocol) -> AIWireProtocol {
        wireProtocol == .openRouter ? .openAICompatible : wireProtocol
    }

    static let `default` = AIProviderStoredConfig(
        activeProviderID: .openRouter,
        customBaseURLString: "",
        customWireProtocol: .openAICompatible
    )
}

@MainActor
@Observable
final class AIProviderAccountStore {
    static let shared = AIProviderAccountStore()
    static let credentialDidChangeNotification = Notification.Name("AIProviderAccountStore.credentialDidChange")
    private static let logger = Logger(subsystem: "com.wsmbsbbz.wisimi", category: "AIProviderAccountStore")

    private(set) var activeProviderID: AIProviderID
    private(set) var customBaseURLString: String
    private(set) var customWireProtocol: AIWireProtocol
    private(set) var credentialRevision = 0
    private(set) var keyInfo: AIProviderKeyInfo?
    private(set) var validationState: AIProviderValidationState = .idle

    @ObservationIgnored private let credentialStore: AICredentialStore
    @ObservationIgnored private let session: URLSession
    @ObservationIgnored private let configURL: URL

    init(
        credentialStore: AICredentialStore? = nil,
        session: URLSession = .shared,
        configURL: URL? = nil
    ) {
        let store = credentialStore ?? AICredentialStore()
        let resolvedConfigURL = configURL
            ?? URL.applicationSupportDirectory.appendingPathComponent("AIProviderConfig.json")
        self.credentialStore = store
        self.session = session
        self.configURL = resolvedConfigURL

        let restored = Self.loadConfig(from: resolvedConfigURL)
        self.activeProviderID = restored.activeProviderID
        self.customBaseURLString = restored.customBaseURLString
        self.customWireProtocol = restored.customWireProtocol

        do {
            try store.prepareForBackgroundAccess()
        } catch {
            Self.logger.debug("Background Keychain prep skipped: \(error.localizedDescription, privacy: .public)")
        }
    }

    var activeProfile: AIProviderProfile {
        profile(for: activeProviderID)
    }

    var isActiveConfigured: Bool {
        isConfigured(for: activeProviderID)
    }

    func profile(for providerID: AIProviderID) -> AIProviderProfile {
        switch providerID {
        case .openRouter:
            return .openRouterDefault
        case .customOpenAI:
            do {
                return try AIProviderProfile.customOpenAI(
                    baseURLString: customBaseURLString,
                    wireProtocol: customWireProtocol
                )
            } catch {
                var fallbackComponents = URLComponents()
                fallbackComponents.scheme = "https"
                fallbackComponents.host = "unconfigured.invalid"
                fallbackComponents.path = "/v1"
                let fallbackURL = fallbackComponents.url ?? URL(fileURLWithPath: "/")
                return AIProviderProfile(
                    id: .customOpenAI,
                    displayName: AIProviderID.customOpenAI.displayName,
                    wireProtocol: customWireProtocol,
                    baseURL: fallbackURL
                )
            }
        }
    }

    func isConfigured(for providerID: AIProviderID) -> Bool {
        guard credentialStore.isConfigured(for: providerID) else { return false }
        if providerID == .customOpenAI {
            do {
                _ = try AIProviderProfile.customOpenAI(baseURLString: customBaseURLString)
                return true
            } catch {
                return false
            }
        }
        return true
    }

    func token(for providerID: AIProviderID? = nil) throws -> String? {
        try credentialStore.load(for: providerID ?? activeProviderID)
    }

    func activeAPIKeyOrNil() -> String? {
        do {
            return try token(for: activeProviderID)
        } catch {
            Self.logger.debug("Read active API key failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func resolvedActiveEndpoint() throws -> AIResolvedEndpoint {
        try resolvedEndpoint(for: activeProviderID)
    }

    func resolvedEndpoint(for providerID: AIProviderID) throws -> AIResolvedEndpoint {
        let resolvedProfile: AIProviderProfile
        switch providerID {
        case .openRouter:
            resolvedProfile = .openRouterDefault
        case .customOpenAI:
            resolvedProfile = try AIProviderProfile.customOpenAI(
                baseURLString: customBaseURLString,
                wireProtocol: customWireProtocol
            )
        }
        guard let rawToken = try credentialStore.load(for: providerID),
              !rawToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AISubtitleError.cloudCredentialMissing
        }
        return try AIResolvedEndpoint(profile: resolvedProfile, apiKey: rawToken)
    }

    func selectProvider(_ providerID: AIProviderID) {
        guard activeProviderID != providerID else { return }
        activeProviderID = providerID
        validationState = .idle
        persistConfig()
        notifyCredentialChange()
    }

    func selectCustomWireProtocol(_ wireProtocol: AIWireProtocol) {
        let normalized = AIProviderStoredConfig.normalizedCustomProtocol(wireProtocol)
        guard customWireProtocol != normalized else { return }
        customWireProtocol = normalized
        validationState = .idle
        persistConfig()
        notifyCredentialChange()
    }

    func verifyAndSave(
        providerID: AIProviderID? = nil,
        baseURLString: String? = nil,
        wireProtocol: AIWireProtocol? = nil,
        candidateToken: String? = nil
    ) async {
        let targetProvider = providerID ?? activeProviderID
        let resolvedToken: String
        let hasNewToken: Bool

        let trimmedCandidate = candidateToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedCandidate, !trimmedCandidate.isEmpty {
            resolvedToken = trimmedCandidate
            hasNewToken = true
        } else {
            do {
                guard let stored = try credentialStore.load(for: targetProvider), !stored.isEmpty else {
                    validationState = .invalid("请先输入 \(targetProvider.displayName) API Key")
                    return
                }
                resolvedToken = stored
                hasNewToken = false
            } catch {
                validationState = .invalid(error.userFacingMessage)
                return
            }
        }

        validationState = .verifying
        do {
            switch targetProvider {
            case .openRouter:
                let info = try await fetchOpenRouterKeyInfo(credential: resolvedToken)
                if hasNewToken {
                    try credentialStore.save(resolvedToken, for: .openRouter)
                }
                activeProviderID = .openRouter
                keyInfo = info
                validationState = .valid(summary: info.summaryText, keyInfo: info)
                persistConfig()
                notifyCredentialChange()

            case .customOpenAI:
                let rawURL = baseURLString ?? customBaseURLString
                let resolvedProtocol = AIProviderStoredConfig.normalizedCustomProtocol(wireProtocol ?? customWireProtocol)
                let validatedProfile = try AIProviderProfile.customOpenAI(
                    baseURLString: rawURL,
                    wireProtocol: resolvedProtocol
                )
                let modelCount = try await validateCustomModelsEndpoint(
                    profile: validatedProfile,
                    credential: resolvedToken
                )
                if hasNewToken {
                    try credentialStore.save(resolvedToken, for: .customOpenAI)
                }
                customBaseURLString = validatedProfile.baseURL.absoluteString
                customWireProtocol = resolvedProtocol
                activeProviderID = .customOpenAI
                let summary = modelCount > 0 ? "连接成功（发现 \(modelCount) 个模型）" : "连接成功"
                validationState = .valid(summary: summary, keyInfo: nil)
                persistConfig()
                notifyCredentialChange()
            }
        } catch let error as AIProviderConfigError {
            validationState = .invalid(error.localizedDescription)
        } catch let error as AIProviderAccountError {
            if case .modelsEndpointUnavailable(let statusCode) = error {
                validationState = .needsChatProbe(
                    "该端点未开放 /models 验证接口（HTTP \(statusCode)），请确认模型名称后使用最小请求测试。"
                )
            } else {
                validationState = .invalid(error.localizedDescription)
            }
        } catch {
            validationState = .invalid(error.userFacingMessage)
        }
    }

    func probeChatCompletion(
        baseURLString: String,
        wireProtocol: AIWireProtocol? = nil,
        candidateToken: String?,
        modelID: String
    ) async {
        let trimmedModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            validationState = .invalid("请先填写用于测试的模型 ID")
            return
        }

        let resolvedToken: String
        let hasNewToken: Bool
        let trimmedCandidate = candidateToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedCandidate, !trimmedCandidate.isEmpty {
            resolvedToken = trimmedCandidate
            hasNewToken = true
        } else {
            do {
                guard let stored = try credentialStore.load(for: .customOpenAI), !stored.isEmpty else {
                    validationState = .invalid("请先输入 API Key")
                    return
                }
                resolvedToken = stored
                hasNewToken = false
            } catch {
                validationState = .invalid(error.userFacingMessage)
                return
            }
        }

        validationState = .verifying
        do {
            let resolvedProtocol = AIProviderStoredConfig.normalizedCustomProtocol(wireProtocol ?? customWireProtocol)
            let validatedProfile = try AIProviderProfile.customOpenAI(
                baseURLString: baseURLString,
                wireProtocol: resolvedProtocol
            )
            try await sendMinimalChatProbe(
                profile: validatedProfile,
                credential: resolvedToken,
                modelID: trimmedModel
            )
            if hasNewToken {
                try credentialStore.save(resolvedToken, for: .customOpenAI)
            }
            customBaseURLString = validatedProfile.baseURL.absoluteString
            customWireProtocol = resolvedProtocol
            activeProviderID = .customOpenAI
            validationState = .valid(summary: "最小请求测试通过，已保存配置", keyInfo: nil)
            persistConfig()
            notifyCredentialChange()
        } catch let error as AIProviderConfigError {
            validationState = .invalid(error.localizedDescription)
        } catch let error as AIProviderAccountError {
            validationState = .invalid(error.localizedDescription)
        } catch {
            validationState = .invalid(error.userFacingMessage)
        }
    }

    func refreshKeyInfoIfConfigured() async {
        guard activeProviderID == .openRouter,
              isConfigured(for: .openRouter) else { return }
        do {
            guard let stored = try credentialStore.load(for: .openRouter), !stored.isEmpty else { return }
            let info = try await fetchOpenRouterKeyInfo(credential: stored)
            keyInfo = info
            if case .valid = validationState {
                validationState = .valid(summary: info.summaryText, keyInfo: info)
            }
        } catch {
            Self.logger.debug("Refresh OpenRouter key info skipped: \(error.localizedDescription, privacy: .public)")
        }
    }

    func removeToken(for providerID: AIProviderID? = nil) {
        do {
            try deleteToken(for: providerID)
        } catch {
            validationState = .invalid(error.userFacingMessage)
        }
    }

    func deleteToken(for providerID: AIProviderID? = nil) throws {
        let targetProvider = providerID ?? activeProviderID
        try credentialStore.delete(for: targetProvider)
        if targetProvider == .openRouter {
            keyInfo = nil
        }
        validationState = .idle
        notifyCredentialChange()
    }

    func syncFromKeychain() {
        if !isConfigured(for: .openRouter) {
            keyInfo = nil
        }
        validationState = .idle
        notifyCredentialChange()
    }

    private func notifyCredentialChange() {
        credentialRevision += 1
        NotificationCenter.default.post(name: Self.credentialDidChangeNotification, object: self)
    }

    private func persistConfig() {
        let snapshot = AIProviderStoredConfig(
            activeProviderID: activeProviderID,
            customBaseURLString: customBaseURLString,
            customWireProtocol: customWireProtocol
        )
        do {
            try FileManager.default.createDirectory(
                at: configURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(snapshot)
            try data.write(to: configURL, options: .atomic)
        } catch {
            Self.logger.error("Failed to save AIProviderConfig: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func loadConfig(from url: URL) -> AIProviderStoredConfig {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .default
        }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(AIProviderStoredConfig.self, from: data)
        } catch {
            logger.error("Failed to load AIProviderConfig: \(error.localizedDescription, privacy: .public)")
            return .default
        }
    }

    private func fetchOpenRouterKeyInfo(credential: String) async throws -> AIProviderKeyInfo {
        guard let url = AIProviderProfile.openRouterDefault.keyInfoURL else {
            throw AIProviderAccountError.invalidResponse("OpenRouter")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")

        let (data, http) = try await executeRequest(request, providerName: "OpenRouter")
        switch http.statusCode {
        case 200..<300:
            break
        case 401, 403:
            throw AIProviderAccountError.invalidToken
        default:
            throw AIProviderAccountError.server("OpenRouter", http.statusCode)
        }

        do {
            let envelope = try JSONDecoder().decode(KeyInfoEnvelope.self, from: data)
            return envelope.data
        } catch {
            throw AIProviderAccountError.invalidResponse("OpenRouter")
        }
    }

    private func validateCustomModelsEndpoint(
        profile: AIProviderProfile,
        credential: String
    ) async throws -> Int {
        var request = URLRequest(url: profile.modelsURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")

        let (data, http) = try await executeRequest(request, providerName: profile.displayName)
        switch http.statusCode {
        case 200..<300:
            do {
                let envelope = try JSONDecoder().decode(MinimalModelsEnvelope.self, from: data)
                return envelope.data.count
            } catch {
                return 0
            }
        case 401, 403:
            throw AIProviderAccountError.invalidToken
        case 404, 405:
            throw AIProviderAccountError.modelsEndpointUnavailable(http.statusCode)
        default:
            throw AIProviderAccountError.server(profile.displayName, http.statusCode)
        }
    }

    private func sendMinimalChatProbe(
        profile: AIProviderProfile,
        credential: String,
        modelID: String
    ) async throws {
        let targetURL: URL
        let payload: [String: Any]
        switch profile.wireProtocol {
        case .openAIResponses:
            targetURL = profile.responsesURL
            payload = [
                "model": modelID,
                "max_output_tokens": 16,
                "input": [
                    [
                        "role": "user",
                        "content": [
                            ["type": "input_text", "text": "hi"]
                        ]
                    ]
                ]
            ]
        case .openRouter, .openAICompatible:
            targetURL = profile.chatCompletionsURL
            payload = [
                "model": modelID,
                "max_tokens": 1,
                "messages": [["role": "user", "content": "hi"]]
            ]
        }

        var request = URLRequest(url: targetURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 25
        request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (_, http) = try await executeRequest(request, providerName: profile.displayName)
        switch http.statusCode {
        case 200..<300:
            return
        case 401, 403:
            throw AIProviderAccountError.invalidToken
        default:
            throw AIProviderAccountError.server(profile.displayName, http.statusCode)
        }
    }

    private func executeRequest(
        _ request: URLRequest,
        providerName: String
    ) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            throw AIProviderAccountError.timeout
        } catch {
            throw AIProviderAccountError.network(providerName)
        }
        guard let http = response as? HTTPURLResponse else {
            throw AIProviderAccountError.invalidResponse(providerName)
        }
        return (data, http)
    }
}

nonisolated private struct KeyInfoEnvelope: Decodable {
    let data: AIProviderKeyInfo
}

nonisolated private struct MinimalModelsEnvelope: Decodable {
    struct Item: Decodable {
        let id: String
    }

    let data: [Item]
}

nonisolated private enum AIProviderAccountError: LocalizedError {
    case invalidToken
    case timeout
    case network(String)
    case invalidResponse(String)
    case modelsEndpointUnavailable(Int)
    case server(String, Int)

    var errorDescription: String? {
        switch self {
        case .invalidToken: "API Key 无效或已失效"
        case .timeout: "验证超时，请检查网络连接后重试"
        case .network(let name): "网络请求失败，无法连接 \(name)"
        case .invalidResponse(let name): "\(name) 返回数据异常"
        case .modelsEndpointUnavailable(let code): "端点未开放 /models 验证接口（HTTP \(code)）"
        case .server(let name, let code): "\(name) 服务异常（HTTP \(code)）"
        }
    }
}
