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
            onCheckpoint: @escaping @Sendable (AISubtitleChunkCheckpoint) async throws -> Void,
            onProgress: @escaping @Sendable (Double) -> Void
        ) async throws -> [SubtitleLine] {
            let ckpt = AISubtitleChunkCheckpoint(
                completedChunkCount: 1,
                totalChunkCount: 2,
                accumulatedLines: [SubtitleLine(start: 0, end: 1, text: audioURL.lastPathComponent)],
                translateToChinese: true
            )
            try await onCheckpoint(ckpt)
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
            .cloudCredentialMissing,
            .cloudInvalidCredential,
            .cloudInsufficientCredit,
            .cloudRateLimited,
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
            language: .japanese,
            modelID: nil,
            checkpoint: nil,
            onCheckpoint: { _ in },
            onProgress: { progress in
                progressBox.update(progress)
            }
        )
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
        let completedChunkCheckpoint = AISubtitleChunkCheckpoint(
            completedChunkCount: 5,
            totalChunkCount: 5,
            accumulatedLines: [SubtitleLine(start: 0, end: 1, text: "a")],
            translateToChinese: true
        )
        #expect(completedChunkCheckpoint.resumableState(totalChunkCount: 5, translateToChinese: true)?.startIndex == 5)
        #expect(completedChunkCheckpoint.resumableState(totalChunkCount: 4, translateToChinese: true) == nil)

        let translationCheckpoint = AITranslationCheckpoint(
            completedCount: 3,
            totalCount: 6,
            translatedLines: Array(repeating: SubtitleLine(start: 0, end: 1, originalText: "ja", translatedText: "zh"), count: 3),
            degradedCount: 1,
            engine: .cloudAI,
            sourceLanguage: .japanese
        )
        #expect(translationCheckpoint.resumableState(totalCount: 6, engine: .cloudAI, sourceLanguage: .japanese)?.degradedCount == 1)
        #expect(translationCheckpoint.resumableState(totalCount: 6, engine: .appleOffline, sourceLanguage: .japanese) == nil)
        let completedTranslationCheckpoint = AITranslationCheckpoint(
            completedCount: 6,
            totalCount: 6,
            translatedLines: Array(repeating: SubtitleLine(start: 0, end: 1, originalText: "ja", translatedText: "zh"), count: 6),
            degradedCount: 2,
            engine: .cloudAI,
            sourceLanguage: .japanese
        )
        #expect(completedTranslationCheckpoint.resumableState(totalCount: 6, engine: .cloudAI, sourceLanguage: .japanese)?.startIndex == 6)
        #expect(completedTranslationCheckpoint.resumableState(totalCount: 6, engine: .cloudAI, sourceLanguage: .japanese)?.degradedCount == 2)

        let sampleJob = AISubtitleJob(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            localWorkID: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
            trackID: "t1",
            trackKey: "k1",
            trackTitle: "Track 1",
            audioURLString: "file:///tmp/track.mp3",
            existingSubtitleURLString: nil,
            duration: nil,
            mode: .transcribeAudio,
            sourceLanguage: .japanese,
            translateToChinese: true,
            translationEngine: .cloudAI,
            status: .paused,
            pauseReason: .systemSuspended,
            progress: 0.42,
            errorMessage: nil,
            degradedCueCount: 0,
            hasIntermediateTranscript: false,
            createdAt: Date(timeIntervalSince1970: 0)
        )
        let encodedJob = try JSONEncoder().encode(sampleJob)
        var decodedJob = try JSONDecoder().decode(AISubtitleJob.self, from: encodedJob)
        #expect(decodedJob.workTitle.isEmpty)
        #expect(decodedJob.asrEngine == .appleOffline)
        #expect(decodedJob.audioURL?.lastPathComponent == "track.mp3")
        #expect(decodedJob.existingSubtitleURL == nil)
        #expect(decodedJob.statusLine == "切回前台后继续")
        #expect(decodedJob.displayState == .paused(isSystemSuspended: true))
        #expect(decodedJob.activeStageDetail == nil)
        #expect(decodedJob.multimodalOptions == .default)
        #expect(decodedJob.translationOptions == .default)

        decodedJob.status = .preparing
        #expect(decodedJob.statusLine == "准备中")
        decodedJob.stageDetail = "第 2/4 片 · 已出 31 条"
        #expect(decodedJob.statusLine == "准备中")
        #expect(decodedJob.activeStageDetail == "第 2/4 片 · 已出 31 条")
        decodedJob.stageDetail = "   "
        #expect(decodedJob.activeStageDetail == nil)
        decodedJob.stageDetail = "第 2/4 片"
        decodedJob.status = .queued
        #expect(decodedJob.activeStageDetail == nil)
        decodedJob.stageDetail = nil
        decodedJob.status = .transcribing
        #expect(decodedJob.statusLine == "识别中 42%")
        decodedJob.status = .completed
        #expect(decodedJob.statusLine == "已完成")
        #expect(decodedJob.activeStageDetail == nil)

        let roundTripped = try JSONDecoder().decode(AISubtitleJob.self, from: JSONEncoder().encode(decodedJob))
        #expect(roundTripped == decodedJob)

        #expect(!decodedJob.canSkipFailedUnit)

        let translateJob = AISubtitleJob(
            id: UUID(),
            localWorkID: UUID(),
            workTitle: "Work",
            trackID: "t2",
            trackKey: "k2",
            trackTitle: "02.vtt",
            audioURLString: "file:///tmp/02.vtt",
            existingSubtitleURLString: "file:///tmp/02.vtt",
            duration: nil,
            mode: .translateExistingSubtitle,
            sourceLanguage: .japanese,
            translateToChinese: true,
            asrEngine: .appleOffline,
            translationEngine: .appleOffline,
            status: .failed,
            progress: 0.5,
            errorMessage: "failed",
            degradedCueCount: 0,
            hasIntermediateTranscript: false,
            createdAt: Date(timeIntervalSince1970: 0)
        )
        #expect(!translateJob.canSkipFailedUnit)
        #expect(translateJob.skipFailedUnitTitle == "跳过此句")
        let pureOfflineAsrJob = AISubtitleJob(
            id: UUID(),
            localWorkID: UUID(),
            workTitle: "Work",
            trackID: "t3",
            trackKey: "k3",
            trackTitle: "03.mp3",
            audioURLString: "file:///tmp/03.mp3",
            existingSubtitleURLString: nil,
            duration: 60,
            mode: .transcribeAudio,
            sourceLanguage: .japanese,
            translateToChinese: false,
            asrEngine: .appleOffline,
            translationEngine: .appleOffline,
            status: .failed,
            progress: 0.2,
            errorMessage: "failed",
            degradedCueCount: 0,
            hasIntermediateTranscript: false,
            createdAt: Date(timeIntervalSince1970: 0)
        )
        #expect(!pureOfflineAsrJob.canSkipFailedUnit)

        #expect(AISubtitleServiceMode(asrEngine: .cloudAI) == .cloudAI)
        #expect(AISubtitleServiceMode(translationEngine: .appleOffline) == .onDeviceOffline)
        #expect(!AISubtitleServiceMode.cloudAI.displayTitle.isEmpty)
        #expect(!AISubtitleServiceMode.cloudAI.subtitleDescription.isEmpty)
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
