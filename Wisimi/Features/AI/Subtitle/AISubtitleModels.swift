import CryptoKit
import Foundation

nonisolated enum AISubtitleLanguage: String, CaseIterable, Codable, Sendable, Identifiable {
    case auto
    case japanese
    case english
    case chinese
    case korean

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: "自动（默认日语）"
        case .japanese: "日语"
        case .english: "英语"
        case .chinese: "中文"
        case .korean: "韩语"
        }
    }

    var shortName: String {
        switch self {
        case .auto: "自动"
        case .japanese: "日语"
        case .english: "英语"
        case .chinese: "中文"
        case .korean: "韩语"
        }
    }

    var localeIdentifier: String {
        switch self {
        case .auto, .japanese: "ja-JP"
        case .english: "en-US"
        case .chinese: "zh-CN"
        case .korean: "ko-KR"
        }
    }

    var speechLocale: Locale {
        Locale(identifier: localeIdentifier)
    }

    var translationLanguage: Locale.Language {
        switch self {
        case .auto, .japanese: Locale.Language(identifier: "ja")
        case .english: Locale.Language(identifier: "en")
        case .chinese: Locale.Language(identifier: "zh-Hans")
        case .korean: Locale.Language(identifier: "ko")
        }
    }

    var iso639Code: String? {
        switch self {
        case .auto: nil
        case .japanese: "ja"
        case .english: "en"
        case .chinese: "zh"
        case .korean: "ko"
        }
    }

    var isChinese: Bool {
        self == .chinese
    }
}

nonisolated enum AISubtitleASREngineKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case appleOffline
    case openRouter

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .appleOffline: "系统离线识别（免费）"
        case .openRouter: "OpenRouter 云端听译（推荐）"
        }
    }
}

nonisolated enum AISubtitleTranslationEngineKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case appleOffline
    case openRouter

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .appleOffline: "系统离线翻译（免费）"
        case .openRouter: "OpenRouter AI 润色"
        }
    }
}

nonisolated enum AISubtitleTaskMode: String, Codable, Sendable {
    case transcribeAudio
    case translateExistingSubtitle

    var displayName: String {
        switch self {
        case .transcribeAudio: "语音转字幕"
        case .translateExistingSubtitle: "翻译现有字幕"
        }
    }
}

nonisolated enum AISubtitleJobStatus: String, Codable, Sendable {
    case queued
    case preparing
    case transcribing
    case translating
    case paused
    case completed
    case failed

    var isActive: Bool {
        switch self {
        case .queued, .preparing, .transcribing, .translating: true
        case .paused, .completed, .failed: false
        }
    }

    var isFinished: Bool {
        self == .completed
    }

    var displayTitle: String {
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

nonisolated enum AISubtitlePauseReason: String, Codable, Equatable, Sendable {
    case userInitiated
    case systemSuspended
}

nonisolated struct AISubtitleChunkCheckpoint: Codable, Equatable, Sendable {
    let completedChunkCount: Int
    let totalChunkCount: Int
    let accumulatedLines: [SubtitleLine]
    let translateToChinese: Bool

    func resumableState(totalChunkCount: Int, translateToChinese: Bool) -> (startIndex: Int, lines: [SubtitleLine])? {
        guard self.totalChunkCount == totalChunkCount,
              completedChunkCount > 0,
              completedChunkCount < totalChunkCount,
              self.translateToChinese == translateToChinese else {
            return nil
        }
        return (completedChunkCount, accumulatedLines)
    }
}

nonisolated struct AITranslationCheckpoint: Codable, Equatable, Sendable {
    let completedCount: Int
    let totalCount: Int
    let translatedLines: [SubtitleLine]
    let degradedCount: Int
    let engine: AISubtitleTranslationEngineKind
    let sourceLanguage: AISubtitleLanguage

    func resumableState(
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

nonisolated struct AISubtitleJob: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let localWorkID: UUID
    let workTitle: String
    let trackID: String
    let trackKey: String
    let trackTitle: String
    let audioURLString: String
    let existingSubtitleURLString: String?
    let duration: TimeInterval?
    let mode: AISubtitleTaskMode
    let sourceLanguage: AISubtitleLanguage
    let translateToChinese: Bool
    let asrEngine: AISubtitleASREngineKind
    var multimodalOptions: AIMultimodalSubtitleOptions
    let translationEngine: AISubtitleTranslationEngineKind
    var translationOptions: AITranslationOptions
    var status: AISubtitleJobStatus
    var pauseReason: AISubtitlePauseReason?
    var progress: Double
    var stageDetail: String?
    var errorMessage: String?
    var degradedCueCount: Int
    var hasIntermediateTranscript: Bool
    let createdAt: Date

    init(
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

    init(from decoder: Decoder) throws {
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

    var audioURL: URL? { URL(string: audioURLString) }
    var existingSubtitleURL: URL? { existingSubtitleURLString.flatMap(URL.init(string:)) }

    var statusLine: String {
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

nonisolated struct AISubtitleRequestItem: Sendable {
    let localWorkID: UUID
    let workTitle: String
    let track: TrackNode
    let existingSubtitleURL: URL?
    let mode: AISubtitleTaskMode

    init(
        localWorkID: UUID,
        workTitle: String = "",
        track: TrackNode,
        existingSubtitleURL: URL?,
        mode: AISubtitleTaskMode
    ) {
        self.localWorkID = localWorkID
        self.workTitle = workTitle
        self.track = track
        self.existingSubtitleURL = existingSubtitleURL
        self.mode = mode
    }
}

nonisolated struct AISubtitleTrackRecord: Codable, Equatable, Sendable {
    let trackKey: String
    let trackTitle: String
    let fileName: String
    let bilingual: Bool
    let source: AISubtitleVTTOrigin
    let languageCode: String
    let degradedCueCount: Int
    let updatedAt: Date

    var badgeText: String {
        bilingual ? "AI 双语" : "AI 字幕"
    }
}

nonisolated struct AISubtitleWorkManifest: Codable, Equatable, Sendable {
    var records: [String: AISubtitleTrackRecord] = [:]
}

nonisolated enum AISubtitleKey {
    static func trackKey(for track: TrackNode) -> String {
        let raw = track.hash ?? track.playbackURL?.lastPathComponent ?? track.title
        return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
