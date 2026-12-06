// swiftlint:disable file_length function_body_length
// Phase 3 refactor target
import Foundation
import Observation
import WisimiCore

struct AISubtitleSummary: Equatable {
    let totalCount: Int
    let activeCount: Int
    let queuedCount: Int
    let pausedCount: Int
    let systemSuspendedCount: Int
    let failedCount: Int
    let completedCount: Int
    let progress: Double?
    let currentTitle: String?
    let statusLine: String?
    let degradedCueCount: Int

    var hasVisibleActivity: Bool {
        activeCount > 0 || pausedCount > 0 || failedCount > 0
    }

    init(jobs: [AISubtitleJob]) {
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

@MainActor
@Observable
final class AISubtitleStore {
    static let shared = AISubtitleStore()

    private(set) var jobs: [AISubtitleJob] = []
    private(set) var recordsByWork: [UUID: [String: AISubtitleTrackRecord]] = [:]
    private(set) var revision = 0
    var noticeMessage: String?

    @ObservationIgnored var onSubtitleUpdated: ((UUID, String) -> Void)?
    @ObservationIgnored var isAudioPlaybackActiveProvider: (@MainActor () -> Bool)?
    @ObservationIgnored private let storage: AISubtitleStorage
    @ObservationIgnored private let appleTranscriber: any AudioTranscriptionProviding
    @ObservationIgnored private let multimodalEngine: any MultimodalSubtitleProviding
    @ObservationIgnored private let appleTranslator: any SubtitleTranslating
    @ObservationIgnored private let openRouterTranslator: any SubtitleTranslating
    @ObservationIgnored private let backgroundExecutor: any AISubtitleBackgroundExecuting
    @ObservationIgnored private let queueURL: URL
    @ObservationIgnored private let library: LocalWorkLibrary?
    @ObservationIgnored private let preferences: AISubtitlePreferences?
    @ObservationIgnored private var processingTask: Task<Void, Never>?
    @ObservationIgnored private var activeRunID: UUID?
    @ObservationIgnored private var activeJobID: UUID?
    @ObservationIgnored private var didSuspendCurrentRun = false

    init(
        storage: AISubtitleStorage = .shared,
        transcriber: any AudioTranscriptionProviding = AppleSpeechTranscriber(),
        multimodalEngine: any MultimodalSubtitleProviding = OpenRouterMultimodalSubtitleEngine(),
        appleTranslator: any SubtitleTranslating = AppleTranslationEngine(),
        openRouterTranslator: any SubtitleTranslating = OpenRouterTranslationEngine(),
        backgroundExecutor: (any AISubtitleBackgroundExecuting)? = nil,
        queueURL: URL? = nil,
        library: LocalWorkLibrary? = nil,
        preferences: AISubtitlePreferences? = nil,
        onSubtitleUpdated: ((UUID, String) -> Void)? = nil
    ) {
        self.storage = storage
        self.appleTranscriber = transcriber
        self.multimodalEngine = multimodalEngine
        self.appleTranslator = appleTranslator
        self.openRouterTranslator = openRouterTranslator
        self.backgroundExecutor = backgroundExecutor ?? IOSAISubtitleBackgroundExecutor()
        let defaultQueueURL = URL.applicationSupportDirectory.appendingPathComponent("AISubtitleQueue.json")
        self.queueURL = queueURL ?? defaultQueueURL
        self.library = library ?? (queueURL == nil ? .shared : nil)
        self.preferences = preferences ?? (queueURL == nil ? .shared : nil)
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
            guard let audioURL = item.track.playbackURL else { continue }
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
                audioURLString: audioURL.absoluteString,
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
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        guard jobs[index].status.isActive else { return }
        jobs[index].status = .paused
        jobs[index].pauseReason = .userInitiated
        jobs[index].errorMessage = nil
        if activeJobID == jobID {
            processingTask?.cancel()
            processingTask = nil
            activeJobID = nil
        }
        persistQueue()
        startProcessingIfNeeded()
    }

    func resume(jobID: UUID, updatedMultimodalOptions: AIMultimodalSubtitleOptions? = nil) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        guard jobs[index].status == .paused || jobs[index].status == .failed else { return }
        refreshOptionsForResume(at: index, override: updatedMultimodalOptions)
        jobs[index].status = .queued
        jobs[index].pauseReason = nil
        jobs[index].errorMessage = nil
        persistQueue()
        startProcessingIfNeeded()
    }

    func cancel(jobID: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        let removed = jobs.remove(at: index)
        if activeJobID == jobID {
            processingTask?.cancel()
            processingTask = nil
            activeJobID = nil
        }
        Task { await storage.clearIntermediate(for: removed.localWorkID, trackKey: removed.trackKey) }
        persistQueue()
        startProcessingIfNeeded()
    }

    func pauseAll(localWorkID: UUID? = nil) {
        pauseMatchingJobs(reason: .userInitiated, clearStageDetail: false) { job in
            localWorkID == nil || job.localWorkID == localWorkID
        }
    }

    func suspendActiveForSystem() {
        if processingTask != nil {
            didSuspendCurrentRun = true
        }
        pauseMatchingJobs(reason: .systemSuspended, clearStageDetail: true) { _ in true }
    }

    func handleAppDidBecomeActive() {
        resumeSystemSuspended()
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
        var resumedCount = 0
        for index in jobs.indices where jobs[index].status == .paused && jobs[index].pauseReason == .systemSuspended {
            refreshOptionsForResume(at: index, override: nil)
            jobs[index].status = .queued
            jobs[index].pauseReason = nil
            jobs[index].errorMessage = nil
            resumedCount += 1
        }
        if resumedCount > 0 {
            persistQueue()
            startProcessingIfNeeded()
        }
        return resumedCount
    }

    func resumeAll(localWorkID: UUID? = nil, updatedMultimodalOptions: AIMultimodalSubtitleOptions? = nil) {
        var changed = false
        for index in jobs.indices where (localWorkID == nil || jobs[index].localWorkID == localWorkID)
            && (jobs[index].status == .paused || jobs[index].status == .failed) {
            refreshOptionsForResume(at: index, override: updatedMultimodalOptions)
            jobs[index].status = .queued
            jobs[index].pauseReason = nil
            jobs[index].errorMessage = nil
            changed = true
        }
        if changed {
            persistQueue()
            startProcessingIfNeeded()
        }
    }

    func retryFailed(localWorkID: UUID? = nil, updatedMultimodalOptions: AIMultimodalSubtitleOptions? = nil) {
        var changed = false
        for index in jobs.indices where (localWorkID == nil || jobs[index].localWorkID == localWorkID) && jobs[index].status == .failed {
            refreshOptionsForResume(at: index, override: updatedMultimodalOptions)
            jobs[index].status = .queued
            jobs[index].pauseReason = nil
            jobs[index].errorMessage = nil
            if jobs[index].asrEngine != .openRouter {
                jobs[index].progress = jobs[index].hasIntermediateTranscript ? 0.5 : 0
            }
            changed = true
        }
        if changed {
            persistQueue()
            startProcessingIfNeeded()
        }
    }

    private func pauseMatchingJobs(
        reason: AISubtitlePauseReason,
        clearStageDetail: Bool,
        matching predicate: (AISubtitleJob) -> Bool
    ) {
        var stoppedActive = false
        for index in jobs.indices where predicate(jobs[index]) && jobs[index].status.isActive {
            jobs[index].status = .paused
            jobs[index].pauseReason = reason
            jobs[index].errorMessage = nil
            if clearStageDetail {
                jobs[index].stageDetail = nil
            }
            if jobs[index].id == activeJobID { stoppedActive = true }
        }
        if stoppedActive {
            processingTask?.cancel()
            processingTask = nil
            activeJobID = nil
        }
        persistQueue()
    }

    private func refreshOptionsForResume(at index: Int, override: AIMultimodalSubtitleOptions?) {
        if let override {
            jobs[index].multimodalOptions = override
        } else if jobs[index].asrEngine == .openRouter, let preferences {
            jobs[index].multimodalOptions = preferences.multimodalOptions
        }
    }

    func clearFinished(localWorkID: UUID? = nil) {
        jobs.removeAll { job in
            job.status == .completed && (localWorkID == nil || job.localWorkID == localWorkID)
        }
        persistQueue()
    }

    func deleteSubtitle(localWorkID: UUID, track: TrackNode) async throws {
        let key = AISubtitleKey.trackKey(for: track)
        cancelMatchingJobs(localWorkID: localWorkID, trackKey: key)
        try await storage.remove(localWorkID: localWorkID, trackKey: key)
        await loadRecordsIfNeeded(for: localWorkID)
        await library?.refreshSubtitleAvailability(for: localWorkID, storage: storage)
        revision += 1
        onSubtitleUpdated?(localWorkID, track.id)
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
            processingTask?.cancel()
            processingTask = nil
            activeJobID = nil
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
            processingTask?.cancel()
            processingTask = nil
            activeJobID = nil
            startProcessingIfNeeded()
        }
        persistQueue()
    }

