import Foundation
import Observation

@MainActor
@Observable
final class AISubtitlePreferences {
    static let shared = AISubtitlePreferences()

    private enum Keys {
        static let sourceLanguage = "AISubtitlePreferences.sourceLanguage"
        static let translateToChinese = "AISubtitlePreferences.translateToChinese"
        static let asrEngine = "AISubtitlePreferences.asrEngine"
        static let multimodalModelPreset = "AISubtitlePreferences.multimodalModelPreset"
        static let customMultimodalModelID = "AISubtitlePreferences.customMultimodalModelID"
        static let translationEngine = "AISubtitlePreferences.translationEngine"
        static let modelPreset = "AISubtitlePreferences.modelPreset"
        static let customModelID = "AISubtitlePreferences.customModelID"
        static let translationStyle = "AISubtitlePreferences.translationStyle"
        static let temperature = "AISubtitlePreferences.temperature"
        static let providerSort = "AISubtitlePreferences.providerSort"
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

    var defaultTranslationEngine: AISubtitleTranslationEngineKind {
        didSet { defaults.set(defaultTranslationEngine.rawValue, forKey: Keys.translationEngine) }
    }

    var translationModelPreset: AITranslationModelPreset {
        didSet { defaults.set(translationModelPreset.rawValue, forKey: Keys.modelPreset) }
    }

    var customTranslationModelID: String {
        didSet { defaults.set(customTranslationModelID, forKey: Keys.customModelID) }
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

    var providerSort: OpenRouterProviderSort {
        didSet { defaults.set(providerSort.rawValue, forKey: Keys.providerSort) }
    }

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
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
        self.defaultTranslationEngine = defaults.string(forKey: Keys.translationEngine)
            .flatMap(AISubtitleTranslationEngineKind.init(rawValue:)) ?? .appleOffline
        self.translationModelPreset = defaults.string(forKey: Keys.modelPreset)
            .flatMap(AITranslationModelPreset.init(rawValue:)) ?? .deepseekChat
        self.customTranslationModelID = defaults.string(forKey: Keys.customModelID) ?? ""
        self.translationStyle = defaults.string(forKey: Keys.translationStyle)
            .flatMap(AITranslationStylePreset.init(rawValue:)) ?? .naturalSpoken
        if defaults.object(forKey: Keys.temperature) == nil {
            self.temperature = 0.2
        } else {
            self.temperature = Self.clampedTemperature(defaults.double(forKey: Keys.temperature))
        }
        self.providerSort = defaults.string(forKey: Keys.providerSort)
            .flatMap(OpenRouterProviderSort.init(rawValue:)) ?? .automatic
    }

    var effectiveMultimodalModelID: String {
        if multimodalModelPreset == .custom {
            let trimmed = customMultimodalModelID.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? AIMultimodalAudioModelPreset.gemini38Flash.rawValue : trimmed
        }
        return multimodalModelPreset.rawValue
    }

    var multimodalOptions: AIMultimodalSubtitleOptions {
        AIMultimodalSubtitleOptions(
            modelID: effectiveMultimodalModelID,
            style: translationStyle,
            temperature: temperature,
            providerSort: providerSort
        )
    }

    func applySelectedMultimodalModelSlug(_ slug: String) {
        let trimmed = slug.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let matched = AIMultimodalAudioModelPreset.matching(slug: trimmed)
        multimodalModelPreset = matched
        if matched == .custom {
            customMultimodalModelID = trimmed
        }
    }

    var effectiveTranslationModelID: String {
        if translationModelPreset == .custom {
            let trimmed = customTranslationModelID.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? AITranslationModelPreset.deepseekChat.rawValue : trimmed
        }
        return translationModelPreset.rawValue
    }

    var translationOptions: AITranslationOptions {
        AITranslationOptions(
            modelID: effectiveTranslationModelID,
            style: translationStyle,
            temperature: temperature,
            providerSort: providerSort
        )
    }

    func applySelectedModelSlug(_ slug: String) {
        let trimmed = slug.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let matched = AITranslationModelPreset.matching(slug: trimmed)
        translationModelPreset = matched
        if matched == .custom {
            customTranslationModelID = trimmed
        }
    }

    private static func clampedTemperature(_ value: Double) -> Double {
        min(max((value * 20).rounded() / 20, 0.1), 0.7)
    }
}
