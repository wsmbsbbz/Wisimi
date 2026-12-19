import Foundation
import Observation
import WisimiCore

@MainActor
@Observable
final class AISubtitlePreferences {
    static let shared = AISubtitlePreferences()

    private enum Keys {
        static let keepScreenAwake = "AISubtitlePreferences.keepScreenAwake"
        static let sourceLanguage = "AISubtitlePreferences.sourceLanguage"
        static let translateToChinese = "AISubtitlePreferences.translateToChinese"
        static let asrEngine = "AISubtitlePreferences.asrEngine"
        static let multimodalModelPreset = "AISubtitlePreferences.multimodalModelPreset"
        static let customMultimodalModelID = "AISubtitlePreferences.customMultimodalModelID"
        static let customOpenAIMultimodalModelID = "AISubtitlePreferences.customOpenAIMultimodalModelID"
        static let translationEngine = "AISubtitlePreferences.translationEngine"
        static let modelPreset = "AISubtitlePreferences.modelPreset"
        static let customModelID = "AISubtitlePreferences.customModelID"
        static let customOpenAITranslationModelID = "AISubtitlePreferences.customOpenAITranslationModelID"
        static let translationStyle = "AISubtitlePreferences.translationStyle"
        static let temperature = "AISubtitlePreferences.temperature"
        static let providerSort = "AISubtitlePreferences.providerSort"
    }

    var keepScreenAwake: Bool {
        didSet { defaults.set(keepScreenAwake, forKey: Keys.keepScreenAwake) }
    }

    var defaultSourceLanguage: AISubtitleLanguage {
        didSet { defaults.set(defaultSourceLanguage.rawValue, forKey: Keys.sourceLanguage) }
    }

    var defaultTranslateToChinese: Bool {
        didSet { defaults.set(defaultTranslateToChinese, forKey: Keys.translateToChinese) }
    }

    var defaultASREngine: AISubtitleASREngineKind {
        didSet { defaults.set(defaultASREngine.rawValue, forKey: Keys.asrEngine) }
    }

    var multimodalModelPreset: AIMultimodalAudioModelPreset {
        didSet { defaults.set(multimodalModelPreset.rawValue, forKey: Keys.multimodalModelPreset) }
    }

    var customMultimodalModelID: String {
        didSet { defaults.set(customMultimodalModelID, forKey: Keys.customMultimodalModelID) }
    }

    var customOpenAIMultimodalModelID: String {
        didSet { defaults.set(customOpenAIMultimodalModelID, forKey: Keys.customOpenAIMultimodalModelID) }
    }

    var defaultTranslationEngine: AISubtitleTranslationEngineKind {
        didSet { defaults.set(defaultTranslationEngine.rawValue, forKey: Keys.translationEngine) }
    }

    var translationModelPreset: AITranslationModelPreset {
        didSet { defaults.set(translationModelPreset.rawValue, forKey: Keys.modelPreset) }
    }

    var customTranslationModelID: String {
        didSet { defaults.set(customTranslationModelID, forKey: Keys.customModelID) }
    }

    var customOpenAITranslationModelID: String {
        didSet { defaults.set(customOpenAITranslationModelID, forKey: Keys.customOpenAITranslationModelID) }
    }

    var translationStyle: AITranslationStylePreset {
        didSet { defaults.set(translationStyle.rawValue, forKey: Keys.translationStyle) }
    }

    var temperature: Double {
        didSet {
            let clamped = Self.clampedTemperature(temperature)
            if temperature != clamped {
                temperature = clamped
            } else {
                defaults.set(clamped, forKey: Keys.temperature)
            }
        }
    }