    private func startProcessingIfNeeded() {
        guard processingTask == nil else { return }
        guard let nextJob = jobs.first(where: { $0.status == .queued }) else { return }

        let runID = UUID()
        activeRunID = runID
        activeJobID = nextJob.id
        processingTask = Task { [weak self] in
            await self?.runQueue(runID: runID)
        }
    }

    private func runQueue(runID: UUID) async {
        didSuspendCurrentRun = false
        let initialJob = jobs.first(where: { $0.status == .queued })
        let initialTitle = initialJob?.trackTitle ?? "AI 字幕生成"
        backgroundExecutor.beginRun(
            title: initialTitle,
            subtitle: "正在准备生成字幕…",
            isAudioPlaybackActive: { [weak self] in
                self?.isAudioPlaybackActiveProvider?() ?? false
            },
            onExpire: { [weak self] in
                self?.suspendActiveForSystem()
            }
        )

        var completedJobsInRun: [(workTitle: String, trackTitle: String)] = []
        while !Task.isCancelled && activeRunID == runID {
            guard let next = jobs.first(where: { $0.status == .queued }) else { break }
            activeJobID = next.id
            syncBackgroundProgress()
            await processJob(id: next.id)
            if job(withID: next.id)?.status == .completed {
                completedJobsInRun.append((next.workTitle, next.trackTitle))
            }
            syncBackgroundProgress()
        }

        let suspendedBySystem = didSuspendCurrentRun
        guard activeRunID == runID else { return }
        didSuspendCurrentRun = false
        activeRunID = nil
        activeJobID = nil
        processingTask = nil

        if !suspendedBySystem {
            let hasUnfinished = jobs.contains {
                $0.status.isActive || ($0.status == .paused && $0.pauseReason == .systemSuspended)
            }
            backgroundExecutor.endRun(success: !hasUnfinished)
            if let last = completedJobsInRun.last {
                await backgroundExecutor.notifyCompletionIfBackgrounded(
                    workTitle: last.workTitle,
                    trackTitle: last.trackTitle,
                    completedCount: completedJobsInRun.count
                )
            }
        }
    }

