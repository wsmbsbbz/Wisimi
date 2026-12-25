import Foundation
import Testing
@testable import WisimiCore

@Suite("AISubtitleQueueState")
struct AISubtitleQueueStateTests {
    @Test func automaticResumeBudgetSurvivesRelaunch() throws {
        var jobs = [makeJob(status: .transcribing)]
        let id = jobs[0].id
        for count in 1...2 {
            AISubtitleQueueReducer.suspendJobForSystem(id: id, in: &jobs)
            #expect(AISubtitleQueueReducer.resumeSystemSuspended(in: &jobs) == 1)
            #expect(jobs[0].automaticResumeCount == count)
            jobs[0].status = .transcribing
            jobs = try JSONDecoder().decode([AISubtitleJob].self, from: JSONEncoder().encode(jobs))
        }
        jobs = AISubtitleQueueReducer.prepareRestoredQueue(jobs)
        #expect(jobs[0].status == .failed)
        #expect(AISubtitleQueueReducer.resumeSystemSuspended(in: &jobs) == 0)
        #expect(AISubtitleQueueReducer.resumeJob(id: id, in: &jobs))
        #expect(jobs[0].automaticResumeCount == 0)
    }

    @Test func waitingSiblingsKeepTheirResumeBudget() {
        var jobs = [makeJob(status: .queued)]
        for _ in 1...4 {
            _ = AISubtitleQueueReducer.pauseMatching(in: &jobs, activeJobID: nil, reason: .systemSuspended, clearStageDetail: true) { _ in true }
            #expect(AISubtitleQueueReducer.resumeSystemSuspended(in: &jobs) == 1)
        }
        #expect(jobs[0].automaticResumeCount == 0)
    }

