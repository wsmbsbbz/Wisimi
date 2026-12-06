import Foundation

public struct AISubtitleSummary: Equatable, Sendable {
    public let totalCount: Int
    public let activeCount: Int
    public let queuedCount: Int
    public let pausedCount: Int
    public let systemSuspendedCount: Int
    public let failedCount: Int
    public let completedCount: Int
    public let progress: Double?
    public let currentTitle: String?
    public let statusLine: String?
    public let degradedCueCount: Int

    public var hasVisibleActivity: Bool {
        activeCount > 0 || pausedCount > 0 || failedCount > 0
    }

    public init(jobs: [AISubtitleJob]) {
        totalCount = jobs.count
        activeCount = jobs.filter { $0.status == .preparing || $0.status == .transcribing || $0.status == .translating }.count
        queuedCount = jobs.filter { $0.status == .queued }.count
        pausedCount = jobs.filter { $0.status == .paused }.count
        systemSuspendedCount = jobs.filter { $0.status == .paused && $0.pauseReason == .systemSuspended }.count
        failedCount = jobs.filter { $0.status == .failed }.count
        completedCount = jobs.filter { $0.status == .completed }.count
        degradedCueCount = jobs.reduce(0) { $0 + $1.degradedCueCount }

        let unfinished = jobs.filter { $0.status != .completed }
        if unfinished.isEmpty {
            progress = nil
        } else {
            let sum = unfinished.reduce(0.0) { $0 + min(max($1.progress, 0), 1) }
            progress = sum / Double(unfinished.count)
        }

        let running = jobs.first { $0.status == .preparing || $0.status == .transcribing || $0.status == .translating }
        currentTitle = running?.trackTitle ?? jobs.first(where: { $0.status == .queued })?.trackTitle
        statusLine = running?.statusLine
    }
}

public enum AISubtitleQueueReducer {
    public static func pauseJob(
        id: UUID,
        in jobs: inout [AISubtitleJob],
        reason: AISubtitlePauseReason = .userInitiated
    ) -> Bool {
        guard let index = jobs.firstIndex(where: { $0.id == id }),
              jobs[index].status.isActive else { return false }
        jobs[index].status = .paused
        jobs[index].pauseReason = reason
        jobs[index].errorMessage = nil
        return true
    }

    public static func pauseMatching(
        in jobs: inout [AISubtitleJob],
        activeJobID: UUID?,
        reason: AISubtitlePauseReason,
        clearStageDetail: Bool,
        where predicate: (AISubtitleJob) -> Bool
    ) -> Bool {
        var stoppedActive = false
        for index in jobs.indices where predicate(jobs[index]) && jobs[index].status.isActive {
            jobs[index].status = .paused
            jobs[index].pauseReason = reason
            jobs[index].errorMessage = nil
            if clearStageDetail {
                jobs[index].stageDetail = nil
            }
            if jobs[index].id == activeJobID {
                stoppedActive = true
            }
        }
        return stoppedActive
    }

    public static func resumeJob(
        id: UUID,
        in jobs: inout [AISubtitleJob],
        overrideMultimodalOptions: AIMultimodalSubtitleOptions? = nil,
        defaultOpenRouterOptions: AIMultimodalSubtitleOptions? = nil
    ) -> Bool {
        guard let index = jobs.firstIndex(where: { $0.id == id }),
              jobs[index].status == .paused || jobs[index].status == .failed else { return false }
        refreshOptionsForResume(
            &jobs[index],
            override: overrideMultimodalOptions,
            defaultOpenRouterOptions: defaultOpenRouterOptions
        )
        jobs[index].status = .queued
        jobs[index].pauseReason = nil
        jobs[index].errorMessage = nil
        return true
    }

    public static func resumeSystemSuspended(
        in jobs: inout [AISubtitleJob],
        defaultOpenRouterOptions: AIMultimodalSubtitleOptions? = nil
    ) -> Int {
        var resumedCount = 0
        for index in jobs.indices
            where jobs[index].status == .paused && jobs[index].pauseReason == .systemSuspended {
            refreshOptionsForResume(&jobs[index], override: nil, defaultOpenRouterOptions: defaultOpenRouterOptions)
            jobs[index].status = .queued
            jobs[index].pauseReason = nil
            jobs[index].errorMessage = nil
            resumedCount += 1
        }
        return resumedCount
    }

    public static func resumeAll(
        in jobs: inout [AISubtitleJob],
        localWorkID: UUID? = nil,
        overrideMultimodalOptions: AIMultimodalSubtitleOptions? = nil,
        defaultOpenRouterOptions: AIMultimodalSubtitleOptions? = nil
    ) -> Bool {
        var changed = false
        for index in jobs.indices
            where (localWorkID == nil || jobs[index].localWorkID == localWorkID)
            && (jobs[index].status == .paused || jobs[index].status == .failed) {
            refreshOptionsForResume(
                &jobs[index],
                override: overrideMultimodalOptions,
                defaultOpenRouterOptions: defaultOpenRouterOptions
            )
            jobs[index].status = .queued
            jobs[index].pauseReason = nil
            jobs[index].errorMessage = nil
            changed = true
        }
        return changed
    }

    public static func retryFailed(
        in jobs: inout [AISubtitleJob],
        localWorkID: UUID? = nil,
        overrideMultimodalOptions: AIMultimodalSubtitleOptions? = nil,
        defaultOpenRouterOptions: AIMultimodalSubtitleOptions? = nil
    ) -> Bool {
        var changed = false
        for index in jobs.indices
            where (localWorkID == nil || jobs[index].localWorkID == localWorkID) && jobs[index].status == .failed {
            refreshOptionsForResume(
                &jobs[index],
                override: overrideMultimodalOptions,
                defaultOpenRouterOptions: defaultOpenRouterOptions
            )
            jobs[index].status = .queued
            jobs[index].pauseReason = nil
            jobs[index].errorMessage = nil
            if jobs[index].asrEngine != .openRouter {
                jobs[index].progress = jobs[index].hasIntermediateTranscript ? 0.5 : 0
            }
            changed = true
        }
        return changed
    }

    public static func prepareRestoredQueue(_ jobs: [AISubtitleJob]) -> [AISubtitleJob] {
        jobs.compactMap { original in
            guard original.status != .completed else { return nil }
            var job = original
            if job.status.isActive && job.status != .queued {
                job.status = .paused
                job.pauseReason = .systemSuspended
                job.stageDetail = nil
                job.errorMessage = "上次在后台中断，返回后将自动继续"
            }
            return job
        }
    }

    private static func refreshOptionsForResume(
        _ job: inout AISubtitleJob,
        override: AIMultimodalSubtitleOptions?,
        defaultOpenRouterOptions: AIMultimodalSubtitleOptions?
    ) {
        if let override {
            job.multimodalOptions = override
        } else if job.asrEngine == .openRouter, let defaultOpenRouterOptions {
            job.multimodalOptions = defaultOpenRouterOptions
        }
    }
}
