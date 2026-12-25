import Foundation
import Observation
import OSLog
import UIKit
import WisimiCore

nonisolated struct AISubtitleRequestItem: Sendable {
    let localWorkID: UUID
    let workTitle: String
    let track: TrackNode
    let existingSubtitleURL: URL?
    let mode: AISubtitleTaskMode

    init(
        localWorkID: UUID,
        workTitle: String = "",
        track: TrackNode,
        existingSubtitleURL: URL?,
        mode: AISubtitleTaskMode
    ) {
        self.localWorkID = localWorkID
        self.workTitle = workTitle
        self.track = track
        self.existingSubtitleURL = existingSubtitleURL
        self.mode = mode
    }
}

nonisolated extension AISubtitleKey {
    static func trackKey(for track: TrackNode) -> String {
        trackKey(raw: track.hash ?? track.playbackURL?.lastPathComponent ?? track.title)
    }
}

@MainActor
@Observable
final class AISubtitleStore {
    static let shared = AISubtitleStore()
    nonisolated static let logger = Logger(subsystem: "com.wsmbsbbz.wisimi", category: "AISubtitleStore")

    nonisolated static func logDebug(_ message: String) {
        logger.debug("\(message, privacy: .public)")
        DiagnosticLogService.shared.record(level: .debug, category: "AISubtitleStore", message: message)
    }

    var jobs: [AISubtitleJob] = [] {
        didSet { updateIdleTimer() }
    }

    var keepScreenAwake: Bool {
        get { preferences?.keepScreenAwake ?? false }
        set {
            preferences?.keepScreenAwake = newValue
            updateIdleTimer()
        }
    }

    private func updateIdleTimer() {
        guard managesIdleTimer else { return }
        let disabled = keepScreenAwake && jobs.contains { $0.status.isActive && $0.status != .queued }
        if UIApplication.shared.isIdleTimerDisabled != disabled { UIApplication.shared.isIdleTimerDisabled = disabled }
    }
    var recordsByWork: [UUID: [String: AISubtitleTrackRecord]] = [:]
    var revision = 0
    var noticeMessage: String?

    @ObservationIgnored private let managesIdleTimer: Bool
    @ObservationIgnored var onSubtitleEvent: ((AISubtitleUpdateEvent) -> Void)?
    @ObservationIgnored var isAudioPlaybackActiveProvider: (@MainActor () -> Bool)?
    @ObservationIgnored let storage: AISubtitleStorage
    @ObservationIgnored let appleTranscriber: any AudioTranscriptionProviding
    @ObservationIgnored let multimodalEngine: any MultimodalSubtitleProviding
    @ObservationIgnored let appleTranslator: any SubtitleTranslating
    @ObservationIgnored let cloudTranslator: any SubtitleTranslating
    @ObservationIgnored let backgroundExecutor: any AISubtitleBackgroundExecuting
    @ObservationIgnored let queueURL: URL
    @ObservationIgnored let library: LocalWorkLibrary?
    @ObservationIgnored let preferences: AISubtitlePreferences?
    @ObservationIgnored let isAppBackgroundedProvider: @MainActor () -> Bool
    @ObservationIgnored let networkReadinessProvider: @Sendable () async -> Bool
    @ObservationIgnored let activeProviderIDProvider: @MainActor () -> AIProviderID
    @ObservationIgnored var processingTask: Task<Void, Never>?
    @ObservationIgnored var resumeReadinessTask: Task<Void, Never>?
    @ObservationIgnored var activeRunID: UUID?
    @ObservationIgnored var activeJobID: UUID?
    @ObservationIgnored var activeStageDetailSequence: UInt64 = 0
    @ObservationIgnored var didSuspendCurrentRun = false
    @ObservationIgnored var livePreviewEntries: [UUID: PreviewCacheEntry] = [:]
    @ObservationIgnored var pendingTranslationSources: [UUID: [SubtitleLine]] = [:]
    @ObservationIgnored var livePreviewOrder: [UUID] = []
    @ObservationIgnored var previewSequence: UInt64 = 0

