import AVFoundation
import Foundation
import Testing
@testable import Wisimi
import WisimiCore

@Suite("AI Subtitle Incremental Integration", .serialized)
@MainActor
struct AISubtitleIncrementalIntegrationTests {
    private static func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisimi-wsm29-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func makeWork(id: UUID, title: String, circle: String? = nil) -> WorkPresentation {
        WorkPresentation(
            reference: .local(id),
            title: title,
            circle: circle,
            duration: 180,
            rating: nil,
            sales: nil,
            catalogCode: nil,
            hasSubtitle: false,
            coverURL: nil,
            tags: [],
            voiceActors: []
        )
    }

    private static func makeLocalTrack(title: String, url: URL, type: String = "audio") throws -> TrackNode {
        let json = """
        {"type":"\(type)","title":"\(title)","hash":"\(UUID().uuidString)","duration":180,"mediaDownloadUrl":"\(url.absoluteString)"}
        """
        return try JSONDecoder().decode(TrackNode.self, from: Data(json.utf8))
    }

    private static func makePlayer(
        storage: AISubtitleStorage,
        ttsProvider: (any TTSProviderSynthesizing)? = nil,
        previewProvider: SubtitleTrackController.PreviewLoader? = nil,
        defaults: UserDefaults
    ) -> WorkAudioPlayer {
        let settings = AINarrationSettings(defaults: defaults)
        settings.model = .edge
        let coordinator = TTSCoordinator(
            edge: ttsProvider ?? RecordingTTSProvider(),
            cacheDirectory: FileManager.default.temporaryDirectory
                .appendingPathComponent("wisimi-tts-\(UUID().uuidString)", isDirectory: true)
        )
        let source = WorkSource(client: makeStubClient(), library: .shared)
        let player = WorkAudioPlayer(
            source: source,
            narrationSettings: settings,
            subtitleStorage: storage,
            synthesis: coordinator,
            subtitlePreviewProvider: previewProvider
        )
        player.isOutputPlaying = { _ in true }
        return player
    }

