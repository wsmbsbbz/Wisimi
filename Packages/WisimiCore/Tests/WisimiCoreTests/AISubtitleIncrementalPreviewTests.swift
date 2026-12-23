import Foundation
import Testing
@testable import WisimiCore

@Suite("AISubtitleIncrementalPreview")
struct AISubtitleIncrementalPreviewTests {
    private func makeJob(
        mode: AISubtitleTaskMode = .transcribeAudio,
        asrEngine: AISubtitleASREngineKind = .cloudAI,
        sourceLanguage: AISubtitleLanguage = .japanese,
        translateToChinese: Bool = true
    ) -> AISubtitleJob {
        AISubtitleJob(
            id: UUID(),
            localWorkID: UUID(),
            workTitle: "Test Work",
            trackID: "track-1",
            trackKey: "key-1",
            trackTitle: "01.mp3",
            audioURLString: "file:///tmp/01.mp3",
            existingSubtitleURLString: nil,
            duration: 300,
            mode: mode,
            sourceLanguage: sourceLanguage,
            translateToChinese: translateToChinese,
            asrEngine: asrEngine,
            translationEngine: .cloudAI,
            status: .transcribing,
            progress: 0.2,
            errorMessage: nil,
            degradedCueCount: 0,
            hasIntermediateTranscript: false,
            createdAt: Date()
        )
    }

    @Test func derivedIDAndSplitLongCuesAreDeterministic() {
        let parentID = UUID()
        let firstA = SubtitleLine.derivedID(from: parentID, partIndex: 0)
        let firstB = SubtitleLine.derivedID(from: parentID, partIndex: 0)
        let second = SubtitleLine.derivedID(from: parentID, partIndex: 1)
        let otherParent = SubtitleLine.derivedID(from: UUID(), partIndex: 0)

        #expect(firstA == firstB)
        #expect(firstA != second)
        #expect(firstA != otherParent)
        #expect(firstA != parentID)

        let longCue = SubtitleLine(
            id: parentID,
            start: 0,
            end: 10,
            originalText: "今夜は静かな雨音が森を包んでいます、ゆっくり肩の力を抜いて、深く息を吸ってくださいね。",
            translatedText: "今晚安静的雨声包裹着森林，慢慢放松肩膀的力气，深呼吸一下吧。"
        )
        let split1 = SubtitleCueSegmenter.splitLongCues([longCue])
        let split2 = SubtitleCueSegmenter.splitLongCues([longCue])
        #expect(split1.count > 1)
        #expect(split1.map(\.id) == split2.map(\.id))
    }

    @Test func mergeShortFragmentsPreservesFirstLineID() {
        let firstID = UUID()
        let lines = [
            SubtitleLine(id: firstID, start: 0.0, end: 1.0, text: "今夜は"),
            SubtitleLine(start: 1.1, end: 2.2, text: "静かだね")
        ]
        let merged = SubtitlePostProcessor.mergeShortFragments(lines)
        #expect(merged.count == 1)
        #expect(merged[0].id == firstID)
        #expect(merged[0].originalText == "今夜は静かだね")
    }

    @Test func splitCacheProjectsIncrementallyAndPrunesRemovedIDs() {
        let cue1 = SubtitleLine(start: 0, end: 3, originalText: "おはよう", translatedText: "早安")
        let cue2 = SubtitleLine(start: 3.5, end: 6.5, originalText: "元気？", translatedText: "精神吗？")
        let noise = SubtitleLine(start: 6.5, end: 7.0, originalText: "…", translatedText: nil)

        var cache = AISubtitleSplitCache()
        let firstOut = cache.project([cue1, cue2, noise])
        #expect(firstOut.map(\.id) == [cue1.id, cue2.id])
        #expect(cache.entriesByID.count == 3)

        // Simulate overlap replacement of cue2 with a cleaner cue2b and appending cue3.
        let cue2b = SubtitleLine(start: 3.5, end: 7.0, originalText: "元気ですか？", translatedText: "你还好吗？")
        let cue3 = SubtitleLine(start: 8.0, end: 11.0, originalText: "おやすみ", translatedText: "晚安")
        let secondOut = cache.project([cue1, cue2b, cue3])
        #expect(secondOut.map(\.id) == [cue1.id, cue2b.id, cue3.id])
        #expect(cache.entriesByID[cue2.id] == nil)
        #expect(cache.entriesByID[noise.id] == nil)
    }

