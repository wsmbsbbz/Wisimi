import Foundation

public struct AISubtitleQueueBannerState: Equatable, Sendable {
    public enum Tone: Equatable, Sendable {
        case active
        case paused
        case failed
    }

    public enum PrimaryAction: Equatable, Sendable {
        case pauseAll
        case resumeAll
        case retryFailed
    }

    public let headline: String
    public let tone: Tone
    public let progress: Double?
    public let primaryAction: PrimaryAction

    public init(headline: String, tone: Tone, progress: Double?, primaryAction: PrimaryAction) {
        self.headline = headline
        self.tone = tone
        self.progress = progress
        self.primaryAction = primaryAction
    }

    public var actionButtonTitle: String {
        switch primaryAction {
        case .pauseAll: "暂停"
        case .resumeAll: "继续"
        case .retryFailed: "重试"
        }
    }

    public var actionButtonSymbol: String {
        switch primaryAction {
        case .pauseAll: "pause"
        case .resumeAll: "play"
        case .retryFailed: "arrow.clockwise"
        }
    }
}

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
    public let activeTrackID: String?
    public let statusLine: String?
    public let degradedCueCount: Int
    public let bannerState: AISubtitleQueueBannerState?

    public var hasVisibleActivity: Bool {
        bannerState != nil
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
        let nextPending = running ?? jobs.first(where: { $0.status == .queued })
        currentTitle = nextPending?.trackTitle
        activeTrackID = nextPending?.trackID
        statusLine = running?.statusLine

        if activeCount > 0 {
            let inFlightTotal = activeCount + queuedCount
            let pct = progress.map { Int((min(max($0, 0), 1) * 100).rounded()) }
            let pctSuffix = pct.map { " · \($0)%" } ?? ""
            var headline = inFlightTotal > 1 ? "正在生成字幕 \(inFlightTotal) 项\(pctSuffix)" : "正在生成字幕\(pctSuffix)"
            if failedCount > 0 {
                headline += " · \(failedCount) 项失败"
            }
            bannerState = AISubtitleQueueBannerState(
                headline: headline,
                tone: .active,
                progress: progress,
                primaryAction: .pauseAll
            )
        } else if failedCount > 0 {
            let firstError = jobs.first(where: { $0.status == .failed })?.displayState.detailMessage
            let headline: String
            if let firstError {
                headline = failedCount > 1 ? "\(failedCount) 条生成失败 · \(firstError)" : "生成失败 · \(firstError)"
            } else {
                headline = "\(failedCount) 条字幕生成失败"
            }
            bannerState = AISubtitleQueueBannerState(
                headline: headline,
                tone: .failed,
                progress: nil,
                primaryAction: .retryFailed
            )
        } else if pausedCount > 0 {
            let headline = systemSuspendedCount == pausedCount
                ? "切回前台后继续（\(pausedCount) 条）"
                : "字幕任务已暂停（\(pausedCount) 条）"
            bannerState = AISubtitleQueueBannerState(
                headline: headline,
                tone: .paused,
                progress: nil,
                primaryAction: .resumeAll
            )
        } else {
            bannerState = nil
        }
    }

    public func shouldShowWorkDetailBanner(visibleTrackIDs: Set<String>? = nil) -> Bool {
        guard let bannerState else { return false }
        if bannerState.tone != .active {
            return true
        }
        let inFlightTotal = activeCount + queuedCount
        if inFlightTotal > 1 || failedCount > 0 || pausedCount > 0 {
            return true
        }
        if let visibleTrackIDs, let activeTrackID, !visibleTrackIDs.contains(activeTrackID) {
            return true
        }
        return false
    }
}

public enum AISubtitleQueueReducer {
    @discardableResult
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

    @discardableResult
    public static func suspendJobForSystem(id: UUID, in jobs: inout [AISubtitleJob]) -> Bool {
        guard let index = jobs.firstIndex(where: { $0.id == id }),
              jobs[index].status.isActive else { return false }
        let wasRunning = jobs[index].status != .queued
        jobs[index].status = .paused
        jobs[index].pauseReason = .systemSuspended
        jobs[index].errorMessage = nil
        jobs[index].stageDetail = nil
        if wasRunning { recordInterruption(&jobs[index]) }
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
            let wasRunning = jobs[index].status != .queued
            jobs[index].status = .paused
            jobs[index].pauseReason = reason
            jobs[index].errorMessage = nil
            if clearStageDetail {
                jobs[index].stageDetail = nil
            }
            if reason == .systemSuspended, wasRunning { recordInterruption(&jobs[index]) }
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
        defaultCloudMultimodalOptions: AIMultimodalSubtitleOptions? = nil,
        overrideTranslationOptions: AITranslationOptions? = nil,
        defaultCloudTranslationOptions: AITranslationOptions? = nil
    ) -> Bool {
        guard let index = jobs.firstIndex(where: { $0.id == id }),
              jobs[index].status == .paused || jobs[index].status == .failed else { return false }
        let localWorkID = jobs[index].localWorkID
        refreshOptionsForResume(
            &jobs[index],
            overrideMultimodalOptions: overrideMultimodalOptions,
            defaultCloudMultimodalOptions: defaultCloudMultimodalOptions,
            overrideTranslationOptions: overrideTranslationOptions,
            defaultCloudTranslationOptions: defaultCloudTranslationOptions
        )
        jobs[index].automaticResumeCount = 0
        jobs[index].status = .queued
        jobs[index].pauseReason = nil
        jobs[index].errorMessage = nil
        refreshQueuedSiblings(
            in: &jobs,
            localWorkID: localWorkID,
            excludingJobID: id,
            overrideMultimodalOptions: nil,
            defaultCloudMultimodalOptions: defaultCloudMultimodalOptions,
            overrideTranslationOptions: nil,
            defaultCloudTranslationOptions: defaultCloudTranslationOptions
        )
        return true
    }