    @Test func cloudIncrementalDeliveryFinalizeOrderAndNarrationContinuity() async throws {
        let root = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "WSM29-Cloud-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            Issue.record("Failed to create UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        let audioURL = root.appendingPathComponent("01.mp3")
        try FileManager.default.copyItem(at: TestFixtures.silenceMP3URL, to: audioURL)
        let track = try Self.makeLocalTrack(title: "01.mp3", url: audioURL)
        let workID = UUID()
        let storage = AISubtitleStorage(directory: root.appendingPathComponent("LocalWorks", isDirectory: true))
        let queueURL = root.appendingPathComponent("queue.json")
        let tts = RecordingTTSProvider()

        let cue1 = SubtitleLine(start: 0.0, end: 6.0, originalText: "おはよう", translatedText: "早安")
        let cue2 = SubtitleLine(start: 10.0, end: 15.0, originalText: "元気ですか", translatedText: "你还好吗")
        let engine = SteppedMultimodalEngine(steps: [
            ([cue1], 28.0),
            ([cue1, cue2], 56.0)
        ])

        var storeRef: AISubtitleStore?
        var finalizedJobWasCompleted = false
        var finalizedPreviewWasCleared = false
        let player = Self.makePlayer(storage: storage, ttsProvider: tts, defaults: defaults)
        let work = Self.makeWork(id: workID, title: "测试作品", circle: "社团")
        player.applyRestoredPlayback(
            context: (queue: [track], siblings: [track], index: 0),
            work: work,
            coverURL: nil,
            resumePosition: 0
        )
        await player.loadTask?.value
        player.player.replaceCurrentItem(with: nil)
        player.simulatePlayback(position: 0.0, duration: 180, state: .playing)
        player.setNarrationEnabled(true)

        let store = AISubtitleStore(
            storage: storage,
            multimodalEngine: engine,
            queueURL: queueURL,
            isAppBackgroundedProvider: { false },
            onSubtitleEvent: { [weak player] event in
                if case .finalized = event, let storeRef {
                    finalizedJobWasCompleted = storeRef.jobs.first?.status == .completed
                    finalizedPreviewWasCleared = storeRef.cachedPreview(localWorkID: workID, track: track) == nil
                }
                player?.handleSubtitleEvent(event)
            }
        )
        storeRef = store

        store.enqueue(
            items: [AISubtitleRequestItem(localWorkID: workID, workTitle: "测试作品", track: track, existingSubtitleURL: nil, mode: .transcribeAudio)],
            sourceLanguage: .japanese,
            translateToChinese: true,
            asrEngine: .cloudAI,
            translationEngine: .cloudAI
        )

        // Step 1 arrives: live preview populates player and starts narration with frontier cutoff == duration (180s).
        await engine.releaseNext()
        try await waitUntil { player.subtitles.count == 1 && player.narrationPlayer.currentItem != nil }
        let firstPreview = try #require(store.cachedPreview(localWorkID: workID, track: track))
        let firstChunkID = player.subtitles[0].id
        let activeNarrationItem = player.narrationPlayer.currentItem
        #expect(player.activeSubtitleSource == .aiGenerated)
        #expect(player.activeSubtitlePreview?.generatedThrough == 28.0)
        #expect(player.lastNarrationWindow?.upperBound == 180.0)

        // Step 2 arrives: narration must NOT be interrupted, prefix ID stays identical, and cutoff tightens to cue2.start (10s).
        await engine.releaseNext()
        try await waitUntil { player.subtitles.count == 2 }
        #expect(player.subtitles[0].id == firstChunkID)
        #expect(player.narrationPlayer.currentItem === activeNarrationItem)
        #expect(player.lastNarrationWindow?.upperBound == 10.0)

        let job = try #require(store.jobs.first)
        #expect(job.stageDetail?.contains("2/2") == true)
        store.publishLivePreview(firstPreview, jobID: job.id, runID: store.activeRunID, stageDetail: "1/2")
        #expect(store.jobs.first?.stageDetail == job.stageDetail)
        #expect(store.cachedPreview(localWorkID: workID, track: track)?.completedUnits == 2)

        let detail = try #require(await engine.stageHandler)
        store.activeJobID = UUID()
        detail("过期进度")
        #expect(store.jobs.first?.stageDetail == job.stageDetail)
        store.activeJobID = job.id
        detail("正在对齐")
        #expect(store.jobs.first?.stageDetail == "正在对齐")

        // Finalize with alignment shift and VTT round-trip (fresh UUIDs): narration STILL stays uninterrupted.
        await engine.releaseFinalize(finalLines: [
            SubtitleLine(start: 0.0, end: 6.2, originalText: "おはよう", translatedText: "早安"),
            SubtitleLine(start: 10.2, end: 15.0, originalText: "元気ですか", translatedText: "你还好吗")
        ])
        try await waitUntil { store.jobs.first?.status == .completed && player.activeSubtitlePreview == nil }
        try await waitUntil { player.subtitles.first?.end == 6.2 }

        #expect(finalizedJobWasCompleted)
        #expect(finalizedPreviewWasCleared)
        #expect(player.subtitles[0].id == firstChunkID)
        #expect(player.subtitles[1].start == 10.2)
        #expect(player.narrationPlayer.currentItem === activeNarrationItem)
        #expect(tts.requestedTexts.filter { $0 == "早安" }.count == 1)
        player.pauseCurrent()
    }

