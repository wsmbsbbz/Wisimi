import Foundation
import Observation

@Observable
@MainActor
final class AINarrationSettings {
    enum Change {
        case volume(Double)
        case isEnabled(Bool)
        case isAIFilterEnabled(Bool)
        case configuration
    }

    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            defaults.set(isEnabled, forKey: Self.enabledKey)
            notify(.isEnabled(isEnabled))
        }
    }

    var isAIFilterEnabled: Bool {
        didSet {
            guard isAIFilterEnabled != oldValue else { return }
            defaults.set(isAIFilterEnabled, forKey: Self.aiFilterEnabledKey)
            notify(.isAIFilterEnabled(isAIFilterEnabled))
        }
    }

    var volume: Double {
        didSet {
            let clamped = Self.clampedVolume(volume)
            if volume != clamped {
                volume = clamped
            } else {
                defaults.set(clamped, forKey: Self.volumeKey)
                if volume != oldValue {
                    notify(.volume(clamped))
                }
            }
        }
    }

    private(set) var configuration: TTSSynthesisConfiguration

    var maxSpeechRate: Double {
        get { configuration.speechRate }
        set { update { $0.speechRate = newValue } }
    }
    var model: TTSModelID {
        get { configuration.model }
        set { update { $0.model = newValue } }
    }
    var voiceID: String {
        get { configuration.voiceID }
        set { update { $0.voiceID = newValue } }
    }

    var runtimeNotice: String?

    private static let enabledKey = "TTSMixSettings.isMixEnabled"
    private static let aiFilterEnabledKey = "TTSMixSettings.isAIFilterEnabled"
    private static let volumeKey = "TTSMixSettings.volume"
    private static let maxSpeechRateKey = "TTSMixSettings.maxSpeechRate"
    private static let modelKey = "TTSMixSettings.model"
    private static let voiceKey = "TTSMixSettings.voice"
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var changeHandlers: [UUID: @MainActor (Change) -> Void] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isEnabled = defaults.bool(forKey: Self.enabledKey)
        if defaults.object(forKey: Self.aiFilterEnabledKey) == nil {
            isAIFilterEnabled = true
        } else {
            isAIFilterEnabled = defaults.bool(forKey: Self.aiFilterEnabledKey)
        }
        if defaults.object(forKey: Self.volumeKey) == nil {
            volume = 0.5
        } else {
            volume = Self.clampedVolume(defaults.double(forKey: Self.volumeKey))
        }
        let restoredModel = defaults.string(forKey: Self.modelKey).flatMap(TTSModelID.init(rawValue:)) ?? .edge
        configuration = TTSSynthesisConfiguration(
            model: restoredModel,
            voiceID: defaults.string(forKey: Self.voiceKey) ?? restoredModel.defaultVoiceID,
            speechRate: defaults.object(forKey: Self.maxSpeechRateKey) == nil ? 1.25 : defaults.double(forKey: Self.maxSpeechRateKey)
        ).normalized
    }

    @discardableResult
    func addChangeObserver(_ handler: @escaping @MainActor (Change) -> Void) -> UUID {
        let id = UUID()
        changeHandlers[id] = handler
        return id
    }

    func removeChangeObserver(_ id: UUID) {
        changeHandlers.removeValue(forKey: id)
    }

    private func notify(_ change: Change) {
        for handler in changeHandlers.values {
            handler(change)
        }
    }

    func synthesisRequest(text: String) -> TTSSynthesisRequest {
        configuration.request(text: text)
    }

    private func update(_ change: (inout TTSSynthesisConfiguration) -> Void) {
        var candidate = configuration
        change(&candidate)
        candidate = candidate.normalized
        guard candidate != configuration else { return }
        configuration = candidate
        defaults.set(candidate.model.rawValue, forKey: Self.modelKey)
        defaults.set(candidate.voiceID, forKey: Self.voiceKey)
        defaults.set(candidate.speechRate, forKey: Self.maxSpeechRateKey)
        notify(.configuration)
    }

    private static func clampedVolume(_ value: Double) -> Double {
        min(max(value, 0), 1)
    }
}