    @Test func cloudPreviewBuilderAdvancesFrontierEvenOnSilentChunks() {
        let job = makeJob(mode: .transcribeAudio, asrEngine: .cloudAI, translateToChinese: true)
        let cue1 = SubtitleLine(start: 2, end: 5, originalText: "おはよう", translatedText: "早安")
        let ckpt1 = AISubtitleChunkCheckpoint(
            completedChunkCount: 1,
            totalChunkCount: 10,
            accumulatedLines: [cue1],
            translateToChinese: true,
            coveredUntil: 28.0
        )

        let (snap1, cache1) = AISubtitlePreviewBuilder.fromCloudChunkCheckpoint(ckpt1, job: job, sequence: 1)
        #expect(snap1.generatedThrough == 28.0)
        #expect(snap1.completedUnits == 1)
        #expect(snap1.totalUnits == 10)
        #expect(snap1.isPositionBeyondFrontier(25.0) == false)
        #expect(snap1.isPositionBeyondFrontier(35.0) == true)
        #expect(snap1.isLineAwaitingTranslation(cue1) == false)

        // Chunk 2 is pure silence: no new cues, but coveredUntil advances to 56s.
        let ckpt2 = AISubtitleChunkCheckpoint(
            completedChunkCount: 2,
            totalChunkCount: 10,
            accumulatedLines: [cue1],
            translateToChinese: true,
            coveredUntil: 56.0
        )
        let (snap2, _) = AISubtitlePreviewBuilder.fromCloudChunkCheckpoint(
            ckpt2,
            job: job,
            sequence: 2,
            splitCache: cache1
        )
        #expect(snap2.lines.map(\.id) == [cue1.id])
        #expect(snap2.generatedThrough == 56.0)
        #expect(snap2.isPositionBeyondFrontier(45.0) == false)
    }

    @Test func offlineASRAndIntermediateAndTranslationPreviewContinuity() {
        let job = makeJob(mode: .transcribeAudio, asrEngine: .appleOffline, translateToChinese: true)
        let raw1 = SubtitleLine(start: 1.0, end: 4.0, text: "こんばんは。")
        let raw2 = SubtitleLine(start: 5.0, end: 8.0, text: "ゆっくり休んでね。")

        let asrCkpt = AISubtitleChunkCheckpoint(
            completedChunkCount: 1,
            totalChunkCount: 4,
            accumulatedLines: [raw1],
            translateToChinese: false,
            coveredUntil: 28.0
        )
        let asrSnap1 = AISubtitlePreviewBuilder.fromOfflineASRCheckpoint(asrCkpt, job: job, sequence: 1)
        #expect(asrSnap1.lines.count == 1)
        #expect(asrSnap1.expectsChineseTranslation == true)
        #expect(asrSnap1.isLineAwaitingTranslation(asrSnap1.lines[0]) == true)

        let asrCkpt2 = AISubtitleChunkCheckpoint(
            completedChunkCount: 2,
            totalChunkCount: 4,
            accumulatedLines: [raw1, raw2],
            translateToChinese: false,
            coveredUntil: 56.0
        )
        let asrSnap2 = AISubtitlePreviewBuilder.fromOfflineASRCheckpoint(
            asrCkpt2,
            job: job,
            sequence: 2,
            previousLines: asrSnap1.lines
        )
        #expect(asrSnap2.lines.count == 2)
        #expect(asrSnap2.lines[0].id == asrSnap1.lines[0].id)

        let intermediateSnap = AISubtitlePreviewBuilder.fromIntermediateTranscript(
            asrSnap2.lines,
            job: job,
            sequence: 3,
            previousLines: asrSnap2.lines
        )
        #expect(intermediateSnap.kind == .progressiveTranslation(translatedCount: 0, totalCount: 2))
        #expect(intermediateSnap.lines.map(\.id) == asrSnap2.lines.map(\.id))

        let translated0 = SubtitleLine(
            id: intermediateSnap.lines[0].id,
            start: intermediateSnap.lines[0].start,
            end: intermediateSnap.lines[0].end,
            originalText: intermediateSnap.lines[0].originalText,
            translatedText: "晚上好。"
        )
        let trCkpt = AITranslationCheckpoint(
            completedCount: 1,
            totalCount: 2,
            translatedLines: [translated0],
            degradedCount: 0,
            engine: .cloudAI,
            sourceLanguage: .japanese
        )
        let trSnap = AISubtitlePreviewBuilder.fromTranslationCheckpoint(
            trCkpt,
            sourceLines: intermediateSnap.lines,
            job: job,
            sequence: 4
        )
        #expect(trSnap.kind == .progressiveTranslation(translatedCount: 1, totalCount: 2))
        #expect(trSnap.lines.count == 2)
        #expect(trSnap.lines[0].id == intermediateSnap.lines[0].id)
        #expect(trSnap.lines[1].id == intermediateSnap.lines[1].id)
        #expect(trSnap.isLineAwaitingTranslation(trSnap.lines[0]) == false)
        #expect(trSnap.isLineAwaitingTranslation(trSnap.lines[1]) == true)
        #expect(trSnap.isPositionBeyondFrontier(999) == false)
    }

