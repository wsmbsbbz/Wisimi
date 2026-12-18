import Foundation

public enum AIProviderID: String, CaseIterable, Codable, Sendable, Identifiable {
    case openRouter
    case customOpenAI

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .openRouter: "OpenRouter"
        case .customOpenAI: "自定义 OpenAI 兼容"
        }
    }

    public var defaultWireProtocol: AIWireProtocol {
        switch self {
        case .openRouter: .openRouter
        case .customOpenAI: .openAICompatible
        }
    }
}

public enum AIWireProtocol: String, CaseIterable, Codable, Sendable, Identifiable {
    case openRouter
    case openAICompatible
    case openAIResponses

    public var id: String { rawValue }

    public static let customProtocols: [AIWireProtocol] = [.openAICompatible, .openAIResponses]

    public var displayName: String {
        switch self {
        case .openRouter: "OpenRouter"
        case .openAICompatible: "Chat Completions"
        case .openAIResponses: "Responses"
        }
    }
}

public struct AIProviderCapabilities: Equatable, Sendable {
    public let supportsKeyBalanceCheck: Bool
    public let supportsRichModelCatalog: Bool
    public let supportsProviderRoutingSort: Bool
    public let supportsOpenRouterReasoning: Bool
    public let supportsAudioChatInput: Bool
    public let supportsOpenRouterTTS: Bool

    public init(
        supportsKeyBalanceCheck: Bool,
        supportsRichModelCatalog: Bool,
        supportsProviderRoutingSort: Bool,
        supportsOpenRouterReasoning: Bool,
        supportsAudioChatInput: Bool,
        supportsOpenRouterTTS: Bool
    ) {
        self.supportsKeyBalanceCheck = supportsKeyBalanceCheck
        self.supportsRichModelCatalog = supportsRichModelCatalog
        self.supportsProviderRoutingSort = supportsProviderRoutingSort
        self.supportsOpenRouterReasoning = supportsOpenRouterReasoning
        self.supportsAudioChatInput = supportsAudioChatInput
        self.supportsOpenRouterTTS = supportsOpenRouterTTS
    }

    public static func `for`(_ wireProtocol: AIWireProtocol) -> AIProviderCapabilities {
        switch wireProtocol {
        case .openRouter:
            AIProviderCapabilities(
                supportsKeyBalanceCheck: true,
                supportsRichModelCatalog: true,
                supportsProviderRoutingSort: true,
                supportsOpenRouterReasoning: true,
                supportsAudioChatInput: true,
                supportsOpenRouterTTS: true
            )
        case .openAICompatible, .openAIResponses:
            AIProviderCapabilities(
                supportsKeyBalanceCheck: false,
                supportsRichModelCatalog: false,
                supportsProviderRoutingSort: false,
                supportsOpenRouterReasoning: false,
                supportsAudioChatInput: true,
                supportsOpenRouterTTS: false
            )
        }
    }
}

public enum AIProviderConfigError: LocalizedError, Equatable, Sendable {
    case invalidBaseURL
    case emptyAPIKey

    public var errorDescription: String? {
        switch self {
        case .invalidBaseURL:
            "Base URL 格式无效，请输入以 http:// 或 https:// 开头的有效地址。"
        case .emptyAPIKey:
            "API Key 不能为空。"
        }
    }
}

public struct AIProviderProfile: Codable, Equatable, Sendable {
    public let id: AIProviderID
    public let displayName: String
    public let wireProtocol: AIWireProtocol
    public let baseURL: URL

    public init(
        id: AIProviderID,
        displayName: String,
        wireProtocol: AIWireProtocol,
        baseURL: URL
    ) {
        self.id = id
        self.displayName = displayName
        self.wireProtocol = wireProtocol
        self.baseURL = baseURL
    }

    public var capabilities: AIProviderCapabilities {
        .for(wireProtocol)
    }

    public static let openRouterDefault: AIProviderProfile = {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "openrouter.ai"
        components.path = "/api/v1"
        guard let url = components.url else {
            preconditionFailure("Invalid static OpenRouter base URL components")
        }
        return AIProviderProfile(
            id: .openRouter,
            displayName: AIProviderID.openRouter.displayName,
            wireProtocol: .openRouter,
            baseURL: url
        )
    }()

    public static func customOpenAI(
        baseURLString: String,
        wireProtocol: AIWireProtocol = .openAICompatible
    ) throws -> AIProviderProfile {
        let trimmed = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else {
            throw AIProviderConfigError.invalidBaseURL
        }
        components.scheme = scheme
        components.query = nil
        components.fragment = nil

        var path = components.path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        for suffix in ["/chat/completions", "/responses", "/models"] where path.lowercased().hasSuffix(suffix) {
            path = String(path.dropLast(suffix.count))
            break
        }
        while path.hasSuffix("/") {
            path.removeLast()
        }
        components.path = path

        guard let normalizedURL = components.url else {
            throw AIProviderConfigError.invalidBaseURL
        }
        let resolvedProtocol: AIWireProtocol = wireProtocol == .openRouter ? .openAICompatible : wireProtocol
        return AIProviderProfile(
            id: .customOpenAI,
            displayName: AIProviderID.customOpenAI.displayName,
            wireProtocol: resolvedProtocol,
            baseURL: normalizedURL
        )
    }

    public var chatCompletionsURL: URL {
        baseURL.appendingPathComponent("chat/completions")
    }

    public var responsesURL: URL {
        baseURL.appendingPathComponent("responses")
    }

    public var modelsURL: URL {
        baseURL.appendingPathComponent("models")
    }

    public var keyInfoURL: URL? {
        capabilities.supportsKeyBalanceCheck ? baseURL.appendingPathComponent("key") : nil
    }

    public var audioSpeechURL: URL? {
        capabilities.supportsOpenRouterTTS ? baseURL.appendingPathComponent("audio/speech") : nil
    }

    public var cacheScopeKey: String {
        "\(id.rawValue)|\(wireProtocol.rawValue)|\(baseURL.absoluteString.lowercased())"
    }
}

public struct AIResolvedEndpoint: Equatable, Sendable {
    public let profile: AIProviderProfile
    public let apiKey: String

    public init(profile: AIProviderProfile, apiKey: String) throws {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AIProviderConfigError.emptyAPIKey
        }
        self.profile = profile
        self.apiKey = trimmed
    }
}
