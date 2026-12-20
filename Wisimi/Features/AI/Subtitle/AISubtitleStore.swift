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
    @ObservationIgnored var onSubtitleUpdated: ((UUID, String) -> Void)?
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
    @ObservationIgnored var didSuspendCurrentRun = false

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
        onSubtitleUpdated: ((UUID, String) -> Void)? = nil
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
        self.onSubtitleUpdated = onSubtitleUpdated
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
        for item in items {
            guard let mediaURL = item.track.playbackURL ?? item.existingSubtitleURL ?? item.track.downloadSourceURL else { continue }
            let key = AISubtitleKey.trackKey(for: item.track)
            let existingIndex = jobs.firstIndex { $0.localWorkID == item.localWorkID && $0.trackKey == key }
            if let existingIndex, jobs[existingIndex].status.isActive { continue }
            do {
                try storage.clearIntermediateSynchronously(for: item.localWorkID, trackKey: key)
            } catch {
                noticeMessage = error.localizedDescription
                continue
            }
            if let existingIndex { jobs.remove(at: existingIndex) }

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
        guard added || jobs.contains(where: { $0.status == .queued }) else { return }
        if added {
            backgroundExecutor.preparePermissionIfNeeded()
        }
        persistQueue()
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
        if activeJobID == jobID {
            processingTask?.cancel()
        }
        do {
            try storage.clearIntermediateSynchronously(for: removed.localWorkID, trackKey: removed.trackKey)
        } catch {
            noticeMessage = error.localizedDescription
        }
        persistQueue()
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
        if processingTask != nil {
            didSuspendCurrentRun = true
        }
        let stoppedActive = AISubtitleQueueReducer.pauseMatching(
            in: &jobs,
            activeJobID: activeJobID,
            reason: .systemSuspended,
            clearStageDetail: true
        ) { _ in true }
        if stoppedActive {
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

    func deleteSubtitle(localWorkID: UUID, track: TrackNode) async throws {
        try await removeSubtitleAssets(localWorkID: localWorkID, track: track)
        await loadRecordsIfNeeded(for: localWorkID)
        await library?.refreshSubtitleAvailability(for: localWorkID, storage: storage)
        revision += 1
        onSubtitleUpdated?(localWorkID, track.id)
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
            onSubtitleUpdated?(localWorkID, track.id)
        }
    }

    private func removeSubtitleAssets(localWorkID: UUID, track: TrackNode) async throws {
        let key = AISubtitleKey.trackKey(for: track)
        cancelMatchingJobs(localWorkID: localWorkID, trackKey: key)
        if let parsed = SubtitleFileNaming.parse(fileName: track.title), parsed.origin == .ai {
            if let fileURL = track.downloadSourceURL ?? track.playbackURL, fileURL.isFileURL {
                try await storage.removeSubtitleFile(at: fileURL)
            }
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

    private func cancelMatchingJobs(localWorkID: UUID, trackKey: String) {
        cancelJobs(matching: { $0.localWorkID == localWorkID && $0.trackKey == trackKey })
    }

    private func cancelJobs(matching predicate: (AISubtitleJob) -> Bool) {
        var cancelledActive = false
        jobs.removeAll { job in
            let matches = predicate(job)
            if matches, job.id == activeJobID {
                cancelledActive = true
            }
            return matches
        }
        if cancelledActive {
            processingTask?.cancel()
            startProcessingIfNeeded()
        }
        persistQueue()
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
