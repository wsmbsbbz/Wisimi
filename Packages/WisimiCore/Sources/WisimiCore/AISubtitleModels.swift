import CryptoKit
import Foundation

public enum AISubtitleLanguage: String, CaseIterable, Codable, Sendable, Identifiable {
    case auto
    case japanese
    case english
    case chinese
    case korean

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: "自动（默认日语）"
        case .japanese: "日语"
        case .english: "英语"
        case .chinese: "中文"
        case .korean: "韩语"
        }
    }

    public var shortName: String {
        switch self {
        case .auto: "自动"
        case .japanese: "日语"
        case .english: "英语"
        case .chinese: "中文"
        case .korean: "韩语"
        }
    }

    public var localeIdentifier: String {
        switch self {
        case .auto, .japanese: "ja-JP"
        case .english: "en-US"
        case .chinese: "zh-CN"
        case .korean: "ko-KR"
        }
    }

    public var speechLocale: Locale {
        Locale(identifier: localeIdentifier)
    }

    public var translationLanguage: Locale.Language {
        switch self {
        case .auto, .japanese: Locale.Language(identifier: "ja")
        case .english: Locale.Language(identifier: "en")
        case .chinese: Locale.Language(identifier: "zh-Hans")
        case .korean: Locale.Language(identifier: "ko")
        }
    }

    public var iso639Code: String? {
        switch self {
        case .auto: nil
        case .japanese: "ja"
        case .english: "en"
        case .chinese: "zh"
        case .korean: "ko"
        }
    }

    public var isChinese: Bool {
        self == .chinese
    }
}

public enum AISubtitleASREngineKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case appleOffline
    case openRouter

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .appleOffline: "系统离线识别（免费）"
        case .openRouter: "OpenRouter 云端听译（推荐）"
        }
    }
}

public enum AISubtitleTranslationEngineKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case appleOffline
    case openRouter

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .appleOffline: "系统离线翻译（免费）"
        case .openRouter: "OpenRouter AI 润色"
        }
    }
}

public enum AISubtitleTaskMode: String, Codable, Sendable {
    case transcribeAudio
    case translateExistingSubtitle

    public var displayName: String {
        switch self {
        case .transcribeAudio: "语音转字幕"
        case .translateExistingSubtitle: "翻译现有字幕"
        }
    }
}

public enum AISubtitleJobStatus: String, Codable, Sendable {
    case queued
    case preparing
    case transcribing
    case translating
    case paused
    case completed
    case failed

    public var isActive: Bool {
        switch self {
        case .queued, .preparing, .transcribing, .translating: true
        case .paused, .completed, .failed: false
        }
    }

    public var isFinished: Bool {
        self == .completed
    }

    public var displayTitle: String {
        switch self {
        case .queued: "等待中"
        case .preparing: "准备音频"
        case .transcribing: "识别中"
        case .translating: "翻译中"
        case .paused: "已暂停"
        case .completed: "已完成"
        case .failed: "失败"
        }
    }
}

public enum AISubtitlePauseReason: String, Codable, Equatable, Sendable {
    case userInitiated
    case systemSuspended
}

public struct AISubtitleChunkCheckpoint: Codable, Equatable, Sendable {
    public let completedChunkCount: Int
    public let totalChunkCount: Int
    public let accumulatedLines: [SubtitleLine]
    public let translateToChinese: Bool

    public init(
        completedChunkCount: Int,
        totalChunkCount: Int,
        accumulatedLines: [SubtitleLine],
        translateToChinese: Bool
    ) {
        self.completedChunkCount = completedChunkCount
        self.totalChunkCount = totalChunkCount
        self.accumulatedLines = accumulatedLines
        self.translateToChinese = translateToChinese
    }

    public func resumableState(totalChunkCount: Int, translateToChinese: Bool) -> (startIndex: Int, lines: [SubtitleLine])? {
        guard self.totalChunkCount == totalChunkCount,
              completedChunkCount > 0,
              completedChunkCount < totalChunkCount,
              self.translateToChinese == translateToChinese else {
            return nil
        }
        return (completedChunkCount, accumulatedLines)
    }
}