    private func syncBackgroundProgress() {
        let currentSummary = AISubtitleSummary(jobs: jobs)
        let title = currentSummary.currentTitle ?? "AI 字幕生成"
        let subtitle = currentSummary.statusLine ?? "正在后台处理…"
        backgroundExecutor.updateProgress(fraction: currentSummary.progress ?? 0, title: title, subtitle: subtitle)
    }

    private func processJob(id: UUID) async {
        guard let initial = job(withID: id) else { return }
        updateJob(id) {
            $0.status = .preparing
            $0.pauseReason = nil
            $0.errorMessage = nil
        }

        do {
            try Task.checkCancellation()
            let resolvedURLs = await resolveTrackMediaURLs(for: initial)
            var finalLines: [SubtitleLine] = []
            var degradedCount = 0

            switch initial.mode {
            case .transcribeAudio where initial.asrEngine == .openRouter:
                guard let audioURL = resolvedURLs.audioURL else {
                    throw AISubtitleError.missingAudioFile
                }
                let willTranslate = initial.translateToChinese && !initial.sourceLanguage.isChinese
                let checkpoint = await storage.loadChunkCheckpoint(for: initial.localWorkID, trackKey: initial.trackKey)
                updateJob(id) {
                    $0.status = willTranslate ? .translating : .transcribing
                    $0.progress = max($0.progress, 0.02)
                    $0.stageDetail = checkpoint.map {
                        "第 \($0.completedChunkCount + 1)/\($0.totalChunkCount) 片续传中…"
                    } ?? "声学切片与听译中…"
                }
                syncBackgroundProgress()
                let workContext = AISubtitleWorkContext(workTitle: initial.workTitle, trackTitle: initial.trackTitle)
                let localWorkID = initial.localWorkID
                let trackKey = initial.trackKey
                finalLines = try await multimodalEngine.generateSubtitles(
                    audioURL: audioURL,
                    language: initial.sourceLanguage,
                    translateToChinese: willTranslate,
                    options: initial.multimodalOptions,
                    context: workContext,
                    checkpoint: checkpoint,
                    onCheckpoint: { [weak self, storage] updated in
                        try? await storage.saveChunkCheckpoint(updated, for: localWorkID, trackKey: trackKey)
                        await MainActor.run { [weak self] in
                            self?.updateJob(id) { job in
                                if job.status == .transcribing || job.status == .translating {
                                    job.stageDetail = "第 \(updated.completedChunkCount)/\(updated.totalChunkCount) 片 · 已出 \(updated.accumulatedLines.count) 条"
                                }
                            }
                            self?.syncBackgroundProgress()
                        }
                    },
                    onProgress: { [weak self] fraction in
                        Task { @MainActor [weak self] in
                            self?.updateJob(id) { job in
                                if job.status == .transcribing || job.status == .translating {
                                    job.progress = max(job.progress, min(0.98, fraction))
                                }
                            }
                            self?.syncBackgroundProgress()
                        }
                    }
                )

            case .transcribeAudio, .translateExistingSubtitle:
                var sourceLines: [SubtitleLine]
                let localWorkID = initial.localWorkID
                let trackKey = initial.trackKey
                switch initial.mode {
                case .transcribeAudio:
                    if initial.hasIntermediateTranscript,
                       let cached = await storage.loadIntermediate(for: initial.localWorkID, trackKey: initial.trackKey),
                       !cached.isEmpty {
                        sourceLines = cached
                    } else {
                        guard let audioURL = resolvedURLs.audioURL else {
                            throw AISubtitleError.missingAudioFile
                        }
                        let asrCheckpoint = await storage.loadChunkCheckpoint(for: localWorkID, trackKey: trackKey)
                        updateJob(id) {
                            $0.status = .transcribing
                            $0.progress = max($0.progress, 0.02)
                            $0.stageDetail = asrCheckpoint.map {
                                "第 \($0.completedChunkCount + 1)/\($0.totalChunkCount) 段续传中…"
                            } ?? "离线语音识别中…"
                        }
                        syncBackgroundProgress()
                        let weight = initial.translateToChinese && !initial.sourceLanguage.isChinese ? 0.6 : 0.95
                        sourceLines = try await appleTranscriber.transcribe(
                            audioURL: audioURL,
                            language: initial.sourceLanguage,
                            modelID: nil,
                            checkpoint: asrCheckpoint,
                            onCheckpoint: { [weak self, storage] updated in
                                try? await storage.saveChunkCheckpoint(updated, for: localWorkID, trackKey: trackKey)
                                await MainActor.run { [weak self] in
                                    self?.updateJob(id) { job in
                                        if job.status == .transcribing {
                                            job.stageDetail = "第 \(updated.completedChunkCount)/\(updated.totalChunkCount) 段 · 已出 \(updated.accumulatedLines.count) 条"
                                        }
                                    }
                                    self?.syncBackgroundProgress()
                                }
                            },
                            onProgress: { [weak self] fraction in
                                Task { @MainActor [weak self] in
                                    self?.updateJob(id) { job in
                                        if job.status == .transcribing {
                                            job.progress = max(job.progress, fraction * weight)
                                        }
                                    }
                                    self?.syncBackgroundProgress()
                                }
                            }
                        )
                        try Task.checkCancellation()
                        try await storage.saveIntermediate(lines: sourceLines, for: initial.localWorkID, trackKey: initial.trackKey)
                        await storage.clearChunkCheckpoint(for: localWorkID, trackKey: trackKey)
                        updateJob(id) {
                            $0.hasIntermediateTranscript = true
                            $0.stageDetail = nil
                            $0.progress = weight
                        }
                        syncBackgroundProgress()
                    }

                case .translateExistingSubtitle:
                    guard let subtitleURL = resolvedURLs.subtitleURL,
                          FileManager.default.fileExists(atPath: subtitleURL.path) else {
                        throw AISubtitleError.missingExistingSubtitle
                    }
                    let content = try TrackTextDecoder.decode(Data(contentsOf: subtitleURL), maxBytes: 10_000_000)
                    let parsed = SubtitleParser.parse(content)
                    guard !parsed.isEmpty else {
                        throw AISubtitleError.existingSubtitleUnreadable
                    }
                    sourceLines = parsed
                }

                try Task.checkCancellation()

                let shouldTranslate = (initial.mode == .translateExistingSubtitle)
                    || (initial.translateToChinese && !initial.sourceLanguage.isChinese)

                finalLines = sourceLines
                if shouldTranslate {
                    let startProgress = initial.mode == .transcribeAudio ? 0.6 : 0.05
                    let translationCheckpoint = await storage.loadTranslationCheckpoint(for: localWorkID, trackKey: trackKey)
                    updateJob(id) {
                        $0.status = .translating
                        $0.progress = max($0.progress, startProgress)
                        $0.stageDetail = translationCheckpoint.map {
                            "第 \($0.completedCount)/\($0.totalCount) 句翻译续传中…"
                        }
                    }
                    syncBackgroundProgress()
                    let engine: any SubtitleTranslating = initial.translationEngine == .openRouter
                        ? openRouterTranslator
                        : appleTranslator
                    let result = try await engine.translate(
                        sourceLines,
                        sourceLanguage: initial.sourceLanguage,
                        options: initial.translationOptions,
                        checkpoint: translationCheckpoint,
                        onCheckpoint: { [weak self, storage] updated in
                            try? await storage.saveTranslationCheckpoint(updated, for: localWorkID, trackKey: trackKey)
                            await MainActor.run { [weak self] in
                                self?.updateJob(id) { job in
                                    if job.status == .translating {
                                        job.stageDetail = "已译 \(updated.completedCount)/\(updated.totalCount) 句"
                                    }
                                }
                                self?.syncBackgroundProgress()
                            }
                        },
                        onProgress: { [weak self] fraction in
                            Task { @MainActor [weak self] in
                                self?.updateJob(id) { job in
                                    if job.status == .translating {
                                        let mapped = startProgress + fraction * (0.98 - startProgress)
                                        job.progress = max(job.progress, mapped)
                                    }
                                }
                                self?.syncBackgroundProgress()
                            }
                        }
                    )
                    finalLines = result.lines
                    degradedCount = result.degradedCount
                }
            }

            try Task.checkCancellation()

            let origin: AISubtitleVTTOrigin = initial.mode == .translateExistingSubtitle ? .translate : .asr
            let isBilingual = finalLines.contains(where: \.isBilingual)
            let header = AISubtitleVTTHeader(
                bilingual: isBilingual,
                source: origin,
                languageCode: initial.sourceLanguage.rawValue,
                degradedCount: degradedCount
            )
            let record = AISubtitleTrackRecord(
                trackKey: initial.trackKey,
                trackTitle: initial.trackTitle,
                fileName: "\(initial.trackKey).vtt",
                bilingual: isBilingual,
                source: origin,
                languageCode: initial.sourceLanguage.rawValue,
                degradedCueCount: degradedCount,
                updatedAt: Date()
            )
            try await storage.save(lines: finalLines, header: header, record: record, localWorkID: initial.localWorkID)
            await storage.clearIntermediate(for: initial.localWorkID, trackKey: initial.trackKey)

            if degradedCount > 0 {
                noticeMessage = "「\(initial.trackTitle)」已生成字幕，其中 \(degradedCount) 句因翻译策略限制保留了原文。"
            }
            await loadRecordsIfNeeded(for: initial.localWorkID)
            await library?.refreshSubtitleAvailability(for: initial.localWorkID, storage: storage)
            revision += 1
            onSubtitleUpdated?(initial.localWorkID, initial.trackID)

            updateJob(id) {
                $0.status = .completed
                $0.progress = 1.0
                $0.stageDetail = nil
                $0.degradedCueCount = degradedCount
                $0.hasIntermediateTranscript = false
                $0.errorMessage = nil
            }
        } catch is CancellationError {
            // Leave status untouched if already paused or removed.
        } catch {
            updateJob(id) {
                $0.status = .failed
                $0.stageDetail = nil
                $0.errorMessage = error.userFacingMessage
            }
        }
        persistQueue()
    }

