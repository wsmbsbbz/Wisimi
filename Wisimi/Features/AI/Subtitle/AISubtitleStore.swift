import Foundation
import Observation
import OSLog
import UIKit
import WisimiCore

@MainActor
@Observable
final class AISubtitleStore {
    static let shared = AISubtitleStore()
    nonisolated static let logger = Logger(subsystem: "com.wsmbsbbz.wisimi", category: "AISubtitleStore")

    var jobs: [AISubtitleJob] = []
    var recordsByWork: [UUID: [String: AISubtitleTrackRecord]] = [:]
    var revision = 0
    var noticeMessage: String?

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
            if let existingIndex = jobs.firstIndex(where: { $0.localWorkID == item.localWorkID && $0.trackKey == key }) {
                if jobs[existingIndex].status.isActive { continue }
                if jobs[existingIndex].id == activeJobID {
                    processingTask?.cancel()
                }
                jobs.remove(at: existingIndex)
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
            cancelActiveProcessingTask()
        }
        persistQueue()
        startProcessingIfNeeded()
    }

    func resume(jobID: UUID, updatedMultimodalOptions: AIMultimodalSubtitleOptions? = nil) {
        guard AISubtitleQueueReducer.resumeJob(
            id: jobID,
            in: &jobs,
            overrideMultimodalOptions: updatedMultimodalOptions,
            defaultCloudMultimodalOptions: preferences?.multimodalOptions(for: activeProviderIDProvider())
        ) else { return }
        persistQueue()
        startProcessingIfNeeded()
    }

    func cancel(jobID: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        let removed = jobs.remove(at: index)
        if activeJobID == jobID {
            cancelActiveProcessingTask()
        }
        Task { await storage.clearIntermediate(for: removed.localWorkID, trackKey: removed.trackKey) }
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
            cancelActiveProcessingTask()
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
            cancelActiveProcessingTask()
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
        let resumedCount = AISubtitleQueueReducer.resumeSystemSuspended(
            in: &jobs,
            defaultCloudMultimodalOptions: preferences?.multimodalOptions(for: activeProviderIDProvider())
        )
        if resumedCount > 0 {
            persistQueue()
            startProcessingIfNeeded()
        }
        return resumedCount
    }

    func resumeAll(localWorkID: UUID? = nil, updatedMultimodalOptions: AIMultimodalSubtitleOptions? = nil) {
        let changed = AISubtitleQueueReducer.resumeAll(
            in: &jobs,
            localWorkID: localWorkID,
            overrideMultimodalOptions: updatedMultimodalOptions,
            defaultCloudMultimodalOptions: preferences?.multimodalOptions(for: activeProviderIDProvider())
        )
        if changed {
            persistQueue()
            startProcessingIfNeeded()
        }
    }

    func retryFailed(localWorkID: UUID? = nil, updatedMultimodalOptions: AIMultimodalSubtitleOptions? = nil) {
        let changed = AISubtitleQueueReducer.retryFailed(
            in: &jobs,
            localWorkID: localWorkID,
            overrideMultimodalOptions: updatedMultimodalOptions,
            defaultCloudMultimodalOptions: preferences?.multimodalOptions(for: activeProviderIDProvider())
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
                Self.logger.error("清理已删除音轨的 AI 字幕失败：\(error.localizedDescription, privacy: .public)")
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
        var cancelledActive = false
        jobs.removeAll { job in
            let matches = job.localWorkID == id && (trackID == nil || job.trackID == trackID)
            if matches && job.id == activeJobID {
                cancelledActive = true
            }
            return matches
        }
        if cancelledActive {
            cancelActiveProcessingTask()
            startProcessingIfNeeded()
        }
        persistQueue()
    }

    private func cancelMatchingJobs(localWorkID: UUID, trackKey: String) {
        var cancelledActive = false
        jobs.removeAll { job in
            let matches = job.localWorkID == localWorkID && job.trackKey == trackKey
            if matches && job.id == activeJobID { cancelledActive = true }
            return matches
        }
        if cancelledActive {
            cancelActiveProcessingTask()
            startProcessingIfNeeded()
        }
        persistQueue()
    }

    private func cancelActiveProcessingTask() {
        processingTask?.cancel()
        processingTask = nil
        activeJobID = nil
    }
}