    init(
        storage: AISubtitleStorage = .shared,
        transcriber: any AudioTranscriptionProviding = AppleSpeechTranscriber(),
        multimodalEngine: any MultimodalSubtitleProviding = CloudMultimodalSubtitleEngine(),
        appleTranslator: any SubtitleTranslating = AppleTranslationEngine(),
        cloudTranslator: any SubtitleTranslating = CloudTranslationEngine(),
        backgroundExecutor: (any AISubtitleBackgroundExecuting)? = nil,
        queueURL: URL? = nil,
        library: LocalWorkLibrary? = nil,
        preferences: AISubtitlePreferences? = nil,
        isAppBackgroundedProvider: (@MainActor () -> Bool)? = nil,
        networkReadinessProvider: (@Sendable () async -> Bool)? = nil,
        activeProviderIDProvider: (@MainActor () -> AIProviderID)? = nil,
        onSubtitleEvent: ((AISubtitleUpdateEvent) -> Void)? = nil
    ) {
        managesIdleTimer = queueURL == nil
        self.storage = storage
        self.appleTranscriber = transcriber
        self.multimodalEngine = multimodalEngine
        self.appleTranslator = appleTranslator
        self.cloudTranslator = cloudTranslator
        self.backgroundExecutor = backgroundExecutor ?? IOSAISubtitleBackgroundExecutor()
        let defaultQueueURL = URL.applicationSupportDirectory.appendingPathComponent("AISubtitleQueue.json")
        self.queueURL = queueURL ?? defaultQueueURL
        self.library = library ?? (queueURL == nil ? .shared : nil)
        self.preferences = preferences ?? (queueURL == nil ? .shared : nil)
        self.isAppBackgroundedProvider = isAppBackgroundedProvider ?? {
            UIApplication.shared.applicationState != .active
        }
        self.networkReadinessProvider = networkReadinessProvider ?? {
            await AISubtitleNetworkSession.waitForNetworkReadiness(timeout: .seconds(3))
        }
        self.activeProviderIDProvider = activeProviderIDProvider ?? { AIProviderAccountStore.shared.activeProviderID }
        self.onSubtitleEvent = onSubtitleEvent
        loadPersistedQueue()
    }

    func jobs(forLocalWork id: UUID?) -> [AISubtitleJob] {
        guard let id else { return jobs }
        return jobs.filter { $0.localWorkID == id }
    }

    func summary(forLocalWork id: UUID? = nil) -> AISubtitleSummary {
        AISubtitleSummary(jobs: jobs(forLocalWork: id))
    }

    func activeJob(localWorkID: UUID, track: TrackNode) -> AISubtitleJob? {
        let key = AISubtitleKey.trackKey(for: track)
        return jobs.first { $0.localWorkID == localWorkID && $0.trackKey == key && !$0.status.isFinished }
    }

    func record(localWorkID: UUID, track: TrackNode) -> AISubtitleTrackRecord? {
        let key = AISubtitleKey.trackKey(for: track)
        return recordsByWork[localWorkID]?[key]
    }

    func loadRecordsIfNeeded(for localWorkID: UUID) async {
        let loaded = await storage.allRecords(for: localWorkID)
        recordsByWork[localWorkID] = loaded
    }