    public static func resumeSystemSuspended(
        in jobs: inout [AISubtitleJob],
        defaultCloudMultimodalOptions: AIMultimodalSubtitleOptions? = nil,
        defaultCloudTranslationOptions: AITranslationOptions? = nil
    ) -> Int {
        var resumedCount = 0
        for index in jobs.indices
            where jobs[index].status == .paused && jobs[index].pauseReason == .systemSuspended {
            refreshOptionsForResume(
                &jobs[index],
                overrideMultimodalOptions: nil,
                defaultCloudMultimodalOptions: defaultCloudMultimodalOptions,
                overrideTranslationOptions: nil,
                defaultCloudTranslationOptions: defaultCloudTranslationOptions
            )
            jobs[index].status = .queued
            jobs[index].pauseReason = nil
            jobs[index].errorMessage = nil
            resumedCount += 1
        }
        if resumedCount > 0 {
            refreshQueuedSiblings(
                in: &jobs,
                localWorkID: nil,
                excludingJobID: nil,
                overrideMultimodalOptions: nil,
                defaultCloudMultimodalOptions: defaultCloudMultimodalOptions,
                overrideTranslationOptions: nil,
                defaultCloudTranslationOptions: defaultCloudTranslationOptions
            )
        }
        return resumedCount
    }

    public static func resumeAll(
        in jobs: inout [AISubtitleJob],
        localWorkID: UUID? = nil,
        overrideMultimodalOptions: AIMultimodalSubtitleOptions? = nil,
        defaultCloudMultimodalOptions: AIMultimodalSubtitleOptions? = nil,
        overrideTranslationOptions: AITranslationOptions? = nil,
        defaultCloudTranslationOptions: AITranslationOptions? = nil
    ) -> Bool {
        var changed = false
        for index in jobs.indices
            where (localWorkID == nil || jobs[index].localWorkID == localWorkID)
            && (jobs[index].status == .paused || jobs[index].status == .failed) {
            refreshOptionsForResume(
                &jobs[index],
                overrideMultimodalOptions: overrideMultimodalOptions,
                defaultCloudMultimodalOptions: defaultCloudMultimodalOptions,
                overrideTranslationOptions: overrideTranslationOptions,
                defaultCloudTranslationOptions: defaultCloudTranslationOptions
            )
            jobs[index].automaticResumeCount = 0
            jobs[index].status = .queued
            jobs[index].pauseReason = nil
            jobs[index].errorMessage = nil
            changed = true
        }
        guard changed else { return false }
        refreshQueuedSiblings(
            in: &jobs,
            localWorkID: localWorkID,
            excludingJobID: nil,
            overrideMultimodalOptions: overrideMultimodalOptions,
            defaultCloudMultimodalOptions: defaultCloudMultimodalOptions,
            overrideTranslationOptions: overrideTranslationOptions,
            defaultCloudTranslationOptions: defaultCloudTranslationOptions
        )
        return changed
    }

