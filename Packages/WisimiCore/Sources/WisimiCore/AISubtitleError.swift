import AVFoundation
import CoreMedia
import Foundation

public enum AISubtitleError: LocalizedError, Equatable, Sendable {
    case missingAudioFile
    case speechUnavailableOnDevice
    case unsupportedLanguage(String)
    case speechAssetDownloadFailed(String)
    case transcriptionFailed(String)
    case audioExtractionFailed
    case noSpeechDetected
    case missingExistingSubtitle
    case existingSubtitleUnreadable
    case translationLanguagePackMissing(String)
    case cloudCredentialMissing
    case cloudInvalidCredential
    case cloudInsufficientCredit
    case cloudRateLimited
    case translationFailed(String)
    case multimodalChunkFailed(chunkIndex: Int, totalChunks: Int, reason: String)
    case transientNetworkInterrupted(String)

    public var isMediaInterruption: Bool {
        switch self {
        case .audioExtractionFailed, .transcriptionFailed: true
        default: false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .missingAudioFile:
            "找不到本地音频文件，请确认文件未被移除。"
        case .speechUnavailableOnDevice:
            "当前设备暂不支持离线语音识别。"
        case .unsupportedLanguage(let name):
            "暂不支持识别「\(name)」语音。"
        case .speechAssetDownloadFailed(let detail):
            "离线语音模型准备失败：\(detail)"
        case .transcriptionFailed(let detail):
            "离线语音识别失败：\(detail)"
        case .audioExtractionFailed:
            "无法提取音轨进行字幕识别。"
        case .noSpeechDetected:
            "未识别到有效人声对白，可能为纯声效或音量过低。"
        case .missingExistingSubtitle:
            "找不到该音轨的原配字幕文件。"
        case .existingSubtitleUnreadable:
            "原配字幕文件无法解析。"
        case .translationLanguagePackMissing(let name):
            "系统离线「\(name) → 中文」语言包尚未下载，请在系统「设置 > App > 翻译」中下载，或改用云端 AI 润色。"
        case .cloudCredentialMissing:
            "尚未配置云端 AI API Key，请先在「AI 设置」中配置或改用系统离线翻译。"
        case .cloudInvalidCredential:
            "云端 AI API Key 无效，请在「AI 设置」中重新配置。"
        case .cloudInsufficientCredit:
            "云端 AI 账户额度不足，请充值或改用系统离线翻译。"
        case .cloudRateLimited:
            "云端 AI 请求过于频繁，请稍后重试。"
        case .translationFailed(let detail):
            "字幕翻译失败：\(detail)"
        case .multimodalChunkFailed(let chunkIndex, let totalChunks, let reason):
            "第 \(chunkIndex)/\(totalChunks) 段生成失败：\(reason)（已保存此前进度，可切换模型后点击继续）"
        case .transientNetworkInterrupted(let detail):
            "网络连接被系统中断：\(detail)（已保存此前进度，切回前台后将自动续跑）"
        }
    }
}

public protocol AudioTranscriptionProviding: Sendable {
    func transcribe(
        audioURL: URL,
        language: AISubtitleLanguage,
        modelID: String?,
        checkpoint: AISubtitleChunkCheckpoint?,
        onCheckpoint: @escaping @Sendable (AISubtitleChunkCheckpoint) async throws -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> [SubtitleLine]
}

public extension AudioTranscriptionProviding {
    func transcribe(
        audioURL: URL,
        language: AISubtitleLanguage,
        modelID: String? = nil,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> [SubtitleLine] {
        try await transcribe(
            audioURL: audioURL,
            language: language,
            modelID: modelID,
            checkpoint: nil,
            onCheckpoint: { _ in },
            onProgress: onProgress
        )
    }
}

public struct WordLevelSpeechToken: Codable, Equatable, Sendable {
    public let start: TimeInterval
    public let end: TimeInterval
    public let text: String
    public let romaji: String
    public let hiragana: String
    public let confidence: Double?

    public init(
        start: TimeInterval,
        end: TimeInterval,
        text: String,
        romaji: String,
        hiragana: String,
        confidence: Double?
    ) {
        self.start = start
        self.end = end
        self.text = text
        self.romaji = romaji
        self.hiragana = hiragana
        self.confidence = confidence
    }
}

public protocol WordLevelSpeechProviding: Sendable {
    func extractWordTokens(audioURL: URL, language: AISubtitleLanguage) async throws -> [WordLevelSpeechToken]
}

public final class PCMReaderBox: @unchecked Sendable {
    public let reader: AVAssetReader
    public let output: AVAssetReaderTrackOutput
    private var anchorTimestamp: CMTime?

    public init(reader: AVAssetReader, output: AVAssetReaderTrackOutput) {
        self.reader = reader
        self.output = output
    }

    public func relativeTimestamp(from presentationTimestamp: CMTime) -> CMTime {
        if anchorTimestamp == nil, presentationTimestamp.isValid, presentationTimestamp.isNumeric {
            anchorTimestamp = presentationTimestamp
        }
        guard let anchorTimestamp else { return presentationTimestamp }
        let delta = CMTimeSubtract(presentationTimestamp, anchorTimestamp)
        return delta.seconds >= 0 ? delta : .zero
    }

    public func resolvedStartOffset(fallback: TimeInterval) -> TimeInterval {
        guard let anchorTimestamp, anchorTimestamp.isNumeric else { return fallback }
        let sec = anchorTimestamp.seconds
        return (sec.isFinite && sec >= 0) ? sec : fallback
    }
}