    func enqueue(
        items: [AISubtitleRequestItem],
        sourceLanguage: AISubtitleLanguage,
        translateToChinese: Bool,
        asrEngine: AISubtitleASREngineKind = .appleOffline,
        multimodalOptions: AIMultimodalSubtitleOptions = .default,
        translationEngine: AISubtitleTranslationEngineKind,
        translationOptions: AITranslationOptions = .default
    ) {
        var added = false
        var revertedJobs: [AISubtitleJob] = []
        for item in items {
            guard let mediaURL = item.track.playbackURL ?? item.existingSubtitleURL ?? item.track.downloadSourceURL else { continue }
            let key = AISubtitleKey.trackKey(for: item.track)
            let conflictingIndices = jobs.indices.filter { idx in
                let existing = jobs[idx]
                return existing.localWorkID == item.localWorkID
                    && jobsConflict(existing: existing, incomingItem: item)
            }
            if conflictingIndices.contains(where: { jobs[$0].status.isActive }) { continue }
            do {
                try storage.clearIntermediateSynchronously(for: item.localWorkID, trackKey: key)
                for idx in conflictingIndices where jobs[idx].trackKey != key {
                    try storage.clearIntermediateSynchronously(for: item.localWorkID, trackKey: jobs[idx].trackKey)
                }
            } catch {
                noticeMessage = error.localizedDescription
                continue
            }
            for idx in conflictingIndices.reversed() {
                let removed = jobs.remove(at: idx)
                removePreview(for: removed.id)
                if !removed.status.isFinished {
                    revertedJobs.append(removed)
                }
            }

            let job = AISubtitleJob(
                id: UUID(),
                localWorkID: item.localWorkID,
                workTitle: item.workTitle,
                trackID: item.track.id,
                trackKey: key,
                trackTitle: item.track.title,
                audioURLString: mediaURL.absoluteString,
                existingSubtitleURLString: item.existingSubtitleURL?.absoluteString,
                duration: item.track.duration,
                mode: item.mode,
                sourceLanguage: sourceLanguage,
                translateToChinese: translateToChinese,
                asrEngine: asrEngine,
                multimodalOptions: multimodalOptions,
                translationEngine: translationEngine,
                translationOptions: translationOptions,
                status: .queued,
                progress: 0,
                errorMessage: nil,
                degradedCueCount: 0,
                hasIntermediateTranscript: false,
                createdAt: Date()
            )
            jobs.append(job)
            added = true
        }
        guard added || !revertedJobs.isEmpty || jobs.contains(where: { $0.status == .queued }) else { return }
        if added {
            backgroundExecutor.preparePermissionIfNeeded()
        }
        persistQueue()
        for removed in revertedJobs {
            onSubtitleEvent?(.reverted(
                localWorkID: removed.localWorkID,
                trackID: removed.trackID,
                trackKey: removed.trackKey,
                trackTitle: removed.trackTitle,
                mediaURLString: removed.existingSubtitleURLString ?? removed.audioURLString
            ))
        }
        startProcessingIfNeeded()
    }

    func pause(jobID: UUID) {
        guard AISubtitleQueueReducer.pauseJob(id: jobID, in: &jobs) else { return }
        if activeJobID == jobID {
            processingTask?.cancel()
        }
        persistQueue()
        startProcessingIfNeeded()
    }

    func resume(jobID: UUID) {
        let providerID = activeProviderIDProvider()
        guard AISubtitleQueueReducer.resumeJob(
            id: jobID,
            in: &jobs,
            defaultCloudMultimodalOptions: preferences?.multimodalOptions(for: providerID),
            defaultCloudTranslationOptions: preferences?.translationOptions(for: providerID)
        ) else { return }
        persistQueue()
        startProcessingIfNeeded()
    }

    func skipFailedSegmentAndResume(jobID: UUID) {
        guard let job = job(withID: jobID), job.canSkipFailedUnit else { return }
        updateJob(jobID) { $0.skipIndex = job.refusedIndex }
        resume(jobID: jobID)
    }

    func cancel(jobID: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        let removed = jobs.remove(at: index)
        removePreview(for: removed.id)
        if activeJobID == jobID {
            processingTask?.cancel()
        }
        do {
            try storage.clearIntermediateSynchronously(for: removed.localWorkID, trackKey: removed.trackKey)
        } catch {
            noticeMessage = error.localizedDescription
        }
        persistQueue()
        onSubtitleEvent?(.reverted(
            localWorkID: removed.localWorkID,
            trackID: removed.trackID,
            trackKey: removed.trackKey,
            trackTitle: removed.trackTitle,
            mediaURLString: removed.existingSubtitleURLString ?? removed.audioURLString
        ))
        startProcessingIfNeeded()
    }

    func pauseAll(localWorkID: UUID? = nil) {
        let stoppedActive = AISubtitleQueueReducer.pauseMatching(
            in: &jobs,
            activeJobID: activeJobID,
            reason: .userInitiated,
            clearStageDetail: false
        ) { job in
            localWorkID == nil || job.localWorkID == localWorkID
        }
        if stoppedActive {
            processingTask?.cancel()
        }
        persistQueue()
    }