    @Test func interruptedMediaIsResumableOnlyInBackground() {
        for error in [AISubtitleError.audioExtractionFailed, .transcriptionFailed("interrupted"), .missingAudioFile] {
            for background in [true, false] {
                let result = AISubtitleFailureClassifier.classify(
                    isCancellation: false, isTransientNetworkError: false, isMediaInterruption: error.isMediaInterruption,
                    isTerminalBusinessError: true, isAppBackgrounded: background, userFacingMessage: "error"
                )
                if background, error != .missingAudioFile {
                    #expect(result == .suspendForSystem)
                } else {
                    #expect(result == .fail(message: "error"))
                }
            }
        }
    }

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
            translationEngine: .cloudAI,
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
                    asrEngine: prng.nextBool() ? .appleOffline : .cloudAI,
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
                        let exhausted = before[idx].status != .queued && before[idx].automaticResumeCount >= 2
                        #expect(jobs[idx].status == (exhausted ? .failed : .paused))
                        #expect(jobs[idx].pauseReason == (exhausted ? nil : .systemSuspended))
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
                        if before[idx].asrEngine != .cloudAI {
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
                asrEngine: .cloudAI,
                translationEngine: .cloudAI,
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

    @Test
    func refreshOptionsUpdatesMultimodalTranslationAndQueuedSiblings() {
        let workA = UUID()
        let workB = UUID()
        let oldMM = AIMultimodalSubtitleOptions(modelID: "google/gemini-3.8-flash", style: .gentleASMR, temperature: 0.2)
        let newMM = AIMultimodalSubtitleOptions(modelID: "google/gemini-4-hydrogen", style: .naturalSpoken, temperature: 0.4, providerSort: .throughput)
        let oldTR = AITranslationOptions(modelID: "deepseek/deepseek-chat", style: .naturalSpoken, temperature: 0.2)
        let newTR = AITranslationOptions(modelID: "qwen/qwen-plus", style: .gentleASMR, temperature: 0.5, providerSort: .price)

        func buildJob(
            workID: UUID,
            trackID: String,
            mode: AISubtitleTaskMode = .transcribeAudio,
            asr: AISubtitleASREngineKind = .cloudAI,
            translationEngine: AISubtitleTranslationEngineKind = .cloudAI,
            status: AISubtitleJobStatus,
            pauseReason: AISubtitlePauseReason? = nil,
            progress: Double = 0.74
        ) -> AISubtitleJob {
            AISubtitleJob(
                id: UUID(),
                localWorkID: workID,
                workTitle: "Work",
                trackID: trackID,
                trackKey: "k-\(trackID)",
                trackTitle: "Track \(trackID)",
                audioURLString: "file:///tmp/\(trackID).mp3",
                existingSubtitleURLString: mode == .translateExistingSubtitle ? "file:///tmp/\(trackID).srt" : nil,
                duration: 180,
                mode: mode,
                sourceLanguage: .japanese,
                translateToChinese: true,
                asrEngine: asr,
                multimodalOptions: oldMM,
                translationEngine: translationEngine,
                translationOptions: oldTR,
                status: status,
                pauseReason: pauseReason,
                progress: progress,
                errorMessage: status == .failed ? "refusal" : nil,
                degradedCueCount: 0,
                hasIntermediateTranscript: false,
                createdAt: Date()
            )
        }

        // retryFailed refreshes failed job + .queued sibling in same work, preserves progress on cloudAI, keeps other work untouched
        var retryJobs = [
            buildJob(workID: workA, trackID: "1", status: .failed, progress: 0.74),
            buildJob(workID: workA, trackID: "2", mode: .translateExistingSubtitle, asr: .appleOffline, translationEngine: .cloudAI, status: .queued, progress: 0),
            buildJob(workID: workB, trackID: "3", status: .queued, progress: 0)
        ]
        let retried = AISubtitleQueueReducer.retryFailed(
            in: &retryJobs,
            localWorkID: workA,
            defaultCloudMultimodalOptions: newMM,
            defaultCloudTranslationOptions: newTR
        )
        #expect(retried)
        #expect(retryJobs[0].status == .queued)
        #expect(retryJobs[0].progress == 0.74)
        #expect(retryJobs[0].multimodalOptions == newMM)
        #expect(retryJobs[0].translationOptions == newTR)
        #expect(retryJobs[1].translationOptions == newTR)
        #expect(retryJobs[2].multimodalOptions == oldMM)
        #expect(retryJobs[2].translationOptions == oldTR)

        // When no failed jobs exist in workB, retryFailed returns false
        #expect(!AISubtitleQueueReducer.retryFailed(in: &retryJobs, localWorkID: workB, defaultCloudMultimodalOptions: newMM, defaultCloudTranslationOptions: newTR))

        // retryFailed preserves progress on translateExistingSubtitle and clears stale skipIndex
        var translateJob = buildJob(
            workID: workA,
            trackID: "tr-1",
            mode: .translateExistingSubtitle,
            asr: .appleOffline,
            translationEngine: .cloudAI,
            status: .failed,
            progress: 0.45
        )
        translateJob.skipIndex = 3
        var translateQueue = [translateJob]
        #expect(AISubtitleQueueReducer.retryFailed(in: &translateQueue, localWorkID: workA))
        #expect(translateQueue[0].progress == 0.45)
        #expect(translateQueue[0].skipIndex == nil)

        // resumeJob refreshes both multimodal & translation options and refreshes same-work queued siblings
        var singleResumeJobs = [
            buildJob(workID: workA, trackID: "1", status: .paused, pauseReason: .userInitiated, progress: 0.74),
            buildJob(workID: workA, trackID: "2", status: .queued, progress: 0)
        ]
        #expect(AISubtitleQueueReducer.resumeJob(
            id: singleResumeJobs[0].id,
            in: &singleResumeJobs,
            defaultCloudMultimodalOptions: newMM,
            defaultCloudTranslationOptions: newTR
        ))
        #expect(singleResumeJobs[0].multimodalOptions == newMM)
        #expect(singleResumeJobs[0].translationOptions == newTR)
        #expect(singleResumeJobs[1].multimodalOptions == newMM)
        #expect(singleResumeJobs[1].translationOptions == newTR)

        // resumeSystemSuspended refreshes suspended jobs + queued siblings without counting queued siblings in resumedCount
        var suspendedJobs = [
            buildJob(workID: workA, trackID: "1", status: .paused, pauseReason: .systemSuspended, progress: 0.74),
            buildJob(workID: workA, trackID: "2", status: .queued, progress: 0)
        ]
        let resumedCount = AISubtitleQueueReducer.resumeSystemSuspended(
            in: &suspendedJobs,
            defaultCloudMultimodalOptions: newMM,
            defaultCloudTranslationOptions: newTR
        )
        #expect(resumedCount == 1)
        #expect(suspendedJobs[0].multimodalOptions == newMM)
        #expect(suspendedJobs[0].translationOptions == newTR)
        #expect(suspendedJobs[1].multimodalOptions == newMM)
        #expect(suspendedJobs[1].translationOptions == newTR)

        // resumeAll refreshes paused/failed + queued siblings
        var resumeAllJobs = [
            buildJob(workID: workA, trackID: "1", mode: .translateExistingSubtitle, asr: .appleOffline, translationEngine: .cloudAI, status: .paused, progress: 0.5),
            buildJob(workID: workA, trackID: "2", status: .queued, progress: 0)
        ]
        #expect(AISubtitleQueueReducer.resumeAll(
            in: &resumeAllJobs,
            localWorkID: workA,
            defaultCloudMultimodalOptions: newMM,
            defaultCloudTranslationOptions: newTR
        ))
        #expect(resumeAllJobs[0].translationOptions == newTR)
        #expect(resumeAllJobs[1].multimodalOptions == newMM)
        #expect(resumeAllJobs[1].translationOptions == newTR)
    }
}