    private func job(withID id: UUID) -> AISubtitleJob? {
        jobs.first { $0.id == id }
    }

    private func resolveTrackMediaURLs(for job: AISubtitleJob) async -> (audioURL: URL?, subtitleURL: URL?) {
        let files = FileManager.default
        var resolvedAudio: URL?
        if let url = job.audioURL, (!url.isFileURL || files.fileExists(atPath: url.path)) {
            resolvedAudio = url
        }
        var resolvedSubtitle: URL?
        if let url = job.existingSubtitleURL, (!url.isFileURL || files.fileExists(atPath: url.path)) {
            resolvedSubtitle = url
        }

        if (resolvedAudio == nil || (job.mode == .translateExistingSubtitle && resolvedSubtitle == nil)),
           let library,
           let work = try? await library.loadWork(job.localWorkID),
           let match = Self.findMatchingTrack(in: work.tracks, trackID: job.trackID, trackKey: job.trackKey) {
            if resolvedAudio == nil, let url = match.track.playbackURL, (!url.isFileURL || files.fileExists(atPath: url.path)) {
                resolvedAudio = url
            }
            if resolvedSubtitle == nil,
               let url = match.siblings.matchingSubtitle(for: match.track)?.downloadSourceURL,
               (!url.isFileURL || files.fileExists(atPath: url.path)) {
                resolvedSubtitle = url
            }
        }

        let filesRoot = library?.contentDirectory(for: job.localWorkID)
            ?? storage.subtitleDirectory(for: job.localWorkID).deletingLastPathComponent().appendingPathComponent("files", isDirectory: true)
        if resolvedAudio == nil {
            resolvedAudio = Self.reanchorSandboxFileURL(job.audioURL, filesRoot: filesRoot)
        }
        if resolvedSubtitle == nil {
            resolvedSubtitle = Self.reanchorSandboxFileURL(job.existingSubtitleURL, filesRoot: filesRoot)
        }

        return (resolvedAudio, resolvedSubtitle)
    }