    func suspendActiveForSystem() {
        resumeReadinessTask?.cancel()
        resumeReadinessTask = nil
        let stoppedActive = AISubtitleQueueReducer.pauseMatching(
            in: &jobs,
            activeJobID: activeJobID,
            reason: .systemSuspended,
            clearStageDetail: true
        ) { _ in true }
        if stoppedActive {
            didSuspendCurrentRun = true
            processingTask?.cancel()
        }
        persistQueue()
    }

    func handleAppDidBecomeActive() {
        let hasSuspended = jobs.contains { $0.status == .paused && $0.pauseReason == .systemSuspended }
        guard hasSuspended else { return }
        resumeReadinessTask?.cancel()
        let readiness = networkReadinessProvider
        resumeReadinessTask = Task { @MainActor [weak self] in
            _ = await readiness()
            guard !Task.isCancelled, let self else { return }
            self.resumeReadinessTask = nil
            self.resumeSystemSuspended()
        }
    }

    func handlePlaybackStateChanged(wantsPlayback: Bool) {
        if wantsPlayback {
            resumeSystemSuspended()
        } else {
            backgroundExecutor.ensureGraceWindowIfNeeded()
        }
    }

    @discardableResult
    func resumeSystemSuspended() -> Int {
        let providerID = activeProviderIDProvider()
        let resumedCount = AISubtitleQueueReducer.resumeSystemSuspended(
            in: &jobs,
            defaultCloudMultimodalOptions: preferences?.multimodalOptions(for: providerID),
            defaultCloudTranslationOptions: preferences?.translationOptions(for: providerID)
        )
        if resumedCount > 0 {
            persistQueue()
            startProcessingIfNeeded()
        }
        return resumedCount
    }

    func resumeAll(localWorkID: UUID? = nil) {
        let providerID = activeProviderIDProvider()
        let changed = AISubtitleQueueReducer.resumeAll(
            in: &jobs,
            localWorkID: localWorkID,
            defaultCloudMultimodalOptions: preferences?.multimodalOptions(for: providerID),
            defaultCloudTranslationOptions: preferences?.translationOptions(for: providerID)
        )
        if changed {
            persistQueue()
            startProcessingIfNeeded()
        }
    }

    func retryFailed(localWorkID: UUID? = nil) {
        let providerID = activeProviderIDProvider()
        let changed = AISubtitleQueueReducer.retryFailed(
            in: &jobs,
            localWorkID: localWorkID,
            defaultCloudMultimodalOptions: preferences?.multimodalOptions(for: providerID),
            defaultCloudTranslationOptions: preferences?.translationOptions(for: providerID)
        )
        if changed {
            persistQueue()
            startProcessingIfNeeded()
        }
    }

    func clearFinished(localWorkID: UUID? = nil) {
        jobs.removeAll { job in
            job.status == .completed && (localWorkID == nil || job.localWorkID == localWorkID)
        }
        persistQueue()
    }
}

extension AISubtitleStore {
    func deleteSubtitle(localWorkID: UUID, track: TrackNode) async throws {
        try await removeSubtitleAssets(localWorkID: localWorkID, track: track)
        await loadRecordsIfNeeded(for: localWorkID)
        await library?.refreshSubtitleAvailability(for: localWorkID, storage: storage)
        revision += 1
        onSubtitleEvent?(.reverted(
            localWorkID: localWorkID,
            trackID: track.id,
            trackKey: AISubtitleKey.trackKey(for: track),
            trackTitle: track.title,
            mediaURLString: (track.downloadSourceURL ?? track.playbackURL)?.absoluteString
        ))
    }

    func removeSubtitlesForDeletedTracks(localWorkID: UUID, tracks: [TrackNode]) async {
        guard !tracks.isEmpty else { return }
        for track in tracks {
            do {
                try await removeSubtitleAssets(localWorkID: localWorkID, track: track)
            } catch {
                let msg = "清理已删除音轨的 AI 字幕失败：\(error.localizedDescription)"
                Self.logger.error("\(msg, privacy: .public)")
                DiagnosticLogService.shared.record(level: .error, category: "AISubtitleStore", message: msg)
            }
        }
        await loadRecordsIfNeeded(for: localWorkID)
        await library?.refreshSubtitleAvailability(for: localWorkID, storage: storage)
        revision += 1
        for track in tracks {
            onSubtitleEvent?(.reverted(
                localWorkID: localWorkID,
                trackID: track.id,
                trackKey: AISubtitleKey.trackKey(for: track),
                trackTitle: track.title,
                mediaURLString: (track.downloadSourceURL ?? track.playbackURL)?.absoluteString
            ))
        }
    }