    @Test func cancelRaceDropsLateCheckpointAndRevertsRegeneration() async throws {
        let root = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "WSM29-Cancel-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return }
        defer { defaults.removePersistentDomain(forName: suite) }

        let audioURL = root.appendingPathComponent("02.mp3")
        try FileManager.default.copyItem(at: TestFixtures.silenceMP3URL, to: audioURL)
        let oldVTT = root.appendingPathComponent("02.ai.zh.vtt")
        let oldVTTContent = VTTWriter.render(
            [SubtitleLine(start: 0, end: 5, originalText: "旧原文", translatedText: "旧译文")],
            header: AISubtitleVTTHeader(bilingual: true, source: .asr, languageCode: "ja")
        )
        try oldVTTContent.write(to: oldVTT, atomically: true, encoding: .utf8)

        let track = try Self.makeLocalTrack(title: "02.mp3", url: audioURL)
        let oldSubNode = try Self.makeLocalTrack(title: "02.ai.zh.vtt", url: oldVTT, type: "text")
        let workID = UUID()
        let storage = AISubtitleStorage(directory: root.appendingPathComponent("LocalWorks", isDirectory: true))
        let queueURL = root.appendingPathComponent("queue.json")

        let newCue = SubtitleLine(start: 0, end: 4, originalText: "旧原文", translatedText: "新译文")
        let newCue2 = SubtitleLine(start: 8, end: 12, originalText: "第二片原文", translatedText: "第二片译文")
        let engine = SteppedMultimodalEngine(steps: [
            ([newCue], 28.0),
            ([newCue, newCue2], 56.0)
        ])

        let player = Self.makePlayer(storage: storage, defaults: defaults)
        let work = Self.makeWork(id: workID, title: "重生成作品")
        player.applyRestoredPlayback(
            context: (queue: [track], siblings: [track, oldSubNode], index: 0),
            work: work,
            coverURL: nil,
            resumePosition: 0
        )
        await player.loadTask?.value
        player.player.replaceCurrentItem(with: nil)
        let oldLine0ID = try #require(player.subtitles.first?.id)
        #expect(player.subtitles.first?.translatedText == "旧译文")

        let store = AISubtitleStore(
            storage: storage,
            multimodalEngine: engine,
            queueURL: queueURL,
            isAppBackgroundedProvider: { false },
            onSubtitleEvent: { [weak player] event in player?.handleSubtitleEvent(event) }
        )

        store.enqueue(
            items: [AISubtitleRequestItem(localWorkID: workID, workTitle: "重生成作品", track: track, existingSubtitleURL: nil, mode: .transcribeAudio)],
            sourceLanguage: .japanese,
            translateToChinese: true,
            asrEngine: .cloudAI,
            translationEngine: .cloudAI
        )
        // Before chunk 1 arrives, old completed AI subtitle stays visible.
        #expect(player.subtitles.first?.translatedText == "旧译文")

        // Chunk 1 arrives -> switches to new live preview and preserves line 0 ID.
        await engine.releaseNext()
        try await waitUntil { player.subtitles.first?.translatedText == "新译文" }
        #expect(player.subtitles[0].id == oldLine0ID)

        // Chunk 2 arrives -> line 0 ID must NOT flip back to raw projector UUID.
        await engine.releaseNext()
        try await waitUntil { player.subtitles.count == 2 }
        #expect(player.subtitles[0].id == oldLine0ID)

        // Cancel regeneration -> instantly reverts back to old completed AI .vtt.
        let jobID = try #require(store.jobs.first?.id)
        store.cancel(jobID: jobID)
        try await waitUntil { player.subtitles.first?.translatedText == "旧译文" && player.activeSubtitlePreview == nil }
        #expect(store.cachedPreview(localWorkID: workID, track: track) == nil)

        // Late stale checkpoint arriving after cancel must be ignored and never repopulate preview.
        let lateSnapshot = AISubtitlePreviewSnapshot(
            jobID: jobID,
            localWorkID: workID,
            trackKey: AISubtitleKey.trackKey(for: track),
            trackID: track.id,
            trackTitle: track.title,
            mediaURLString: audioURL.absoluteString,
            kind: .prefixTranscription,
            expectsChineseTranslation: true,
            lines: [newCue],
            generatedThrough: 56.0,
            completedUnits: 2,
            totalUnits: 2,
            sequence: store.nextPreviewSequence()
        )
        store.publishLivePreview(lateSnapshot, jobID: jobID, runID: store.activeRunID, stageDetail: "late")
        #expect(store.cachedPreview(localWorkID: workID, track: track) == nil)
        #expect(player.subtitles.first?.translatedText == "旧译文")
        player.pauseCurrent()
    }

