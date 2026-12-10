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
        degradedCueCount: Int = 0,
        errorMessage: String? = nil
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
            errorMessage: errorMessage,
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
        #expect(summary.bannerState?.tone == .active)
        #expect(summary.bannerState?.primaryAction == .pauseAll)
        #expect(summary.bannerState?.actionButtonTitle == "暂停")
        #expect(summary.bannerState?.actionButtonSymbol == "pause")
        #expect(summary.shouldShowWorkDetailBanner(visibleTrackIDs: [jobs[0].trackID]))

        let singleRunning = AISubtitleSummary(jobs: [
            makeJob(id: activeID, localWorkID: workA, status: .transcribing, progress: 0.4)
        ])
        #expect(!singleRunning.shouldShowWorkDetailBanner(visibleTrackIDs: [jobs[0].trackID]))
        #expect(singleRunning.shouldShowWorkDetailBanner(visibleTrackIDs: ["other-track"]))

        let failedOnly = AISubtitleSummary(jobs: [
            makeJob(id: failedID, localWorkID: workB, status: .failed, errorMessage: "额度不足")
        ])
        #expect(failedOnly.bannerState?.tone == .failed)
        #expect(failedOnly.bannerState?.primaryAction == .retryFailed)
        #expect(failedOnly.bannerState?.headline == "生成失败 · 额度不足")
        #expect(failedOnly.shouldShowWorkDetailBanner(visibleTrackIDs: []))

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

    @Test
    func randomizedReducerSequenceMaintainsStateInvariants() {
        let allStatuses: [AISubtitleJobStatus] = [
            .queued, .preparing, .transcribing, .translating, .paused, .completed, .failed
        ]
        var prng = DeterministicPRNG(seed: 0xA15B_717E_0001)

        for _ in 0..<25 {
            let workIDs = [UUID(), UUID(), UUID()]
            var jobs: [AISubtitleJob] = (0..<prng.nextInt(in: 3...10)).map { idx in
                let status = allStatuses[prng.nextInt(in: 0...(allStatuses.count - 1))]
                let reason: AISubtitlePauseReason? = status == .paused
                    ? (prng.nextBool() ? .systemSuspended : .userInitiated)
                    : nil
                var job = makeJob(
                    localWorkID: workIDs[prng.nextInt(in: 0...(workIDs.count - 1))],
                    status: status,
                    pauseReason: reason,
                    asrEngine: prng.nextBool() ? .appleOffline : .openRouter,
                    hasIntermediate: prng.nextBool(),
                    progress: prng.nextDouble(in: 0...1),
                    degradedCueCount: prng.nextInt(in: 0...4)
                )
                job.stageDetail = prng.nextBool() ? "stage-\(idx)" : nil
                return job
            }

            for _ in 0..<30 {
                let targetIndex = prng.nextInt(in: 0...(jobs.count - 1))
                let targetID = jobs[targetIndex].id
                let workID = workIDs[prng.nextInt(in: 0...(workIDs.count - 1))]
                let before = jobs

                switch prng.nextInt(in: 0...6) {
                case 0:
                    let reason: AISubtitlePauseReason = prng.nextBool() ? .userInitiated : .systemSuspended
                    let changed = AISubtitleQueueReducer.pauseJob(id: targetID, in: &jobs, reason: reason)
                    #expect(changed == before[targetIndex].status.isActive)
                    if changed {
                        #expect(jobs[targetIndex].status == .paused)
                        #expect(jobs[targetIndex].pauseReason == reason)
                    }
                case 1:
                    let clearStage = prng.nextBool()
                    let activeJobID = prng.nextBool() ? targetID : nil
                    let stoppedActive = AISubtitleQueueReducer.pauseMatching(
                        in: &jobs,
                        activeJobID: activeJobID,
                        reason: .systemSuspended,
                        clearStageDetail: clearStage
                    ) { $0.localWorkID == workID }
                    let expectedActive = before.contains {
                        $0.id == activeJobID && $0.localWorkID == workID && $0.status.isActive
                    }
                    #expect(stoppedActive == expectedActive)
                    for idx in jobs.indices where before[idx].localWorkID == workID && before[idx].status.isActive {
                        #expect(jobs[idx].status == .paused)
                        #expect(jobs[idx].pauseReason == .systemSuspended)
                        if clearStage {
                            #expect(jobs[idx].stageDetail == nil)
                        }
                    }
                case 2:
                    let changed = AISubtitleQueueReducer.resumeJob(id: targetID, in: &jobs)
                    let wasResumable = before[targetIndex].status == .paused || before[targetIndex].status == .failed
                    #expect(changed == wasResumable)
                    if changed {
                        #expect(jobs[targetIndex].status == .queued)
                        #expect(jobs[targetIndex].pauseReason == nil)
                        #expect(jobs[targetIndex].errorMessage == nil)
                    }
                case 3:
                    let count = AISubtitleQueueReducer.resumeSystemSuspended(in: &jobs)
                    let expectedCount = before.filter { $0.status == .paused && $0.pauseReason == .systemSuspended }.count
                    #expect(count == expectedCount)
                    #expect(!jobs.contains { $0.status == .paused && $0.pauseReason == .systemSuspended })
                case 4:
                    let changed = AISubtitleQueueReducer.resumeAll(in: &jobs, localWorkID: workID)
                    let expectedAny = before.contains {
                        $0.localWorkID == workID && ($0.status == .paused || $0.status == .failed)
                    }
                    #expect(changed == expectedAny)
                    for idx in jobs.indices
                        where before[idx].localWorkID == workID
                        && (before[idx].status == .paused || before[idx].status == .failed) {
                        #expect(jobs[idx].status == .queued)
                        #expect(jobs[idx].pauseReason == nil)
                    }
                case 5:
                    let changed = AISubtitleQueueReducer.retryFailed(in: &jobs, localWorkID: workID)
                    let expectedAny = before.contains { $0.localWorkID == workID && $0.status == .failed }
                    #expect(changed == expectedAny)
                    for idx in jobs.indices where before[idx].localWorkID == workID && before[idx].status == .failed {
                        #expect(jobs[idx].status == .queued)
                        if before[idx].asrEngine != .openRouter {
                            #expect(jobs[idx].progress == (before[idx].hasIntermediateTranscript ? 0.5 : 0))
                        }
                    }
                default:
                    let restored = AISubtitleQueueReducer.prepareRestoredQueue(jobs)
                    #expect(restored.allSatisfy { ($0.status == .queued || !$0.status.isActive) && $0.status != .completed })
                    for item in restored where item.status == .paused && before.first(where: { $0.id == item.id })?.status.isActive == true {
                        #expect(item.stageDetail == nil)
                    }
                }

                let summary = AISubtitleSummary(jobs: jobs)
                #expect(summary.totalCount == jobs.count)
                #expect(
                    summary.activeCount + summary.queuedCount + summary.pausedCount + summary.completedCount + summary.failedCount
                        == summary.totalCount
                )
                #expect(summary.systemSuspendedCount <= summary.pausedCount)
                #expect(summary.hasVisibleActivity == (summary.activeCount + summary.pausedCount + summary.failedCount > 0))
            }
        }
    }

    @Test
    func failureClassifierAndSystemSuspensionPreserveCheckpointProgress() {
        #expect(AISubtitleFailureClassifier.isTransientTransportError(urlErrorCodeRaw: NSURLErrorNetworkConnectionLost, posixErrorCodeRaw: nil))
        #expect(AISubtitleFailureClassifier.isTransientTransportError(urlErrorCodeRaw: nil, posixErrorCodeRaw: ECONNRESET))
        #expect(AISubtitleFailureClassifier.isTransientTransportError(urlErrorCodeRaw: nil, posixErrorCodeRaw: ECONNABORTED))
        #expect(!AISubtitleFailureClassifier.isTransientTransportError(urlErrorCodeRaw: NSURLErrorBadURL, posixErrorCodeRaw: EINVAL))

        #expect(AISubtitleFailureClassifier.classify(
            isCancellation: true,
            isTransientNetworkError: false,
            isTerminalBusinessError: false,
            isAppBackgrounded: false,
            userFacingMessage: "err"
        ) == .suspendForSystem)
        #expect(AISubtitleFailureClassifier.classify(
            isCancellation: false,
            isTransientNetworkError: true,
            isTerminalBusinessError: false,
            isAppBackgrounded: true,
            userFacingMessage: "net"
        ) == .suspendForSystem)
        #expect(AISubtitleFailureClassifier.classify(
            isCancellation: false,
            isTransientNetworkError: true,
            isTerminalBusinessError: true,
            isAppBackgrounded: true,
            userFacingMessage: "401"
        ) == .fail(message: "401"))
        #expect(AISubtitleFailureClassifier.classify(
            isCancellation: false,
            isTransientNetworkError: true,
            isTerminalBusinessError: false,
            isAppBackgrounded: false,
            userFacingMessage: "net"
        ) == .fail(message: "net"))

        let workID = UUID()
        var jobs = [
            AISubtitleJob(
                id: UUID(),
                localWorkID: workID,
                workTitle: "Work",
                trackID: "t1",
                trackKey: "k1",
                trackTitle: "01.mp3",
                audioURLString: "file:///01.mp3",
                existingSubtitleURLString: nil,
                duration: 60,
                mode: .transcribeAudio,
                sourceLanguage: .japanese,
                translateToChinese: true,
                asrEngine: .openRouter,
                translationEngine: .openRouter,
                status: .transcribing,
                progress: 0.45,
                stageDetail: "chunk",
                errorMessage: nil,
                degradedCueCount: 0,
                hasIntermediateTranscript: true,
                createdAt: Date()
            )
        ]
        #expect(AISubtitleQueueReducer.suspendJobForSystem(id: jobs[0].id, in: &jobs))
        #expect(jobs[0].status == .paused)
        #expect(jobs[0].pauseReason == .systemSuspended)
        #expect(jobs[0].errorMessage == nil)
        #expect(jobs[0].stageDetail == nil)
        #expect(jobs[0].progress == 0.45)
        #expect(jobs[0].hasIntermediateTranscript)
        #expect(!AISubtitleQueueReducer.suspendJobForSystem(id: jobs[0].id, in: &jobs))
    }
}