public struct AITranslationCheckpoint: Codable, Equatable, Sendable {
    public let completedCount: Int
    public let totalCount: Int
    public let translatedLines: [SubtitleLine]
    public let degradedCount: Int
    public let engine: AISubtitleTranslationEngineKind
    public let sourceLanguage: AISubtitleLanguage

    public init(
        completedCount: Int,
        totalCount: Int,
        translatedLines: [SubtitleLine],
        degradedCount: Int,
        engine: AISubtitleTranslationEngineKind,
        sourceLanguage: AISubtitleLanguage
    ) {
        self.completedCount = completedCount
        self.totalCount = totalCount
        self.translatedLines = translatedLines
        self.degradedCount = degradedCount
        self.engine = engine
        self.sourceLanguage = sourceLanguage
    }

    public func resumableState(
        totalCount: Int,
        engine: AISubtitleTranslationEngineKind,
        sourceLanguage: AISubtitleLanguage
    ) -> (startIndex: Int, lines: [SubtitleLine], degradedCount: Int)? {
        guard self.totalCount == totalCount,
              completedCount > 0,
              completedCount < totalCount,
              self.engine == engine,
              self.sourceLanguage == sourceLanguage else {
            return nil
        }
        return (completedCount, translatedLines, degradedCount)
    }
}