    @Test func detailPageSubtitleNodeMatchingMutualExclusionAndColdHydration() async throws {
        let root = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let audioURL = root.appendingPathComponent("03.mp3")
        let subURL = root.appendingPathComponent("03.lrc")
        try FileManager.default.copyItem(at: TestFixtures.silenceMP3URL, to: audioURL)
        try "[00:01.00]こんにちは\n[00:05.00]おやすみ\n".write(to: subURL, atomically: true, encoding: .utf8)

        let audioTrack = try Self.makeLocalTrack(title: "03.mp3", url: audioURL)
        let subTrack = try Self.makeLocalTrack(title: "03.lrc", url: subURL, type: "text")
        let workID = UUID()
        let storage = AISubtitleStorage(directory: root.appendingPathComponent("LocalWorks", isDirectory: true))
        let queueURL = root.appendingPathComponent("queue.json")

        let translatedLine0 = SubtitleLine(start: 1, end: 5, originalText: "こんにちは", translatedText: "你好")
        let subKey = AISubtitleKey.trackKey(for: subTrack)
        let persistedJob = AISubtitleJob(
            id: UUID(),
            localWorkID: workID,
            workTitle: "冷启作品",
            trackID: subTrack.id,
            trackKey: subKey,
            trackTitle: subTrack.title,
            audioURLString: subURL.absoluteString,
            existingSubtitleURLString: subURL.absoluteString,
            duration: nil,
            mode: .translateExistingSubtitle,
            sourceLanguage: .japanese,
            translateToChinese: true,
            asrEngine: .appleOffline,
            translationEngine: .cloudAI,
            status: .paused,
            pauseReason: .systemSuspended,
            progress: 0.5,
            errorMessage: nil,
            degradedCueCount: 0,
            hasIntermediateTranscript: false,
            createdAt: Date()
        )
        try JSONEncoder().encode([persistedJob]).write(to: queueURL, options: .atomic)
        try await storage.saveTranslationCheckpoint(
            AITranslationCheckpoint(
                completedCount: 1,
                totalCount: 2,
                translatedLines: [translatedLine0],
                degradedCount: 0,
                engine: .cloudAI,
                sourceLanguage: .japanese
            ),
            for: workID,
            trackKey: subKey
        )

        // Fresh store simulates cold relaunch: memory cache is empty, lazy hydration must resolve via audioTrack.
        let coldStore = AISubtitleStore(storage: storage, queueURL: queueURL, isAppBackgroundedProvider: { false })
        #expect(coldStore.matchingUnfinishedJob(localWorkID: workID, track: audioTrack)?.id == persistedJob.id)
        let hydrated = await coldStore.loadPreviewIfAvailable(localWorkID: workID, track: audioTrack)
        #expect(hydrated?.lines.count == 2)
        #expect(hydrated?.lines[0].translatedText == "你好")
        #expect(hydrated?.lines[1].translatedText == nil)
        #expect(hydrated?.kind == .progressiveTranslation(translatedCount: 1, totalCount: 2))

        // Enqueueing an audio transcription while paused subtitle translation exists replaces it mutually exclusively.
        coldStore.enqueue(
            items: [AISubtitleRequestItem(localWorkID: workID, workTitle: "冷启作品", track: audioTrack, existingSubtitleURL: subURL, mode: .transcribeAudio)],
            sourceLanguage: .japanese,
            translateToChinese: true,
            asrEngine: .cloudAI,
            translationEngine: .cloudAI
        )
        #expect(coldStore.jobs.count == 1)
        #expect(coldStore.jobs[0].mode == .transcribeAudio)
        coldStore.cancel(jobID: coldStore.jobs[0].id)
    }

