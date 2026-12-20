import AudioToolbox
import CryptoKit
import Foundation

enum TTSProviderID: String {
    case edge
    case openRouter
}

struct TTSVoice: Identifiable, Hashable {
    let id: String
    let displayName: String
    let instructions: String?

    init(id: String, displayName: String, instructions: String? = nil) {
        self.id = id
        self.displayName = displayName
        self.instructions = instructions
    }
}

struct TTSModelCapabilities {
    let voices: [TTSVoice]
    let speechRateRange: ClosedRange<Double>?

    var supportsVoiceSelection: Bool { voices.count > 1 }
    var supportsSpeechRate: Bool { speechRateRange != nil }
}

enum TTSModelID: String, CaseIterable, Identifiable {
    case edge = "edge/zh-CN-XiaoxiaoNeural"
    case fishS3ProFree = "fish-audio/s3-pro:free"
    case qwenAudioFlash = "qwen/qwen-audio-3.1-tts-flash"
    case seedTTS3 = "bytedance-seed/seed-tts-3-0"

    var id: String { rawValue }
    var provider: TTSProviderID { self == .edge ? .edge : .openRouter }

    var displayName: String {
        switch self {
        case .edge: "Edge 中文晓晓（免费兜底）"
        case .fishS3ProFree: "Fish Audio S3 Pro（免费）"
        case .qwenAudioFlash: "Qwen Audio 3.1 Flash（高性价比）"
        case .seedTTS3: "Seed-TTS 3.0（ASMR 音色）"
        }
    }

    var capabilities: TTSModelCapabilities {
        switch self {
        case .edge:
            TTSModelCapabilities(
                voices: [TTSVoice(id: "zh-CN-XiaoxiaoNeural", displayName: "晓晓")],
                speechRateRange: 1...1.25
            )
        case .fishS3ProFree:
            TTSModelCapabilities(
                voices: [
                    TTSVoice(
                        id: "",
                        displayName: "默认",
                        instructions: "soft, gentle, intimate whisper in Mandarin Chinese"
                    )
                ],
                speechRateRange: 0.5...2
            )
        case .qwenAudioFlash:
            TTSModelCapabilities(
                voices: [
                    TTSVoice(
                        id: "longanfengyue_v3.1",
                        displayName: "龙安风月",
                        instructions: "轻声细语，温柔贴耳，节奏舒缓，避免播音腔。"
                    )
                ],
                speechRateRange: 0.5...2
            )
        case .seedTTS3:
            TTSModelCapabilities(
                voices: [
                    TTSVoice(
                        id: "multi_female_asmrerikoh_v3_uranus_bigtts",
                        displayName: "ASMR 轻柔女声"
                    ),
                    TTSVoice(
                        id: "multi_female_roumeinvyou_v3_uranus_bigtts",
                        displayName: "柔美女友",
                        instructions: "请用贴耳轻柔、舒缓温暖的中文耳语感朗读，语速自然略慢。"
                    ),
                    TTSVoice(
                        id: "multi_female_wenrouxiaoya_v3_uranus_bigtts",
                        displayName: "温柔小雅"
                    )
                ],
                speechRateRange: 0.5...2
            )
        }
    }

    var voices: [TTSVoice] { capabilities.voices }

    var defaultVoiceID: String { voices[0].id }

    var supportsSpeechRate: Bool { capabilities.supportsSpeechRate }
    var speechRateRange: ClosedRange<Double>? { capabilities.speechRateRange }

    func normalizedSpeechRate(_ speechRate: Double) -> Double {
        guard let range = speechRateRange else { return 1 }
        return min(max(speechRate, range.lowerBound), range.upperBound)
    }

    func normalizedVoice(_ voiceID: String) -> TTSVoice {
        voices.first(where: { $0.id == voiceID }) ?? voices[0]
    }

    func normalizedVoiceID(_ voiceID: String) -> String {
        normalizedVoice(voiceID).id
    }

    var adapterMappingVersion: Int { 1 }
}

struct TTSSynthesisConfiguration: Equatable {
    var model: TTSModelID
    var voiceID: String
    var speechRate: Double

    var normalized: Self {
        Self(
            model: model,
            voiceID: model.normalizedVoiceID(voiceID),
            speechRate: model.normalizedSpeechRate(speechRate)
        )
    }

    func request(text: String) -> TTSSynthesisRequest {
        TTSSynthesisRequest(model: model, voiceID: voiceID, text: text, speechRate: speechRate)
    }
}

struct TTSSynthesisRequest: Hashable {
    let model: TTSModelID
    let voiceID: String
    let text: String
    let speechRate: Double

