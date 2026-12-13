import Foundation

public enum AIMultimodalAudioModelPreset: String, CaseIterable, Codable, Sendable, Identifiable {
    case gemini38Flash = "google/gemini-3.8-flash"
    case gemini4Hydrogen = "google/gemini-4-hydrogen"
    case custom = "custom"

    public var id: String { rawValue }

    public static var recommendedCases: [AIMultimodalAudioModelPreset] {
        [.gemini38Flash, .gemini4Hydrogen]
    }

    public var defaultReasoningEffort: String? {
        switch self {
        case .gemini38Flash: "minimal"
        case .gemini4Hydrogen: "low"
        case .custom: nil
        }
    }

    public var displayName: String {
        switch self {
        case .gemini38Flash: "Gemini 3.8 Flash（性价比推荐）"
        case .gemini4Hydrogen: "Gemini 4 Hydrogen（旗舰质量）"
        case .custom: "自定义音频模型"
        }
    }

    public var subtitle: String {
        switch self {
        case .gemini38Flash: "听译一体，约 $0.25–$0.31/小时，ASMR 稳定对齐"
        case .gemini4Hydrogen: "听写与意译细腻度最高，约 $0.60/小时"
        case .custom: "从 OpenRouter 音频多模态目录选择或手填"
        }
    }

    public static func matching(slug: String) -> AIMultimodalAudioModelPreset {
        let normalized = slug.trimmingCharacters(in: .whitespacesAndNewlines)
        return recommendedCases.first { $0.rawValue == normalized } ?? .custom
    }

    public func resolvedModelID(custom: String) -> String {
        guard self == .custom else { return rawValue }
        let trimmed = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Self.gemini38Flash.rawValue : trimmed
    }
}

public struct AIMultimodalSubtitleOptions: Codable, Equatable, Sendable {
    public var providerID: AIProviderID
    public var modelID: String
    public var style: AITranslationStylePreset
    public var temperature: Double
    public var providerSort: AIProviderRoutingSort
    public var reasoningEffort: String?

    public static let `default` = AIMultimodalSubtitleOptions(
        providerID: .openRouter,
        modelID: AIMultimodalAudioModelPreset.gemini38Flash.rawValue,
        style: .gentleASMR,
        temperature: 0.2,
        providerSort: .automatic,
        reasoningEffort: nil
    )

    public var resolvedReasoningEffort: String? {
        let trimmed = reasoningEffort?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty {
            return trimmed
        }
        return AIMultimodalAudioModelPreset.matching(slug: modelID).defaultReasoningEffort
    }

    public init(
        providerID: AIProviderID = .openRouter,
        modelID: String,
        style: AITranslationStylePreset = .gentleASMR,
        temperature: Double = 0.2,
        providerSort: AIProviderRoutingSort = .automatic,
        reasoningEffort: String? = nil
    ) {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.providerID = providerID
        self.modelID = trimmed.isEmpty ? AIMultimodalAudioModelPreset.gemini38Flash.rawValue : trimmed
        self.style = style
        self.temperature = min(max(temperature, 0.1), 0.7)
        self.providerSort = providerSort
        self.reasoningEffort = reasoningEffort
    }
}

public enum AITranslationModelPreset: String, CaseIterable, Codable, Sendable, Identifiable {
    case deepseekChat = "deepseek/deepseek-chat"
    case qwenPlus = "qwen/qwen-plus"
    case geminiFlash = "google/gemini-2.5-flash"
    case claudeSonnet = "anthropic/claude-3.5-sonnet"
    case custom = "custom"

    public var id: String { rawValue }

    public static var recommendedCases: [AITranslationModelPreset] {
        [.deepseekChat, .qwenPlus, .geminiFlash, .claudeSonnet]
    }

    public var defaultModelID: String? {
        self == .custom ? nil : rawValue
    }

    public var displayName: String {
        switch self {
        case .deepseekChat: "DeepSeek Chat（性价比推荐）"
        case .qwenPlus: "Qwen Plus（低拒答备选）"
        case .geminiFlash: "Gemini 2.5 Flash（极速通用）"
        case .claudeSonnet: "Claude 3.5 Sonnet（文学精翻）"
        case .custom: "自定义模型"
        }
    }

    public var subtitle: String {
        switch self {
        case .deepseekChat: "日译中口语自然，拒答率低"
        case .qwenPlus: "中日双语原生感强，少风控拦截"
        case .geminiFlash: "响应极快，超长上下文"
        case .claudeSonnet: "剧情与角色语气还原细腻"
        case .custom: "手动输入或从 OpenRouter 目录选择"
        }
    }