    @Test func untranslatedLinesDeferMandarinTTSAndSourcePinningRespectsUser() async throws {
        let root = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "WSM29-Source-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return }
        defer { defaults.removePersistentDomain(forName: suite) }

        let audioURL = root.appendingPathComponent("04.mp3")
        let origVTT = root.appendingPathComponent("04.vtt")
        try FileManager.default.copyItem(at: TestFixtures.silenceMP3URL, to: audioURL)
        try "WEBVTT\n\n00:00.000 --> 00:05.000\n元のセリフ\n".write(to: origVTT, atomically: true, encoding: .utf8)

        let audioTrack = try Self.makeLocalTrack(title: "04.mp3", url: audioURL)
        let origSub = try Self.makeLocalTrack(title: "04.vtt", url: origVTT, type: "text")
        let workID = UUID()
        let storage = AISubtitleStorage(directory: root.appendingPathComponent("LocalWorks", isDirectory: true))
        let tts = RecordingTTSProvider()
        let player = Self.makePlayer(storage: storage, ttsProvider: tts, defaults: defaults)
        let work = Self.makeWork(id: workID, title: "原配作品")
        player.applyRestoredPlayback(
            context: (queue: [audioTrack], siblings: [audioTrack, origSub], index: 0),
            work: work,
            coverURL: nil,
            resumePosition: 0
        )
        await player.loadTask?.value
        player.player.replaceCurrentItem(with: nil)
        #expect(player.activeSubtitleSource == .original)

        let key = AISubtitleKey.trackKey(for: audioTrack)
        // Prefix transcription with bundled original must NOT yank user off .original, only expose .aiGenerated.
        let prefixSnap = AISubtitlePreviewSnapshot(
            jobID: UUID(),
            localWorkID: workID,
            trackKey: key,
            trackID: audioTrack.id,
            trackTitle: audioTrack.title,
            kind: .prefixTranscription,
            expectsChineseTranslation: true,
            lines: [SubtitleLine(start: 0, end: 5, text: "未翻訳の日本語")],
            generatedThrough: 28,
            completedUnits: 1,
            totalUnits: 5,
            sequence: 1
        )
        player.handleSubtitleEvent(.incremental(prefixSnap))
        #expect(player.activeSubtitleSource == .original)
        #expect(player.availableSubtitleSources == [.original, .aiGenerated])

        // Zero-translated intermediate transition must keep bundled .original active until batch 1 translates.
        let untranslatedTransition = AISubtitlePreviewSnapshot(
            jobID: UUID(),
            localWorkID: workID,
            trackKey: key,
            trackID: audioTrack.id,
            trackTitle: audioTrack.title,
            mediaURLString: audioURL.absoluteString,
            kind: .progressiveTranslation(translatedCount: 0, totalCount: 1),
            expectsChineseTranslation: true,
            lines: [SubtitleLine(start: 0, end: 5, text: "元のセリフ")],
            generatedThrough: 5,
            completedUnits: 0,
            totalUnits: 1,
            sequence: 2
        )
        player.handleSubtitleEvent(.incremental(untranslatedTransition))
        #expect(player.activeSubtitleSource == .original)

        // Manually switch to AI with untranslated line & narration enabled -> Mandarin TTS must NOT speak Japanese.
        player.selectSubtitleSource(.aiGenerated)
        player.simulatePlayback(position: 0.0, duration: 180, state: .playing)
        player.setNarrationEnabled(true)
        try await Task.sleep(for: .milliseconds(80))
        #expect(tts.requestedTexts.isEmpty)

        // Progressive translation auto-switches from .original unless user pinned .original.
        let trSnap = AISubtitlePreviewSnapshot(
            jobID: UUID(),
            localWorkID: workID,
            trackKey: key,
            trackID: audioTrack.id,
            trackTitle: audioTrack.title,
            mediaURLString: audioURL.absoluteString,
            kind: .progressiveTranslation(translatedCount: 1, totalCount: 1),
            expectsChineseTranslation: true,
            lines: [SubtitleLine(start: 0, end: 5, originalText: "元のセリフ", translatedText: "原台词中文")],
            generatedThrough: 5,
            completedUnits: 1,
            totalUnits: 1,
            sequence: 3
        )
        player.handleSubtitleEvent(.incremental(trSnap))
        try await waitUntil { tts.requestedTexts.contains("原台词中文") }
        #expect(player.activeSubtitleSource == .aiGenerated)

        // User pins .original -> subsequent incremental batch stays on .original.
        player.selectSubtitleSource(.original)
        let trSnap2 = AISubtitlePreviewSnapshot(
            jobID: trSnap.jobID,
            localWorkID: workID,
            trackKey: key,
            trackID: audioTrack.id,
            trackTitle: audioTrack.title,
            mediaURLString: audioURL.absoluteString,
            kind: .progressiveTranslation(translatedCount: 1, totalCount: 1),
            expectsChineseTranslation: true,
            lines: trSnap.lines,
            generatedThrough: 5,
            completedUnits: 1,
            totalUnits: 1,
            sequence: 4
        )
        player.handleSubtitleEvent(.incremental(trSnap2))
        #expect(player.activeSubtitleSource == .original)
        player.pauseCurrent()
    }
}