    var providerSort: AIProviderRoutingSort {
        didSet { defaults.set(providerSort.rawValue, forKey: Keys.providerSort) }
    }

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        keepScreenAwake = defaults.bool(forKey: Keys.keepScreenAwake)
        self.defaultSourceLanguage = defaults.string(forKey: Keys.sourceLanguage)
            .flatMap(AISubtitleLanguage.init(rawValue:)) ?? .japanese
        if defaults.object(forKey: Keys.translateToChinese) == nil {
            self.defaultTranslateToChinese = true
        } else {
            self.defaultTranslateToChinese = defaults.bool(forKey: Keys.translateToChinese)
        }
        self.defaultASREngine = defaults.string(forKey: Keys.asrEngine)
            .flatMap(AISubtitleASREngineKind.init(rawValue:)) ?? .appleOffline
        self.multimodalModelPreset = defaults.string(forKey: Keys.multimodalModelPreset)
            .flatMap(AIMultimodalAudioModelPreset.init(rawValue:)) ?? .gemini38Flash
        self.customMultimodalModelID = defaults.string(forKey: Keys.customMultimodalModelID) ?? ""
        self.customOpenAIMultimodalModelID = defaults.string(forKey: Keys.customOpenAIMultimodalModelID) ?? ""
        self.defaultTranslationEngine = defaults.string(forKey: Keys.translationEngine)
            .flatMap(AISubtitleTranslationEngineKind.init(rawValue:)) ?? .appleOffline
        self.translationModelPreset = defaults.string(forKey: Keys.modelPreset)
            .flatMap(AITranslationModelPreset.init(rawValue:)) ?? .deepseekChat
        self.customTranslationModelID = defaults.string(forKey: Keys.customModelID) ?? ""
        self.customOpenAITranslationModelID = defaults.string(forKey: Keys.customOpenAITranslationModelID) ?? ""
        self.translationStyle = defaults.string(forKey: Keys.translationStyle)
            .flatMap(AITranslationStylePreset.init(rawValue:)) ?? .naturalSpoken
        if defaults.object(forKey: Keys.temperature) == nil {
            self.temperature = 0.2
        } else {
            self.temperature = Self.clampedTemperature(defaults.double(forKey: Keys.temperature))
        }
        self.providerSort = defaults.string(forKey: Keys.providerSort)
            .flatMap(AIProviderRoutingSort.init(rawValue:)) ?? .automatic
    }

    var defaultServiceMode: AISubtitleServiceMode {
        get { AISubtitleServiceMode(asrEngine: defaultASREngine) }
        set {
            defaultASREngine = newValue.asrEngine
            defaultTranslationEngine = newValue.translationEngine
        }
    }

    static let defaultCustomOpenAIMultimodalModelID = "gemini-2.5-flash"
    static let defaultCustomOpenAITranslationModelID = "deepseek-chat"

    var effectiveMultimodalModelID: String {
        effectiveMultimodalModelID(for: .openRouter)
    }

    func effectiveMultimodalModelID(for providerID: AIProviderID) -> String {
        switch providerID {
        case .openRouter:
            return multimodalModelPreset.resolvedModelID(custom: customMultimodalModelID)
        case .customOpenAI:
            let trimmed = customOpenAIMultimodalModelID.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? Self.defaultCustomOpenAIMultimodalModelID : trimmed
        }
    }

    var multimodalOptions: AIMultimodalSubtitleOptions {
        multimodalOptions(for: .openRouter)
    }

    func multimodalOptions(for providerID: AIProviderID) -> AIMultimodalSubtitleOptions {
        AIMultimodalSubtitleOptions(
            providerID: providerID,
            modelID: effectiveMultimodalModelID(for: providerID),
            style: translationStyle,
            temperature: temperature,
            providerSort: providerSort
        )
    }

    func applySelectedMultimodalModelSlug(_ slug: String, for providerID: AIProviderID = .openRouter) {
        let trimmed = slug.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        switch providerID {
        case .openRouter:
            let matched = AIMultimodalAudioModelPreset.matching(slug: trimmed)
            multimodalModelPreset = matched
            if matched == .custom {
                customMultimodalModelID = trimmed
            }
        case .customOpenAI:
            customOpenAIMultimodalModelID = trimmed
        }
    }

    var effectiveTranslationModelID: String {
        effectiveTranslationModelID(for: .openRouter)
    }

    func effectiveTranslationModelID(for providerID: AIProviderID) -> String {
        switch providerID {
        case .openRouter:
            return translationModelPreset.resolvedModelID(custom: customTranslationModelID)
        case .customOpenAI:
            let trimmed = customOpenAITranslationModelID.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? Self.defaultCustomOpenAITranslationModelID : trimmed
        }
    }

    var translationOptions: AITranslationOptions {
        translationOptions(for: .openRouter)
    }

    func translationOptions(for providerID: AIProviderID) -> AITranslationOptions {
        AITranslationOptions(
            providerID: providerID,
            modelID: effectiveTranslationModelID(for: providerID),
            style: translationStyle,
            temperature: temperature,
            providerSort: providerSort
        )
    }

    func applySelectedModelSlug(_ slug: String, for providerID: AIProviderID = .openRouter) {
        let trimmed = slug.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        switch providerID {
        case .openRouter:
            let matched = AITranslationModelPreset.matching(slug: trimmed)
            translationModelPreset = matched
            if matched == .custom {
                customTranslationModelID = trimmed
            }
        case .customOpenAI:
            customOpenAITranslationModelID = trimmed
        }
    }

    private static func clampedTemperature(_ value: Double) -> Double {
        min(max((value * 20).rounded() / 20, 0.1), 0.7)
    }
}