    public static func matching(slug: String) -> AITranslationModelPreset {
        let normalized = slug.trimmingCharacters(in: .whitespacesAndNewlines)
        return recommendedCases.first { $0.rawValue == normalized } ?? .custom
    }

    public func resolvedModelID(custom: String) -> String {
        guard self == .custom else { return rawValue }
        let trimmed = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Self.deepseekChat.rawValue : trimmed
    }
}

public enum AITranslationStylePreset: String, CaseIterable, Codable, Sendable, Identifiable {
    case naturalSpoken
    case faithfulLearning
    case gentleASMR

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .naturalSpoken: "自然口语（旁白推荐）"
        case .faithfulLearning: "贴近原文（适合学习）"
        case .gentleASMR: "轻柔沉浸（ASMR 润色）"
        }
    }

    public var promptInstruction: String {
        switch self {
        case .naturalSpoken:
            "Translate into natural, conversational Simplified Chinese suitable for spoken voice narration."
        case .faithfulLearning:
            "Translate accurately into Simplified Chinese while staying close to the original wording and structure for language study."
        case .gentleASMR:
            "Translate into soft, intimate, soothing Simplified Chinese tailored for whispered ASMR roleplay and gentle companionship."
        }
    }
}

public enum AIProviderRoutingSort: String, CaseIterable, Codable, Sendable, Identifiable {
    case automatic
    case price
    case throughput

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .automatic: "自动"
        case .price: "优先低价"
        case .throughput: "优先速度"
        }
    }

    public var apiValue: String? {
        switch self {
        case .automatic: nil
        case .price: "price"
        case .throughput: "throughput"
        }
    }
}

public struct AITranslationOptions: Codable, Equatable, Sendable {
    public var providerID: AIProviderID
    public var modelID: String
    public var style: AITranslationStylePreset
    public var temperature: Double
    public var providerSort: AIProviderRoutingSort

    public static let `default` = AITranslationOptions(
        providerID: .openRouter,
        modelID: AITranslationModelPreset.deepseekChat.rawValue,
        style: .naturalSpoken,
        temperature: 0.2,
        providerSort: .automatic
    )

    public init(
        providerID: AIProviderID = .openRouter,
        modelID: String,
        style: AITranslationStylePreset = .naturalSpoken,
        temperature: Double = 0.2,
        providerSort: AIProviderRoutingSort = .automatic
    ) {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.providerID = providerID
        self.modelID = trimmed.isEmpty ? AITranslationModelPreset.deepseekChat.rawValue : trimmed
        self.style = style
        self.temperature = min(max(temperature, 0.1), 0.7)
        self.providerSort = providerSort
    }
}

public enum AIModelAvailability: Equatable, Sendable {
    case available(AIModelInfo)
    case notFoundInCatalog
    case unknown
}

public enum AIModelCatalog {
    public static func resolveStatus(slug: String, in catalog: [AIModelInfo]) -> AIModelAvailability {
        guard !catalog.isEmpty else { return .unknown }
        let normalized = slug.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return .notFoundInCatalog }
        if let found = catalog.first(where: { $0.id == normalized }) {
            return .available(found)
        }
        return .notFoundInCatalog
    }

    public static func estimatedMultimodalCostText(
        slug: String,
        durationSeconds: TimeInterval,
        in catalog: [AIModelInfo]
    ) -> String? {
        guard case .available(let info) = resolveStatus(slug: slug, in: catalog),
              let usd = info.estimatedMultimodalCostUSD(forDurationSeconds: durationSeconds) else {
            return nil
        }
        return formattedCostText(usd: usd)
    }

    public static func estimatedCostText(
        slug: String,
        durationSeconds: TimeInterval,
        in catalog: [AIModelInfo]
    ) -> String? {
        guard case .available(let info) = resolveStatus(slug: slug, in: catalog),
              let usd = info.estimatedTranslationCostUSD(forDurationSeconds: durationSeconds) else {
            return nil
        }
        return formattedCostText(usd: usd)
    }

    private static func formattedCostText(usd: Double) -> String {
        if usd == 0 { return "免费模型" }
        let rmb = usd * 7.2
        if usd < 0.001 {
            return "预估 <$0.001（约 <¥0.01）"
        }
        return String(format: "预估约 $%.3f（约 ¥%.2f）", usd, rmb)
    }
}