    @Test func reconcilerTransfersIDsAcrossAlignmentShiftAndMillisecondRounding() {
        let id1 = UUID()
        let id2 = UUID()
        let previous = [
            SubtitleLine(id: id1, start: 1.23456, end: 4.5, originalText: "おはよう", translatedText: "早安"),
            SubtitleLine(id: id2, start: 6.0, end: 9.0, originalText: "ありがとう", translatedText: "谢谢")
        ]
        // Simulate VTT ms rounding + 0.25s word-token alignment shift + brand new UUIDs + extra line.
        let incoming = [
            SubtitleLine(start: 1.48, end: 4.6, originalText: "おはよう", translatedText: "早安"),
            SubtitleLine(start: 6.001, end: 9.0, originalText: "ありがとう", translatedText: "谢谢"),
            SubtitleLine(start: 12.0, end: 15.0, originalText: "またね", translatedText: "回头见")
        ]

        let reconciled = SubtitleLineReconciler.reconcileIDs(previous: previous, incoming: incoming)
        #expect(reconciled.count == 3)
        #expect(reconciled[0].id == id1)
        #expect(reconciled[1].id == id2)
        #expect(reconciled[2].id == incoming[2].id)
        #expect(reconciled[0].start == 1.48)
    }

    @Test func narrationContinuityPolicyCoversPreserveGapDeferAndResync() {
        // Untranslated line defers Mandarin TTS.
        let deferred = NarrationContinuityPolicy.evaluate(
            previousNarrationID: nil,
            previousWindow: nil,
            position: 2.0,
            newNarrationID: nil,
            newCutoff: 5.0,
            isAwaitingTranslation: true
        )
        #expect(deferred == .deferUntranslated)

        // Same narrationID preserves playback with tightened cutoff.
        let preserved = NarrationContinuityPolicy.evaluate(
            previousNarrationID: "t1|id1|fp1",
            previousWindow: 0 ..< 1800,
            position: 2.5,
            newNarrationID: "t1|id1|fp1",
            newCutoff: 6.2,
            isAwaitingTranslation: false
        )
        #expect(preserved == .preserve(updatedCutoff: 6.2))

        // Momentary micro-gap after alignment shift keeps playing within previousWindow.
        let preservedGap = NarrationContinuityPolicy.evaluate(
            previousNarrationID: "t1|id1|fp1",
            previousWindow: 1.0 ..< 5.0,
            position: 3.0,
            newNarrationID: nil,
            newCutoff: nil,
            isAwaitingTranslation: false
        )
        #expect(preservedGap == .preserve(updatedCutoff: 5.0))

        // Changed line triggers resync.
        let resync = NarrationContinuityPolicy.evaluate(
            previousNarrationID: "t1|id1|fp1",
            previousWindow: 1.0 ..< 5.0,
            position: 6.0,
            newNarrationID: "t1|id2|fp2",
            newCutoff: 10.0,
            isAwaitingTranslation: false
        )
        #expect(resync == .resync)
    }