    var effectiveVoice: TTSVoice { model.normalizedVoice(voiceID) }
    var normalizedVoiceID: String { effectiveVoice.id }
    var effectiveSpeechRate: Double { model.normalizedSpeechRate(speechRate) }
    var effectiveInstructions: String? { effectiveVoice.instructions }
}

enum TTSCache {
    private static let schemaVersion = 6

    static func fingerprint(for request: TTSSynthesisRequest) -> String {
        let components = [
            "schema:\(schemaVersion)",
            "provider:\(request.model.provider.rawValue)",
            "model:\(request.model.rawValue)",
            "mapping:\(request.model.adapterMappingVersion)",
            "voice:\(request.normalizedVoiceID)",
            "instructions:\(request.effectiveInstructions ?? "")",
            "text:\(request.text)",
            "rate:\(String(format: "%.2f", request.effectiveSpeechRate))"
        ].joined(separator: "\n")
        return SHA256.hash(data: Data(components.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func url(for request: TTSSynthesisRequest, directory: URL? = nil) -> URL {
        (directory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("wisimi-tts-v2", isDirectory: true))
            .appendingPathComponent("\(fingerprint(for: request)).mp3")
    }

    static func containsValidAudio(at url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attributes[.size] as? NSNumber)?.intValue ?? 0 > 0 else {
            return false
        }

        var audioFile: AudioFileID?
        let status = AudioFileOpenURL(url as CFURL, .readPermission, 0, &audioFile)
        if let audioFile {
            AudioFileClose(audioFile)
        }
        return status == noErr
    }

    static func removeIfInvalid(at url: URL) {
        let manager = FileManager.default
        guard manager.fileExists(atPath: url.path), !containsValidAudio(at: url) else { return }
        try? manager.removeItem(at: url)
    }
}

@MainActor
protocol TTSProviderSynthesizing {
    func synthesize(_ request: TTSSynthesisRequest, credential: String?, to outputURL: URL) async throws
}

enum TTSSynthesisError: LocalizedError, Equatable {
    case missingCredential
    case invalidCredential
    case insufficientCredit
    case rateLimited
    case upstream(statusCode: Int)
    case unsupportedConfiguration
    case modelUnavailable
    case invalidVoice
    case unsupportedAudioFormat
    case invalidInput
    case invalidResponse
    case emptyAudio
    case timeout
    case transport

    var isTransient: Bool {
        switch self {
        case .rateLimited, .upstream, .timeout, .transport: true
        default: false
        }
    }

    var disablesOpenRouterSession: Bool {
        self == .invalidCredential || self == .insufficientCredit
    }

    var errorDescription: String? {
        switch self {
        case .missingCredential: "尚未配置 OpenRouter API Key，本次已使用 Edge TTS"
        case .invalidCredential: "OpenRouter API Key 无效，请替换后重试"
        case .insufficientCredit: "OpenRouter 余额不足，本次已使用 Edge TTS"
        case .rateLimited: "OpenRouter 请求过于频繁，本次已使用 Edge TTS"
        case .upstream: "OpenRouter 上游模型暂时不可用，本次已使用 Edge TTS"
        case .unsupportedConfiguration: "客户端阻止了当前模型不支持的 TTS 配置"
        case .modelUnavailable: "OpenRouter 当前无法使用所选模型"
        case .invalidVoice: "OpenRouter 拒绝了当前音色，请重新选择音色"
        case .unsupportedAudioFormat: "所选模型暂不支持当前音频格式"
        case .invalidInput: "OpenRouter 拒绝了当前合成文本"
        case .invalidResponse: "OpenRouter 返回了无法识别的响应"
        case .emptyAudio: "TTS 服务未返回有效音频"
        case .timeout: "TTS 请求超时"
        case .transport: "TTS 网络请求失败"
        }
    }
}

struct TTSCircuitBreaker {
    private(set) var consecutiveTransientFailures = 0
    private(set) var isCircuitOpen = false

    mutating func recordSuccess() {
        consecutiveTransientFailures = 0
    }

    mutating func recordFailure(_ error: TTSSynthesisError) {
        if error.disablesOpenRouterSession {
            isCircuitOpen = true
        } else if error.isTransient {
            consecutiveTransientFailures += 1
            if consecutiveTransientFailures >= 3 {
                isCircuitOpen = true
            }
        }
    }

    mutating func reset() {
        consecutiveTransientFailures = 0
        isCircuitOpen = false
    }
}

enum TTSRetryPolicy {
    static let maximumAttempts = 2
}
