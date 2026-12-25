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
        pauseMatching(
            in: &jobs,
            activeJobID: id,
            reason: reason,
            clearStageDetail: false,
            where: { $0.id == id }
        )
    }

    @discardableResult
    public static func suspendJobForSystem(id: UUID, in jobs: inout [AISubtitleJob]) -> Bool {
        pauseMatching(
            in: &jobs,
            activeJobID: id,
            reason: .systemSuspended,
            clearStageDetail: true,
            where: { $0.id == id }
        )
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
        defaultCloudMultimodalOptions: AIMultimodalSubtitleOptions? = nil,
        defaultCloudTranslationOptions: AITranslationOptions? = nil
    ) -> Bool {
        requeueMatching(
            in: &jobs,
            localWorkID: nil,
            resetAutomaticResumeCount: true,
            resetOfflineFailedProgress: false,
            defaultCloudMultimodalOptions: defaultCloudMultimodalOptions,
            defaultCloudTranslationOptions: defaultCloudTranslationOptions,
            excludingSiblingJobID: id,
            siblingLocalWorkID: jobs.first(where: { $0.id == id })?.localWorkID,
            where: { $0.id == id && ($0.status == .paused || $0.status == .failed) }
        ) > 0
    }

    public static func resumeSystemSuspended(
        in jobs: inout [AISubtitleJob],
        defaultCloudMultimodalOptions: AIMultimodalSubtitleOptions? = nil,
        defaultCloudTranslationOptions: AITranslationOptions? = nil
    ) -> Int {
        requeueMatching(
            in: &jobs,
            localWorkID: nil,
            resetAutomaticResumeCount: false,
            resetOfflineFailedProgress: false,
            defaultCloudMultimodalOptions: defaultCloudMultimodalOptions,
            defaultCloudTranslationOptions: defaultCloudTranslationOptions,
            where: { $0.status == .paused && $0.pauseReason == .systemSuspended }
        )
    }

    public static func resumeAll(
        in jobs: inout [AISubtitleJob],
        localWorkID: UUID? = nil,
        defaultCloudMultimodalOptions: AIMultimodalSubtitleOptions? = nil,
        defaultCloudTranslationOptions: AITranslationOptions? = nil
    ) -> Bool {
        requeueMatching(
            in: &jobs,
            localWorkID: localWorkID,
            resetAutomaticResumeCount: true,
            resetOfflineFailedProgress: false,
            defaultCloudMultimodalOptions: defaultCloudMultimodalOptions,
            defaultCloudTranslationOptions: defaultCloudTranslationOptions,
            where: { $0.status == .paused || $0.status == .failed }
        ) > 0
    }

    public static func retryFailed(
        in jobs: inout [AISubtitleJob],
        localWorkID: UUID? = nil,
        defaultCloudMultimodalOptions: AIMultimodalSubtitleOptions? = nil,
        defaultCloudTranslationOptions: AITranslationOptions? = nil
    ) -> Bool {
        requeueMatching(
            in: &jobs,
            localWorkID: localWorkID,
            resetAutomaticResumeCount: true,
            resetOfflineFailedProgress: true,
            defaultCloudMultimodalOptions: defaultCloudMultimodalOptions,
            defaultCloudTranslationOptions: defaultCloudTranslationOptions,
            where: { $0.status == .failed }
        ) > 0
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

    private static func requeueMatching(
        in jobs: inout [AISubtitleJob],
        localWorkID: UUID?,
        resetAutomaticResumeCount: Bool,
        resetOfflineFailedProgress: Bool,
        defaultCloudMultimodalOptions: AIMultimodalSubtitleOptions?,
        defaultCloudTranslationOptions: AITranslationOptions?,
        excludingSiblingJobID: UUID? = nil,
        siblingLocalWorkID: UUID? = nil,
        where predicate: (AISubtitleJob) -> Bool
    ) -> Int {
        var count = 0
        for index in jobs.indices
            where (localWorkID == nil || jobs[index].localWorkID == localWorkID) && predicate(jobs[index]) {
            refreshOptions(
                &jobs[index],
                defaultCloudMultimodalOptions: defaultCloudMultimodalOptions,
                defaultCloudTranslationOptions: defaultCloudTranslationOptions
            )
            if resetAutomaticResumeCount {
                jobs[index].automaticResumeCount = 0
            }
            jobs[index].status = .queued
            jobs[index].pauseReason = nil
            jobs[index].errorMessage = nil
            if resetOfflineFailedProgress {
                jobs[index].skipIndex = nil
                if jobs[index].mode != .translateExistingSubtitle && jobs[index].asrEngine != .cloudAI {
                    jobs[index].progress = jobs[index].hasIntermediateTranscript ? 0.5 : 0
                }
            }
            count += 1
        }
        guard count > 0 else { return 0 }

        let targetSiblingWorkID = siblingLocalWorkID ?? localWorkID
        for index in jobs.indices
            where jobs[index].status == .queued
            && jobs[index].id != excludingSiblingJobID
            && (targetSiblingWorkID == nil || jobs[index].localWorkID == targetSiblingWorkID) {
            refreshOptions(
                &jobs[index],
                defaultCloudMultimodalOptions: defaultCloudMultimodalOptions,
                defaultCloudTranslationOptions: defaultCloudTranslationOptions
            )
        }
        return count
    }

    private static func refreshOptions(
        _ job: inout AISubtitleJob,
        defaultCloudMultimodalOptions: AIMultimodalSubtitleOptions?,
        defaultCloudTranslationOptions: AITranslationOptions?
    ) {
        if job.asrEngine == .cloudAI, let defaultCloudMultimodalOptions {
            job.multimodalOptions = defaultCloudMultimodalOptions
        }
        if job.translationEngine == .cloudAI || job.mode == .translateExistingSubtitle,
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
