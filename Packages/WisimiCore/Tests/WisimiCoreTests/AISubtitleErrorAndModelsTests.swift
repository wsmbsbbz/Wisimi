import AVFoundation
import Foundation
import Testing
@testable import WisimiCore

@Suite("AISubtitleErrorAndModels")
struct AISubtitleErrorAndModelsTests {
    private struct StubTranscriptionProvider: AudioTranscriptionProviding {
        func transcribe(
            audioURL: URL,
            language: AISubtitleLanguage,
            modelID: String?,
            checkpoint: AISubtitleChunkCheckpoint?,
            onCheckpoint: @escaping @Sendable (AISubtitleChunkCheckpoint) async -> Void,
            onProgress: @escaping @Sendable (Double) -> Void
        ) async throws -> [SubtitleLine] {
            let ckpt = AISubtitleChunkCheckpoint(
                completedChunkCount: 1,
                totalChunkCount: 2,
                accumulatedLines: [SubtitleLine(start: 0, end: 1, text: audioURL.lastPathComponent)],
                translateToChinese: true
            )
            await onCheckpoint(ckpt)
            onProgress(1.0)
            return ckpt.accumulatedLines
        }
    }

    @Test
    func errorDescriptionsAndTranscriptionDefaultOverload() async throws {
        let allErrors: [AISubtitleError] = [
            .missingAudioFile,
            .speechUnavailableOnDevice,
            .unsupportedLanguage("fr"),
            .speechAssetDownloadFailed("net"),
            .transcriptionFailed("bad"),
            .audioExtractionFailed,
            .noSpeechDetected,
            .missingExistingSubtitle,
            .existingSubtitleUnreadable,
            .translationLanguagePackMissing("日本語"),
            .openRouterTokenMissing,
            .openRouterInvalidCredential,
            .openRouterInsufficientCredit,
            .openRouterRateLimited,
            .translationFailed("timeout"),
            .multimodalChunkFailed(chunkIndex: 1, totalChunks: 3, reason: "502")
        ]
        for error in allErrors {
            let description = try #require(error.errorDescription)
            #expect(!description.isEmpty)
        }

        final class ProgressBox: @unchecked Sendable {
            private let lock = NSLock()
            private var stored = 0.0

            var value: Double {
                lock.lock()
                defer { lock.unlock() }
                return stored
            }

            func update(_ newValue: Double) {
                lock.lock()
                stored = newValue
                lock.unlock()
            }
        }

        let progressBox = ProgressBox()
        let provider: any AudioTranscriptionProviding = StubTranscriptionProvider()
        let lines = try await provider.transcribe(
            audioURL: URL(fileURLWithPath: "/tmp/sample.mp3"),
            language: .japanese
        ) { progress in
            progressBox.update(progress)
        }
        #expect(lines.count == 1)
        #expect(lines[0].originalText == "sample.mp3")
        #expect(progressBox.value == 1.0)
    }

    @Test
    func wordLevelTokenAndPCMReaderBoxBehavior() async throws {
        let token = WordLevelSpeechToken(
            start: 1.0,
            end: 1.5,
            text: "夜",
            romaji: "yoru",
            hiragana: "よる",
            confidence: 0.92
        )
        let encoded = try JSONEncoder().encode(token)
        let decoded = try JSONDecoder().decode(WordLevelSpeechToken.self, from: encoded)
        #expect(decoded == token)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisimi-pcmbox-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let wavURL = dir.appendingPathComponent("tiny.wav")
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600)!
        buffer.frameLength = 1600
        try AVAudioFile(
            forWriting: wavURL,
            settings: format.settings,
            commonFormat: .pcmFormatInt16,
            interleaved: true
        ).write(from: buffer)

        let asset = AVURLAsset(url: wavURL)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try #require(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        let box = PCMReaderBox(reader: reader, output: output)