public struct AISubtitleJob: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let localWorkID: UUID
    public let workTitle: String
    public let trackID: String
    public let trackKey: String
    public let trackTitle: String
    public let audioURLString: String
    public let existingSubtitleURLString: String?
    public let duration: TimeInterval?
    public let mode: AISubtitleTaskMode
    public let sourceLanguage: AISubtitleLanguage
    public let translateToChinese: Bool
    public let asrEngine: AISubtitleASREngineKind
    public var multimodalOptions: AIMultimodalSubtitleOptions
    public let translationEngine: AISubtitleTranslationEngineKind
    public var translationOptions: AITranslationOptions
    public var status: AISubtitleJobStatus
    public var pauseReason: AISubtitlePauseReason?
    public var progress: Double
    public var stageDetail: String?
    public var errorMessage: String?
    public var degradedCueCount: Int
    public var hasIntermediateTranscript: Bool
    public let createdAt: Date

    public init(
        id: UUID,
        localWorkID: UUID,
        workTitle: String = "",
        trackID: String,
        trackKey: String,
        trackTitle: String,
        audioURLString: String,
        existingSubtitleURLString: String?,
        duration: TimeInterval?,
        mode: AISubtitleTaskMode,
        sourceLanguage: AISubtitleLanguage,
        translateToChinese: Bool,
        asrEngine: AISubtitleASREngineKind = .appleOffline,
        multimodalOptions: AIMultimodalSubtitleOptions = .default,
        translationEngine: AISubtitleTranslationEngineKind,
        translationOptions: AITranslationOptions = .default,
        status: AISubtitleJobStatus,
        pauseReason: AISubtitlePauseReason? = nil,
        progress: Double,
        stageDetail: String? = nil,
        errorMessage: String?,
        degradedCueCount: Int,
        hasIntermediateTranscript: Bool,
        createdAt: Date
    ) {
        self.id = id
        self.localWorkID = localWorkID
        self.workTitle = workTitle
        self.trackID = trackID
        self.trackKey = trackKey
        self.trackTitle = trackTitle
        self.audioURLString = audioURLString
        self.existingSubtitleURLString = existingSubtitleURLString
        self.duration = duration
        self.mode = mode
        self.sourceLanguage = sourceLanguage
        self.translateToChinese = translateToChinese
        self.asrEngine = asrEngine
        self.multimodalOptions = multimodalOptions
        self.translationEngine = translationEngine
        self.translationOptions = translationOptions
        self.status = status
        self.pauseReason = pauseReason
        self.progress = progress
        self.stageDetail = stageDetail
        self.errorMessage = errorMessage
        self.degradedCueCount = degradedCueCount
        self.hasIntermediateTranscript = hasIntermediateTranscript
        self.createdAt = createdAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        localWorkID = try container.decode(UUID.self, forKey: .localWorkID)
        workTitle = try container.decodeIfPresent(String.self, forKey: .workTitle) ?? ""
        trackID = try container.decode(String.self, forKey: .trackID)
        trackKey = try container.decode(String.self, forKey: .trackKey)
        trackTitle = try container.decode(String.self, forKey: .trackTitle)
        audioURLString = try container.decode(String.self, forKey: .audioURLString)
        existingSubtitleURLString = try container.decodeIfPresent(String.self, forKey: .existingSubtitleURLString)
        duration = try container.decodeIfPresent(TimeInterval.self, forKey: .duration)
        mode = try container.decode(AISubtitleTaskMode.self, forKey: .mode)
        sourceLanguage = try container.decode(AISubtitleLanguage.self, forKey: .sourceLanguage)
        translateToChinese = try container.decode(Bool.self, forKey: .translateToChinese)
        asrEngine = try container.decodeIfPresent(AISubtitleASREngineKind.self, forKey: .asrEngine) ?? .appleOffline
        multimodalOptions = try container.decodeIfPresent(AIMultimodalSubtitleOptions.self, forKey: .multimodalOptions) ?? .default
        translationEngine = try container.decode(AISubtitleTranslationEngineKind.self, forKey: .translationEngine)
        translationOptions = try container.decodeIfPresent(AITranslationOptions.self, forKey: .translationOptions) ?? .default
        status = try container.decode(AISubtitleJobStatus.self, forKey: .status)
        pauseReason = try container.decodeIfPresent(AISubtitlePauseReason.self, forKey: .pauseReason)
        progress = try container.decode(Double.self, forKey: .progress)
        stageDetail = try container.decodeIfPresent(String.self, forKey: .stageDetail)
        errorMessage = try container.decodeIfPresent(String.self, forKey: .errorMessage)
        degradedCueCount = try container.decode(Int.self, forKey: .degradedCueCount)
        hasIntermediateTranscript = try container.decode(Bool.self, forKey: .hasIntermediateTranscript)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
    }

    public var audioURL: URL? { URL(string: audioURLString) }
    public var existingSubtitleURL: URL? { existingSubtitleURLString.flatMap(URL.init(string:)) }

    public var statusLine: String {
        switch status {
        case .preparing, .transcribing, .translating:
            if let stageDetail, !stageDetail.isEmpty {
                return stageDetail
            }
            if status == .preparing {
                return status.displayTitle
            }
            let pct = Int((min(max(progress, 0), 1) * 100).rounded())
            return "\(status.displayTitle) \(pct)%"
        case .paused:
            return pauseReason == .systemSuspended ? "等待自动继续" : status.displayTitle
        default:
            return status.displayTitle
        }
    }
}

public struct AISubtitleTrackRecord: Codable, Equatable, Sendable {
    public let trackKey: String
    public let trackTitle: String
    public let fileName: String
    public let bilingual: Bool
    public let source: AISubtitleVTTOrigin
    public let languageCode: String
    public let degradedCueCount: Int
    public let updatedAt: Date

    public init(
        trackKey: String,
        trackTitle: String,
        fileName: String,
        bilingual: Bool,
        source: AISubtitleVTTOrigin,
        languageCode: String,
        degradedCueCount: Int,
        updatedAt: Date
    ) {
        self.trackKey = trackKey
        self.trackTitle = trackTitle
        self.fileName = fileName
        self.bilingual = bilingual
        self.source = source
        self.languageCode = languageCode
        self.degradedCueCount = degradedCueCount
        self.updatedAt = updatedAt
    }

    public var badgeText: String {
        bilingual ? "AI 双语" : "AI 字幕"
    }
}

public struct AISubtitleWorkManifest: Codable, Equatable, Sendable {
    public var records: [String: AISubtitleTrackRecord]

    public init(records: [String: AISubtitleTrackRecord] = [:]) {
        self.records = records
    }
}

public enum AISubtitleKey {
    public static func trackKey(raw: String) -> String {
        SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