    @Test func scrollReturnIDAndFrontierFormatting() {
        let lines = [
            SubtitleLine(start: 2.0, end: 5.0, text: "A"),
            SubtitleLine(start: 10.0, end: 14.0, text: "B")
        ]
        #expect(SubtitleScrollPolicy.returnID(at: 0.5, in: lines) == lines[0].id)
        #expect(SubtitleScrollPolicy.returnID(at: 7.0, in: lines) == lines[0].id)
        #expect(SubtitleScrollPolicy.returnID(at: 12.0, in: lines) == lines[1].id)
        #expect(SubtitleScrollPolicy.returnID(at: 1.0, in: []) == nil)

        #expect(SubtitleFrontierFormatter.formatTimestamp(0) == "00:00")
        #expect(SubtitleFrontierFormatter.formatTimestamp(84.8) == "01:24")
        #expect(SubtitleFrontierFormatter.formatTimestamp(3665) == "1:01:05")
    }

    @Test func reconcilerNeverProducesDuplicateIDsOnRepeatedASMRText() {
        let idA = UUID()
        let idB = UUID()
        let previous = [
            SubtitleLine(id: idA, start: 10.0, end: 11.0, text: "うん")
        ]
        // Repeated identical text where incoming already contains idA at a later timestamp.
        let incoming = [
            SubtitleLine(id: idB, start: 9.8, end: 10.3, text: "うん"),
            SubtitleLine(id: idA, start: 10.5, end: 11.2, text: "うん")
        ]
        let reconciled = SubtitleLineReconciler.reconcileIDs(previous: previous, incoming: incoming)
        #expect(reconciled.count == 2)
        #expect(Set(reconciled.map(\.id)).count == 2)
        #expect(reconciled[0].id == idB)
        #expect(reconciled[1].id == idA)
    }

    @Test func trackMatcherEnforcesDirectoryAndNumericPrefixBoundaries() {
        let dirA = URL(fileURLWithPath: "/tmp/work/SEあり")
        let dirB = URL(fileURLWithPath: "/tmp/work/SEなし")

        // Same directory exact match passes; cross-directory match rejected.
        #expect(AISubtitleTrackMatcher.matches(
            subtitleTitle: "01.lrc",
            subtitleURL: dirA.appendingPathComponent("01.lrc"),
            audioTitle: "01.mp3",
            audioURL: dirA.appendingPathComponent("01.mp3")
        ))
        #expect(!AISubtitleTrackMatcher.matches(
            subtitleTitle: "01.lrc",
            subtitleURL: dirA.appendingPathComponent("01.lrc"),
            audioTitle: "01.mp3",
            audioURL: dirB.appendingPathComponent("01.mp3")
        ))

        // Numeric prefix must NOT bleed in either direction ("1.lrc" vs "10.mp3" OR "10.lrc" vs "1.mp3"),
        // while suffix variants in both directions ("1_se.mp3", "01. 導入_jp.lrc") still match.
        #expect(!AISubtitleTrackMatcher.matches(
            subtitleTitle: "1.lrc",
            subtitleURL: dirA.appendingPathComponent("1.lrc"),
            audioTitle: "10.mp3",
            audioURL: dirA.appendingPathComponent("10.mp3")
        ))
        #expect(!AISubtitleTrackMatcher.matches(
            subtitleTitle: "10.lrc",
            subtitleURL: dirA.appendingPathComponent("10.lrc"),
            audioTitle: "1.mp3",
            audioURL: dirA.appendingPathComponent("1.mp3")
        ))
        #expect(AISubtitleTrackMatcher.matches(
            subtitleTitle: "1.lrc",
            subtitleURL: dirA.appendingPathComponent("1.lrc"),
            audioTitle: "1_se.mp3",
            audioURL: dirA.appendingPathComponent("1_se.mp3")
        ))
        #expect(AISubtitleTrackMatcher.matches(
            subtitleTitle: "01. 導入_jp.lrc",
            subtitleURL: dirA.appendingPathComponent("01. 導入_jp.lrc"),
            audioTitle: "01. 導入.mp3",
            audioURL: dirA.appendingPathComponent("01. 導入.mp3")
        ))
    }
}