        #expect(box.resolvedStartOffset(fallback: 3.5) == 3.5)
        let invalidResult = box.relativeTimestamp(from: .invalid)
        #expect(!invalidResult.isValid)
        #expect(box.relativeTimestamp(from: CMTime(seconds: 2, preferredTimescale: 600)) == .zero)
        #expect(box.relativeTimestamp(from: CMTime(seconds: 1, preferredTimescale: 600)) == .zero)
        #expect(abs(box.relativeTimestamp(from: CMTime(seconds: 4.5, preferredTimescale: 600)).seconds - 2.5) < 0.01)
        #expect(abs(box.resolvedStartOffset(fallback: 3.5) - 2.0) < 0.01)
    }

    @Test
    func languageEnumsCheckpointsAndManifestModels() throws {
        for language in AISubtitleLanguage.allCases {
            #expect(language.id == language.rawValue)
            #expect(!language.displayName.isEmpty)
            #expect(!language.shortName.isEmpty)
            #expect(!language.localeIdentifier.isEmpty)
            #expect(language.speechLocale.identifier.contains(language.localeIdentifier.prefix(2)))
            _ = language.translationLanguage
            #expect((language == .auto) == (language.iso639Code == nil))
            #expect(language.isChinese == (language == .chinese))
        }

        for engine in AISubtitleASREngineKind.allCases {
            #expect(engine.id == engine.rawValue && !engine.displayName.isEmpty)
        }
        for engine in AISubtitleTranslationEngineKind.allCases {
            #expect(engine.id == engine.rawValue && !engine.displayName.isEmpty)
        }
        #expect(!AISubtitleTaskMode.transcribeAudio.displayName.isEmpty)
        #expect(!AISubtitleTaskMode.translateExistingSubtitle.displayName.isEmpty)

        let statuses: [AISubtitleJobStatus] = [
            .queued, .preparing, .transcribing, .translating, .paused, .completed, .failed
        ]
        for status in statuses {
            #expect(!status.displayTitle.isEmpty)
            #expect(status.isFinished == (status == .completed))
            let expectedActive = [.queued, .preparing, .transcribing, .translating].contains(status)
            #expect(status.isActive == expectedActive)
        }

        let chunkCheckpoint = AISubtitleChunkCheckpoint(
            completedChunkCount: 2,
            totalChunkCount: 5,
            accumulatedLines: [SubtitleLine(start: 0, end: 1, text: "a")],
            translateToChinese: true
        )
        #expect(chunkCheckpoint.resumableState(totalChunkCount: 5, translateToChinese: true)?.startIndex == 2)
        #expect(chunkCheckpoint.resumableState(totalChunkCount: 4, translateToChinese: true) == nil)

        let translationCheckpoint = AITranslationCheckpoint(
            completedCount: 3,
            totalCount: 6,
            translatedLines: [SubtitleLine(start: 0, end: 1, originalText: "ja", translatedText: "zh")],
            degradedCount: 1,
            engine: .openRouter,
            sourceLanguage: .japanese
        )
        #expect(translationCheckpoint.resumableState(totalCount: 6, engine: .openRouter, sourceLanguage: .japanese)?.degradedCount == 1)
        #expect(translationCheckpoint.resumableState(totalCount: 6, engine: .appleOffline, sourceLanguage: .japanese) == nil)

        let legacyJSON = """
        {
          "id": "00000000-0000-0000-0000-000000000001",
          "localWorkID": "00000000-0000-0000-0000-000000000002",
          "trackID": "t1",
          "trackKey": "k1",
          "trackTitle": "Track 1",
          "audioURLString": "file:///tmp/track.mp3",
          "mode": "transcribeAudio",
          "sourceLanguage": "japanese",
          "translateToChinese": true,
          "translationEngine": "openRouter",
          "status": "paused",
          "pauseReason": "systemSuspended",
          "progress": 0.42,
          "degradedCueCount": 0,
          "hasIntermediateTranscript": false,
          "createdAt": 0
        }
        """
        var decodedJob = try JSONDecoder().decode(AISubtitleJob.self, from: Data(legacyJSON.utf8))
        #expect(decodedJob.workTitle.isEmpty)
        #expect(decodedJob.asrEngine == .appleOffline)
        #expect(decodedJob.audioURL?.lastPathComponent == "track.mp3")
        #expect(decodedJob.existingSubtitleURL == nil)
        #expect(decodedJob.statusLine == "切回前台后继续")
        #expect(decodedJob.displayState == .paused(isSystemSuspended: true))

        decodedJob.status = .preparing
        #expect(decodedJob.statusLine == "准备中")
        decodedJob.stageDetail = "第 2/4 片 · 已出 31 条"
        #expect(decodedJob.statusLine == "准备中")
        decodedJob.stageDetail = nil
        decodedJob.status = .transcribing
        #expect(decodedJob.statusLine == "识别中 42%")
        decodedJob.status = .completed
        #expect(decodedJob.statusLine == "已完成")

        #expect(AISubtitleServiceMode(asrEngine: .openRouter) == .cloudOpenRouter)
        #expect(AISubtitleServiceMode(translationEngine: .appleOffline) == .onDeviceOffline)
        #expect(!AISubtitleServiceMode.cloudOpenRouter.displayTitle.isEmpty)
        #expect(!AISubtitleServiceMode.cloudOpenRouter.subtitleDescription.isEmpty)
        #expect(!AISubtitleServiceMode.onDeviceOffline.translationTitle.isEmpty)
        #expect(!AISubtitleServiceMode.onDeviceOffline.translationDescription.isEmpty)

        let recordBilingual = AISubtitleTrackRecord(
            trackKey: AISubtitleKey.trackKey(raw: "work/01.mp3"),
            trackTitle: "01.mp3",
            fileName: "01.vtt",
            bilingual: true,
            source: .asr,
            languageCode: "ja",
            degradedCueCount: 0,
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        let recordSingle = AISubtitleTrackRecord(
            trackKey: "single",
            trackTitle: "02.mp3",
            fileName: "02.vtt",
            bilingual: false,
            source: .translate,
            languageCode: "ja",
            degradedCueCount: 0,
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        #expect(recordBilingual.trackKey.count == 64)
        #expect(recordBilingual.badgeText == "AI 双语")
        #expect(recordSingle.badgeText == "AI 字幕")
        #expect(AISubtitleError.transientNetworkInterrupted("socket reset").localizedDescription.contains("系统中断"))
        let manifest = AISubtitleWorkManifest(records: [recordBilingual.trackKey: recordBilingual])
        #expect(manifest.records.count == 1)
    }
}
