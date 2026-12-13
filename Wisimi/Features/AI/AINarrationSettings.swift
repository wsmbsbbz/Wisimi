import Foundation
import Observation
import WisimiCore

@Observable
@MainActor
final class AINarrationSettings {
    enum Change {
        case volume(Double)
        case isEnabled(Bool)
        case configuration
        case credential
    }

    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            defaults.set(isEnabled, forKey: Self.enabledKey)
            notify(.isEnabled(isEnabled))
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
    var expressionPreset: TTSExpressionPreset {
        get { configuration.expression }
        set { update { $0.expression = newValue } }
    }
    var inlineEffectPreset: TTSInlineEffectPreset {
        get { configuration.inlineEffect }
        set { update { $0.inlineEffect = newValue } }
    }

    private(set) var voicePreviewState: OpenRouterConnectionTestState = .idle
    private(set) var credentialRevision = 0
    var runtimeNotice: String?

    var isPaidTTSAvailable: Bool {
        accountStore.activeProfile.capabilities.supportsOpenRouterTTS && accountStore.isActiveConfigured
    }

    private static let enabledKey = "TTSMixSettings.isMixEnabled"
    private static let volumeKey = "TTSMixSettings.volume"
    private static let maxSpeechRateKey = "TTSMixSettings.maxSpeechRate"
    private static let modelKey = "TTSMixSettings.model"
    private static let voiceKey = "TTSMixSettings.voice"
    private static let expressionKey = "TTSMixSettings.expression"
    private static let inlineEffectKey = "TTSMixSettings.inlineEffect"
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let accountStore: AIProviderAccountStore
    @ObservationIgnored private let openRouterClient: OpenRouterTTSClient
    @ObservationIgnored private var credentialObserver: NSObjectProtocol?
    @ObservationIgnored private var changeHandlers: [UUID: @MainActor (Change) -> Void] = [:]

    init(
        defaults: UserDefaults = .standard,
        accountStore: AIProviderAccountStore? = nil,
        openRouterClient: OpenRouterTTSClient? = nil
    ) {
        self.defaults = defaults
        let resolvedAccountStore = accountStore ?? .shared
        self.accountStore = resolvedAccountStore
        self.openRouterClient = openRouterClient ?? OpenRouterTTSClient()
        isEnabled = defaults.bool(forKey: Self.enabledKey)
        if defaults.object(forKey: Self.volumeKey) == nil {
            volume = 0.5
        } else {
            volume = Self.clampedVolume(defaults.double(forKey: Self.volumeKey))
        }
        let restoredModel = defaults.string(forKey: Self.modelKey).flatMap(TTSModelID.init(rawValue:)) ?? .edge
        configuration = TTSSynthesisConfiguration(
            model: restoredModel,
            voiceID: defaults.string(forKey: Self.voiceKey) ?? restoredModel.defaultVoiceID,
            speechRate: defaults.object(forKey: Self.maxSpeechRateKey) == nil ? 1.25 : defaults.double(forKey: Self.maxSpeechRateKey),
            expression: defaults.string(forKey: Self.expressionKey).flatMap(TTSExpressionPreset.init(rawValue:)) ?? .automatic,
            inlineEffect: defaults.string(forKey: Self.inlineEffectKey).flatMap(TTSInlineEffectPreset.init(rawValue:)) ?? .automatic
        ).normalized

        credentialObserver = NotificationCenter.default.addObserver(
            forName: AIProviderAccountStore.credentialDidChangeNotification,
            object: resolvedAccountStore,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleCredentialChange()
            }
        }
    }

    isolated deinit {
        if let credentialObserver {
            NotificationCenter.default.removeObserver(credentialObserver)
        }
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

    var selectedVoice: TTSVoice { model.voices.first(where: { $0.id == voiceID }) ?? model.voices[0] }
    var previewModel: TTSModelID { model.provider == .openRouter ? model : .minimaxTurbo }
    var previewVoice: TTSVoice {
        previewModel.voices.first(where: { $0.id == voiceID }) ?? previewModel.voices[0]
    }

    func synthesisRequest(text: String) -> TTSSynthesisRequest {
        configuration.request(text: text)
    }

    func paidTTSToken() throws -> String? {
        guard accountStore.activeProfile.capabilities.supportsOpenRouterTTS else {
            return nil
        }
        return try accountStore.token(for: .openRouter)
    }

    func testVoicePreview() async {
        guard accountStore.activeProfile.capabilities.supportsOpenRouterTTS else {
            voicePreviewState = .failure("当前服务商暂不支持付费语音旁白，将使用免费 Edge TTS")
            return
        }
        let token: String?
        do {
            token = try paidTTSToken()
        } catch {
            voicePreviewState = .failure(error.localizedDescription)
            return
        }
        guard let token, !token.isEmpty else {
            voicePreviewState = .failure("请先在 OpenRouter 凭据中配置 API Key")
            return
        }

        voicePreviewState = .testing
        let request = TTSSynthesisRequest(
            model: previewModel,
            voiceID: previewVoice.id,
            text: "晚安，做个好梦。",
            speechRate: 1,
            expression: .automatic
        )
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisimi-openrouter-test-\(UUID().uuidString).\(request.cacheFileExtension)")
        defer { try? FileManager.default.removeItem(at: outputURL) }

        do {
            try await openRouterClient.synthesize(request, credential: token, to: outputURL)
            if model == .edge {
                model = .minimaxTurbo
            }
            voicePreviewState = .success("验证成功，当前音色可正常合成")
            runtimeNotice = nil
            credentialRevision += 1
            notify(.credential)
        } catch {
            voicePreviewState = .failure(error.localizedDescription)
        }
    }

    private func handleCredentialChange() {
        if isPaidTTSAvailable {
            if model == .edge {
                model = .minimaxTurbo
            }
            runtimeNotice = nil
        } else if !accountStore.activeProfile.capabilities.supportsOpenRouterTTS {
            model = .edge
            voicePreviewState = .idle
            runtimeNotice = "当前服务商不支持付费旁白，已切换到 Edge TTS"
        } else {
            model = .edge
            voicePreviewState = .idle
            runtimeNotice = "OpenRouter API Key 已移除，已切换到 Edge TTS"
        }
        credentialRevision += 1
        notify(.credential)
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
        defaults.set(candidate.expression.rawValue, forKey: Self.expressionKey)
        defaults.set(candidate.inlineEffect.rawValue, forKey: Self.inlineEffectKey)
        notify(.configuration)
    }

    private static func clampedVolume(_ value: Double) -> Double {
        min(max(value, 0), 1)
    }
}

enum OpenRouterConnectionTestState: Equatable {
    case idle
    case testing
    case success(String)
    case failure(String)
}