    private func removeSubtitleAssets(localWorkID: UUID, track: TrackNode) async throws {
        let key = AISubtitleKey.trackKey(for: track)
        let trackURL = track.downloadSourceURL ?? track.playbackURL
        cancelJobs(matching: { job in
            guard job.localWorkID == localWorkID else { return false }
            if job.trackKey == key { return true }
            let jobURL = job.existingSubtitleURL ?? job.audioURL
            if AISubtitleTrackMatcher.matches(
                subtitleTitle: track.title,
                subtitleURL: trackURL,
                audioTitle: job.trackTitle,
                audioURL: job.audioURL
            ) { return true }
            if AISubtitleTrackMatcher.matches(
                subtitleTitle: job.trackTitle,
                subtitleURL: jobURL,
                audioTitle: track.title,
                audioURL: track.playbackURL
            ) { return true }
            return false
        }, emitRevert: false)
        if let parsed = SubtitleFileNaming.parse(fileName: track.title), parsed.origin == .ai {
            if let fileURL = track.downloadSourceURL ?? track.playbackURL, fileURL.isFileURL {
                try await storage.removeSubtitleFile(at: fileURL)
            }
            await storage.clearIntermediate(for: localWorkID, trackKey: key)
        } else {
            if let audioURL = track.playbackURL, audioURL.isFileURL {
                try await storage.removeAISubtitles(forAudioFileURL: audioURL)
            }
            try await storage.remove(localWorkID: localWorkID, trackKey: key)
        }
    }

    func cancelJobs(forLocalWork id: UUID, trackID: String? = nil) {
        cancelJobs(matching: { $0.localWorkID == id && (trackID == nil || $0.trackID == trackID) })
    }

    private func cancelJobs(matching predicate: (AISubtitleJob) -> Bool, emitRevert: Bool = true) {
        var cancelledActive = false
        var removedJobs: [AISubtitleJob] = []
        jobs.removeAll { job in
            let matches = predicate(job)
            if matches {
                removedJobs.append(job)
                if job.id == activeJobID {
                    cancelledActive = true
                }
            }
            return matches
        }
        if cancelledActive {
            processingTask?.cancel()
        }
        for removed in removedJobs {
            removePreview(for: removed.id)
            do {
                try storage.clearIntermediateSynchronously(for: removed.localWorkID, trackKey: removed.trackKey)
            } catch {
                let msg = "清理取消任务的断点失败：\(error.localizedDescription)"
                Self.logger.error("\(msg, privacy: .public)")
                DiagnosticLogService.shared.record(level: .error, category: "AISubtitleStore", message: msg)
            }
        }
        persistQueue()
        if emitRevert {
            for removed in removedJobs {
                onSubtitleEvent?(.reverted(
                    localWorkID: removed.localWorkID,
                    trackID: removed.trackID,
                    trackKey: removed.trackKey,
                    trackTitle: removed.trackTitle,
                    mediaURLString: removed.existingSubtitleURLString ?? removed.audioURLString
                ))
            }
        }
        if cancelledActive {
            startProcessingIfNeeded()
        }
    }

    func loadPersistedQueue() {
        guard FileManager.default.fileExists(atPath: queueURL.path) else { return }
        do {
            let decoded = try JSONDecoder().decode([AISubtitleJob].self, from: Data(contentsOf: queueURL))
            jobs = AISubtitleQueueReducer.prepareRestoredQueue(decoded)
            try writeQueue()
        } catch {
            noticeMessage = "字幕任务恢复失败：\(error.localizedDescription)"
        }
    }

    func writeQueue() throws {
        try FileManager.default.createDirectory(at: queueURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(jobs)
        try data.write(to: queueURL, options: .atomic)
    }

    func persistQueue() {
        do {
            try writeQueue()
        } catch {
            noticeMessage = "无法保存字幕任务：\(error.localizedDescription)"
        }
    }
}