    public static func retryFailed(
        in jobs: inout [AISubtitleJob],
        localWorkID: UUID? = nil,
        overrideMultimodalOptions: AIMultimodalSubtitleOptions? = nil,
        defaultCloudMultimodalOptions: AIMultimodalSubtitleOptions? = nil,
        overrideTranslationOptions: AITranslationOptions? = nil,
        defaultCloudTranslationOptions: AITranslationOptions? = nil
    ) -> Bool {
        var changed = false
        for index in jobs.indices
            where (localWorkID == nil || jobs[index].localWorkID == localWorkID) && jobs[index].status == .failed {
            refreshOptionsForResume(
                &jobs[index],
                overrideMultimodalOptions: overrideMultimodalOptions,
                defaultCloudMultimodalOptions: defaultCloudMultimodalOptions,
                overrideTranslationOptions: overrideTranslationOptions,
                defaultCloudTranslationOptions: defaultCloudTranslationOptions
            )
            jobs[index].automaticResumeCount = 0
            jobs[index].status = .queued
            jobs[index].pauseReason = nil
            jobs[index].errorMessage = nil
            if jobs[index].asrEngine != .cloudAI {
                jobs[index].progress = jobs[index].hasIntermediateTranscript ? 0.5 : 0
            }
            changed = true
        }
        guard changed else { return false }
        refreshQueuedSiblings(
            in: &jobs,
            localWorkID: localWorkID,
            excludingJobID: nil,
            overrideMultimodalOptions: overrideMultimodalOptions,
            defaultCloudMultimodalOptions: defaultCloudMultimodalOptions,
            overrideTranslationOptions: overrideTranslationOptions,
            defaultCloudTranslationOptions: defaultCloudTranslationOptions
        )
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
                job.errorMessage = nil
                recordInterruption(&job)
            }
            return job
        }
    }

    private static func recordInterruption(_ job: inout AISubtitleJob) {
        if job.automaticResumeCount < 2 {
            job.automaticResumeCount += 1
            return
        }
        job.status = .failed
        job.pauseReason = nil
        job.errorMessage = "后台中断，已达到自动恢复上限，请手动重试"
    }

    private static func refreshQueuedSiblings(
        in jobs: inout [AISubtitleJob],
        localWorkID: UUID?,
        excludingJobID: UUID?,
        overrideMultimodalOptions: AIMultimodalSubtitleOptions?,
        defaultCloudMultimodalOptions: AIMultimodalSubtitleOptions?,
        overrideTranslationOptions: AITranslationOptions?,
        defaultCloudTranslationOptions: AITranslationOptions?
    ) {
        for index in jobs.indices
            where jobs[index].status == .queued
            && jobs[index].id != excludingJobID
            && (localWorkID == nil || jobs[index].localWorkID == localWorkID) {
            refreshOptionsForResume(
                &jobs[index],
                overrideMultimodalOptions: overrideMultimodalOptions,
                defaultCloudMultimodalOptions: defaultCloudMultimodalOptions,
                overrideTranslationOptions: overrideTranslationOptions,
                defaultCloudTranslationOptions: defaultCloudTranslationOptions
            )
        }
    }

    private static func refreshOptionsForResume(
        _ job: inout AISubtitleJob,
        overrideMultimodalOptions: AIMultimodalSubtitleOptions?,
        defaultCloudMultimodalOptions: AIMultimodalSubtitleOptions?,
        overrideTranslationOptions: AITranslationOptions?,
        defaultCloudTranslationOptions: AITranslationOptions?
    ) {
        if let overrideMultimodalOptions {
            job.multimodalOptions = overrideMultimodalOptions
        } else if job.asrEngine == .cloudAI, let defaultCloudMultimodalOptions {
            job.multimodalOptions = defaultCloudMultimodalOptions
        }

        if let overrideTranslationOptions {
            job.translationOptions = overrideTranslationOptions
        } else if job.translationEngine == .cloudAI || job.mode == .translateExistingSubtitle,
                  let defaultCloudTranslationOptions {
            job.translationOptions = defaultCloudTranslationOptions
        }
    }
}

public enum AISubtitleFailureDisposition: Equatable, Sendable {
    case suspendForSystem
    case fail(message: String)
}

public enum AISubtitleFailureClassifier {
    private static let transientURLErrorCodes: Set<Int> = [
        NSURLErrorTimedOut,
        NSURLErrorCannotFindHost,
        NSURLErrorCannotConnectToHost,
        NSURLErrorNetworkConnectionLost,
        NSURLErrorDNSLookupFailed,
        NSURLErrorNotConnectedToInternet,
        NSURLErrorInternationalRoamingOff,
        NSURLErrorCallIsActive,
        NSURLErrorDataNotAllowed
    ]

    private static let transientPOSIXErrorCodes: Set<Int32> = [
        EPIPE,
        ENETDOWN,
        ENETUNREACH,
        ECONNABORTED,
        ECONNRESET,
        ENOTCONN,
        ETIMEDOUT
    ]

    public static func isTransientTransportError(
        urlErrorCodeRaw: Int?,
        posixErrorCodeRaw: Int32?
    ) -> Bool {
        if let urlErrorCodeRaw, transientURLErrorCodes.contains(urlErrorCodeRaw) {
            return true
        }
        if let posixErrorCodeRaw, transientPOSIXErrorCodes.contains(posixErrorCodeRaw) {
            return true
        }
        return false
    }

    public static func classify(
        isCancellation: Bool,
        isTransientNetworkError: Bool,
        isMediaInterruption: Bool = false,
        isTerminalBusinessError: Bool,
        isAppBackgrounded: Bool,
        userFacingMessage: String
    ) -> AISubtitleFailureDisposition {
        if isCancellation {
            return .suspendForSystem
        }
        if isAppBackgrounded && isMediaInterruption { return .suspendForSystem }
        if isTerminalBusinessError {
            return .fail(message: userFacingMessage)
        }
        if isAppBackgrounded && isTransientNetworkError {
            return .suspendForSystem
        }
        return .fail(message: userFacingMessage)
    }
}