private actor SteppedMultimodalEngine: MultimodalSubtitleProviding {
    private(set) var stageHandler: (@MainActor @Sendable (String?) -> Void)?
    private let steps: [([SubtitleLine], TimeInterval)]
    private var stepWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var stepWaiterOrder: [UUID] = []
    private var stepPermits = 0
    private var finalizeWaiter: (id: UUID, continuation: CheckedContinuation<[SubtitleLine], Error>)?
    private var pendingFinalLines: [SubtitleLine]?

    init(steps: [([SubtitleLine], TimeInterval)]) {
        self.steps = steps
    }

    func releaseNext() {
        while !stepWaiterOrder.isEmpty {
            let id = stepWaiterOrder.removeFirst()
            if let waiter = stepWaiters.removeValue(forKey: id) {
                waiter.resume()
                return
            }
        }
        stepPermits += 1
    }

    func releaseFinalize(finalLines: [SubtitleLine]) {
        if let entry = finalizeWaiter {
            finalizeWaiter = nil
            entry.continuation.resume(returning: finalLines)
        } else {
            pendingFinalLines = finalLines
        }
    }

    private func cancelStepWaiter(_ id: UUID) {
        if let waiter = stepWaiters.removeValue(forKey: id) {
            stepWaiterOrder.removeAll { $0 == id }
            waiter.resume(throwing: CancellationError())
        }
    }

    private func cancelFinalizeWaiter(_ id: UUID) {
        if let entry = finalizeWaiter, entry.id == id {
            finalizeWaiter = nil
            entry.continuation.resume(throwing: CancellationError())
        }
    }

    private func waitStep() async throws {
        try Task.checkCancellation()
        if stepPermits > 0 {
            stepPermits -= 1
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                    return
                }
                stepWaiters[waiterID] = cont
                stepWaiterOrder.append(waiterID)
            }
        } onCancel: {
            Task { await self.cancelStepWaiter(waiterID) }
        }
    }

    private func waitFinalize() async throws -> [SubtitleLine] {
        try Task.checkCancellation()
        if let lines = pendingFinalLines {
            pendingFinalLines = nil
            return lines
        }
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[SubtitleLine], Error>) in
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                    return
                }
                finalizeWaiter = (waiterID, cont)
            }
        } onCancel: {
            Task { await self.cancelFinalizeWaiter(waiterID) }
        }
    }

    func generateSubtitles(
        audioURL _: URL,
        language _: AISubtitleLanguage,
        translateToChinese: Bool,
        options _: AIMultimodalSubtitleOptions,
        context _: AISubtitleWorkContext,
        checkpoint _: AISubtitleChunkCheckpoint?,
        skipNextChunk _: Bool,
        onStageDetail: @escaping @MainActor @Sendable (String?) -> Void,
        onCheckpoint: @escaping @Sendable (AISubtitleChunkCheckpoint) async throws -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> [SubtitleLine] {
        stageHandler = onStageDetail
        for (idx, step) in steps.enumerated() {
            try await waitStep()
            try Task.checkCancellation()
            let ckpt = AISubtitleChunkCheckpoint(
                completedChunkCount: idx + 1,
                totalChunkCount: steps.count,
                accumulatedLines: step.0,
                translateToChinese: translateToChinese,
                coveredUntil: step.1
            )
            try await onCheckpoint(ckpt)
            onProgress(Double(idx + 1) / Double(steps.count + 1))
        }
        return try await waitFinalize()
    }
}

private final class RecordingTTSProvider: TTSProviderSynthesizing, @unchecked Sendable {
    var requestedTexts: [String] = []

    func synthesize(_ request: TTSSynthesisRequest, to outputURL: URL) async throws {
        requestedTexts.append(request.text)
        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(contentsOf: TestFixtures.silenceMP3URL).write(to: outputURL, options: .atomic)
    }
}