    private static func findMatchingTrack(
        in nodes: [TrackNode],
        trackID: String,
        trackKey: String
    ) -> (track: TrackNode, siblings: [TrackNode])? {
        for node in nodes {
            if let children = node.children {
                if let found = findMatchingTrack(in: children, trackID: trackID, trackKey: trackKey) {
                    return found
                }
            } else if node.isPlayable && (node.id == trackID || AISubtitleKey.trackKey(for: node) == trackKey) {
                return (node, nodes)
            }
        }
        return nil
    }

    private static func reanchorSandboxFileURL(_ staleURL: URL?, filesRoot: URL) -> URL? {
        guard let staleURL, staleURL.isFileURL else { return nil }
        let path = staleURL.path
        guard let range = path.range(of: "/files/") else { return nil }
        let relative = String(path[range.upperBound...])
        let candidate = filesRoot.appendingPathComponent(relative)
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    private func updateJob(_ id: UUID, mutate: (inout AISubtitleJob) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        mutate(&jobs[index])
    }

    private func loadPersistedQueue() {
        guard FileManager.default.fileExists(atPath: queueURL.path),
              let data = try? Data(contentsOf: queueURL),
              var decoded = try? JSONDecoder().decode([AISubtitleJob].self, from: data) else {
            return
        }
        for index in decoded.indices where decoded[index].status.isActive && decoded[index].status != .queued {
            decoded[index].status = .paused
            decoded[index].pauseReason = .systemSuspended
            decoded[index].stageDetail = nil
            decoded[index].errorMessage = "上次在后台中断，返回后将自动继续"
        }
        // Filter out already completed historical jobs on cold launch so the status banner stays clean.
        jobs = decoded.filter { $0.status != .completed }
        persistQueue()
    }

    private func persistQueue() {
        do {
            try FileManager.default.createDirectory(at: queueURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(jobs)
            try data.write(to: queueURL, options: .atomic)
        } catch {
            // Queue persistence failure should not crash playback.
        }
    }
}
