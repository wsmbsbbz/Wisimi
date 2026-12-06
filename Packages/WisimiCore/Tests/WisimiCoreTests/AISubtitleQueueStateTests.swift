import Foundation
import Testing
@testable import WisimiCore

@Suite("AISubtitleQueueState")
struct AISubtitleQueueStateTests {
    private func makeJob(
        id: UUID = UUID(),
        localWorkID: UUID = UUID(),
        status: AISubtitleJobStatus,
        pauseReason: AISubtitlePauseReason? = nil,
        asrEngine: AISubtitleASREngineKind = .appleOffline,
        hasIntermediate: Bool = false,
        progress: Double = 0,
        degradedCueCount: Int = 0
    ) -> AISubtitleJob {
        AISubtitleJob(
            id: id,
            localWorkID: localWorkID,
            workTitle: "Work",
            trackID: "t1",
            trackKey: "k1",
            trackTitle: "Track 1",
            audioURLString: "file:///tmp/1.mp3",
            existingSubtitleURLString: nil,
            duration: 120,
            mode: .transcribeAudio,
            sourceLanguage: .japanese,
            translateToChinese: true,
            asrEngine: asrEngine,
            multimodalOptions: .default,
            translationEngine: .openRouter,
            translationOptions: .default,
            status: status,
            pauseReason: pauseReason,
            progress: progress,
            errorMessage: nil,
            degradedCueCount: degradedCueCount,
            hasIntermediateTranscript: hasIntermediate,
            createdAt: Date()
        )
    }

    @Test
    func summaryAndReducerLifecycle() {
        let workA = UUID()
        let workB = UUID()
        let activeID = UUID()
        let suspendedID = UUID()
        let failedID = UUID()

        var jobs = [
            makeJob(id: activeID, localWorkID: workA, status: .transcribing, progress: 0.4, degradedCueCount: 2),
            makeJob(id: suspendedID, localWorkID: workA, status: .paused, pauseReason: .systemSuspended, progress: 0.2),
            makeJob(id: failedID, localWorkID: workB, status: .failed, hasIntermediate: true, progress: 0.1),
            makeJob(localWorkID: workB, status: .completed, progress: 1.0, degradedCueCount: 1)
        ]

        let summary = AISubtitleSummary(jobs: jobs)
        #expect(summary.totalCount == 4)
        #expect(summary.activeCount == 1)
        #expect(summary.pausedCount == 1)
        #expect(summary.systemSuspendedCount == 1)
        #expect(summary.failedCount == 1)
        #expect(summary.completedCount == 1)
        #expect(summary.degradedCueCount == 3)
        #expect(summary.hasVisibleActivity)

        let stoppedActive = AISubtitleQueueReducer.pauseMatching(
            in: &jobs,
            activeJobID: activeID,
            reason: .systemSuspended,
            clearStageDetail: true
        ) { $0.localWorkID == workA }
        #expect(stoppedActive)
        #expect(jobs[0].status == .paused)
        #expect(jobs[0].pauseReason == .systemSuspended)

        let resumedSuspended = AISubtitleQueueReducer.resumeSystemSuspended(in: &jobs)
        #expect(resumedSuspended == 2)
        #expect(jobs[0].status == .queued)
        #expect(jobs[1].status == .queued)

        let retried = AISubtitleQueueReducer.retryFailed(in: &jobs, localWorkID: workB)
        #expect(retried)
        #expect(jobs[2].status == .queued)
        #expect(jobs[2].progress == 0.5)

        // Verify pauseJob, resumeJob, and resumeAll transitions
        jobs[0].status = .preparing
        #expect(AISubtitleQueueReducer.pauseJob(id: activeID, in: &jobs))
        #expect(jobs[0].status == .paused)
        #expect(jobs[0].pauseReason == .userInitiated)
        #expect(!AISubtitleQueueReducer.pauseJob(id: activeID, in: &jobs))

        #expect(AISubtitleQueueReducer.resumeJob(id: activeID, in: &jobs))
        #expect(jobs[0].status == .queued)
        #expect(jobs[0].pauseReason == nil)

        jobs[0].status = .paused
        jobs[1].status = .paused
        #expect(AISubtitleQueueReducer.resumeAll(in: &jobs, localWorkID: workA))
        #expect(jobs[0].status == .queued)
        #expect(jobs[1].status == .queued)

        let restored = AISubtitleQueueReducer.prepareRestoredQueue([
            makeJob(status: .translating, progress: 0.8),
            makeJob(status: .completed, progress: 1.0)
        ])
        #expect(restored.count == 1)
        #expect(restored[0].status == .paused)
        #expect(restored[0].pauseReason == .systemSuspended)
    }
}
