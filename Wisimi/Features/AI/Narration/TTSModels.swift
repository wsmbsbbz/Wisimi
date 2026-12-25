import AudioToolbox
import CryptoKit
import Foundation
import WisimiCore

struct TTSVoice: Identifiable, Hashable {
    let id: String
    let displayName: String
}

struct TTSModelCapabilities {
    let voices: [TTSVoice]
    let speechRateRange: ClosedRange<Double>?

    var supportsVoiceSelection: Bool { voices.count > 1 }
    var supportsSpeechRate: Bool { speechRateRange != nil }
}

enum TTSModelID: String, CaseIterable, Identifiable {
    case edge = "edge/zh-CN-XiaoxiaoNeural"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .edge: "Edge 中文晓晓（免费）"
        }
    }

    var capabilities: TTSModelCapabilities {
        switch self {
        case .edge:
            TTSModelCapabilities(
                voices: [TTSVoice(id: "zh-CN-XiaoxiaoNeural", displayName: "晓晓")],
                speechRateRange: 1...1.25
            )
        }
    }

    var voices: [TTSVoice] { capabilities.voices }

    var defaultVoiceID: String { voices[0].id }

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
}

enum TTSCache {
    private static let schemaVersion = 6

    static func fingerprint(for request: TTSSynthesisRequest) -> String {
        let components = [
            "schema:\(schemaVersion)",
            "provider:edge",
            "model:\(request.model.rawValue)",
            "mapping:\(request.model.adapterMappingVersion)",
            "voice:\(request.normalizedVoiceID)",
            "instructions:",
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
        let status = AudioFileOpenURL(url as CFURL, .readPermission, kAudioFileMP3Type, &audioFile)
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

    nonisolated static func pruneIfNeeded(
        in directory: URL? = nil,
        maxBytes: Int64 = 50_000_000,
        maxFiles: Int = 200
    ) {
        let manager = FileManager.default
        let targetDir = directory ?? manager.temporaryDirectory
            .appendingPathComponent("wisimi-tts-v2", isDirectory: true)
        guard manager.fileExists(atPath: targetDir.path) else { return }
        let urls: [URL]
        do {
            urls = try manager.contentsOfDirectory(
                at: targetDir,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                options: .skipsHiddenFiles
            )
        } catch {
            DiagnosticLogService.shared.record(
                level: .debug,
                category: "TTSCache",
                message: "List cache failed: \(error.localizedDescription)"
            )
            return
        }

        struct Entry {
            let url: URL
            let modifiedAt: Date
            let size: Int64
        }

        var entries: [Entry] = []
        var totalBytes: Int64 = 0
        for url in urls where url.pathExtension.lowercased() == "mp3" {
            let values: URLResourceValues
            do {
                values = try url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            } catch {
                DiagnosticLogService.shared.record(
                    level: .debug,
                    category: "TTSCache",
                    message: "Read cache metadata failed: \(error.localizedDescription)"
                )
                continue
            }
            let size = Int64(values.fileSize ?? 0)
            let modified = values.contentModificationDate ?? .distantPast
            entries.append(Entry(url: url, modifiedAt: modified, size: size))
            totalBytes += size
        }

        guard entries.count > maxFiles || totalBytes > maxBytes else { return }
        entries.sort { $0.modifiedAt < $1.modifiedAt }
        var remainingCount = entries.count
        for entry in entries {
            guard remainingCount > maxFiles || totalBytes > maxBytes else { break }
            do {
                try manager.removeItem(at: entry.url)
                remainingCount -= 1
                totalBytes -= entry.size
            } catch {
                DiagnosticLogService.shared.record(
                    level: .debug,
                    category: "TTSCache",
                    message: "Prune cache file failed: \(error.localizedDescription)"
                )
            }
        }
    }
}

@MainActor
protocol TTSProviderSynthesizing {
    func synthesize(_ request: TTSSynthesisRequest, to outputURL: URL) async throws
}

enum TTSSynthesisError: LocalizedError, Equatable {
    case unsupportedConfiguration
    case invalidResponse
    case emptyAudio
    case timeout
    case transport

    var errorDescription: String? {
        switch self {
        case .unsupportedConfiguration: "客户端阻止了当前模型不支持的 TTS 配置"
        case .invalidResponse: "TTS 服务返回了无法识别的响应"
        case .emptyAudio: "TTS 服务未返回有效音频"
        case .timeout: "TTS 请求超时"
        case .transport: "TTS 网络请求失败"
        }
    }
}
