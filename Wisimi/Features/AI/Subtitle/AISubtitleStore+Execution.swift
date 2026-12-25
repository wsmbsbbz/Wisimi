import Foundation
import OSLog
import WisimiCore

extension AISubtitleStore {
    func startProcessingIfNeeded() {
        guard processingTask == nil else { return }
        guard let nextJob = jobs.first(where: { $0.status == .queued }) else { return }

        let runID = UUID()
        activeRunID = runID
        activeJobID = nextJob.id
        processingTask = Task { [weak self] in
            await self?.runQueue(runID: runID)
        }
    }

    func runQueue(runID: UUID) async {
        didSuspendCurrentRun = false
        let initialJob = jobs.first(where: { $0.status == .queued })
        let initialTitle = initialJob?.trackTitle ?? "AI 字幕生成"
        backgroundExecutor.beginRun(
            title: initialTitle,
            subtitle: "正在准备生成字幕…",
            isAudioPlaybackActive: { [weak self] in
                self?.isAudioPlaybackActiveProvider?() ?? false
            },
            shouldSuspendOnExpire: {
                !BackgroundAIRequestTransport.shared.hasInFlightUpload
            },
            onExpire: { [weak self] in
                self?.suspendActiveForSystem()
            }
        )

        var runFailed = false
        var completedJobsInRun: [(workTitle: String, trackTitle: String)] = []
        while !Task.isCancelled && activeRunID == runID {
            guard let next = jobs.first(where: { $0.status == .queued }) else { break }
            activeJobID = next.id
            syncBackgroundProgress()
            await BackgroundAIRequestTransport.$jobID.withValue(next.id) { await processJob(id: next.id) }
            if job(withID: next.id)?.status == .completed {
                completedJobsInRun.append((next.workTitle, next.trackTitle))
            } else if job(withID: next.id)?.status != .queued {
                runFailed = true
            }
            syncBackgroundProgress()
        }

        let suspendedBySystem = didSuspendCurrentRun
        guard activeRunID == runID else { return }
        didSuspendCurrentRun = false
        activeRunID = nil
        activeJobID = nil

        if !suspendedBySystem {
            backgroundExecutor.endRun(success: !Task.isCancelled && !runFailed && !completedJobsInRun.isEmpty)
            if let last = completedJobsInRun.last {
                await backgroundExecutor.notifyCompletionIfBackgrounded(
                    workTitle: last.workTitle,
                    trackTitle: last.trackTitle,
                    completedCount: completedJobsInRun.count
                )
            }
        }
        processingTask = nil
        startProcessingIfNeeded()
    }

    func syncBackgroundProgress() {
        let currentSummary = AISubtitleSummary(jobs: jobs)
        let title = currentSummary.currentTitle ?? "AI 字幕生成"
        let subtitle = currentSummary.statusLine ?? "正在后台处理…"
        backgroundExecutor.updateProgress(fraction: currentSummary.progress ?? 0, title: title, subtitle: subtitle)
    }

    func processJob(id: UUID) async {
        updateJob(id) {
            if let preferences {
                let provider = activeProviderIDProvider()
                if $0.asrEngine == .cloudAI { $0.multimodalOptions = preferences.multimodalOptions(for: provider) }
                if $0.translationEngine == .cloudAI { $0.translationOptions = preferences.translationOptions(for: provider) }
            }
            $0.refusedIndex = nil
            $0.status = .preparing
            $0.pauseReason = nil
            $0.errorMessage = nil
        }

        guard let initial = job(withID: id) else { return }
        var acknowledgedRequestKey: String?
        defer {
            if let acknowledgedRequestKey {
                BackgroundAIRequestTransport.shared.acknowledgeDelivery(for: acknowledgedRequestKey)
            }
        }
        do {
            try writeQueue()
            try Task.checkCancellation()
            let resolvedURLs = await resolveTrackMediaURLs(for: initial)
            try Task.checkCancellation()
            let result: (lines: [SubtitleLine], degradedCount: Int)

            switch initial.mode {
            case .transcribeAudio where initial.asrEngine == .cloudAI:
                let lines = try await executeCloudTranscription(job: initial, audioURL: resolvedURLs.audioURL)
                result = (lines, 0)

            case .transcribeAudio, .translateExistingSubtitle:
                result = try await executeOfflinePipeline(job: initial, resolvedURLs: resolvedURLs)
            }

            try Task.checkCancellation()
            try await saveCompletedSubtitles(
                for: initial,
                lines: result.lines,
                degradedCount: result.degradedCount,
                resolvedURLs: resolvedURLs
            )
        } catch is CancellationError {
            if !Task.isCancelled, job(withID: id)?.status.isActive == true {
                if isAppBackgroundedProvider() {
                    AISubtitleQueueReducer.suspendJobForSystem(id: id, in: &jobs)
                } else {
                    updateJob(id) {
                        $0.status = .failed
                        $0.stageDetail = nil
                        $0.errorMessage = "任务被意外中断，请重试"
                    }
                }
            }
        } catch {
            let failure = error as? SubtitleRequestFailure
            acknowledgedRequestKey = failure?.key
            guard !Task.isCancelled else { return }
            let error = failure?.cause ?? error
            let transient = AISubtitleNetworkSession.isTransientTransportError(error)
            let disposition = AISubtitleFailureClassifier.classify(
                isCancellation: false,
                isTransientNetworkError: transient,
                isMediaInterruption: (error as? AISubtitleError)?.isMediaInterruption == true,
                isTerminalBusinessError: Self.isTerminalBusinessError(error),
                isAppBackgrounded: isAppBackgroundedProvider(),
                userFacingMessage: error.userFacingMessage
            )
            switch disposition {
            case .suspendForSystem:
                AISubtitleQueueReducer.suspendJobForSystem(id: id, in: &jobs)
                if transient, job(withID: id)?.pauseReason == .systemSuspended,
                   isAudioPlaybackActiveProvider?() == true || backgroundExecutor.hasContinuedTask {
                    persistQueue()
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard !Task.isCancelled, job(withID: id)?.pauseReason == .systemSuspended else { return }
                    resumeSystemSuspended()
                }
            case .fail(let message):
                updateJob(id) {
                    $0.status = .failed
                    $0.stageDetail = nil
                    $0.refusedIndex = (error as? SubtitleRefusal)?.index
                    $0.errorMessage = message
                }
            }
        }
        do {
            try writeQueue()
        } catch {
            noticeMessage = error.localizedDescription
        }
    }

    private static func isTerminalBusinessError(_ error: Error) -> Bool {
        guard let aiError = error as? AISubtitleError else { return false }
        switch aiError {
        case .missingAudioFile,
             .speechUnavailableOnDevice,
             .unsupportedLanguage,
             .audioExtractionFailed,
             .noSpeechDetected,
             .missingExistingSubtitle,
             .existingSubtitleUnreadable,
             .translationLanguagePackMissing,
             .cloudCredentialMissing,
             .cloudInvalidCredential,
             .cloudInsufficientCredit:
            return true
        case .speechAssetDownloadFailed,
             .transcriptionFailed,
             .cloudRateLimited,
             .translationFailed,
             .multimodalChunkFailed,
             .transientNetworkInterrupted:
            return false
        }
    }

    private func executeCloudTranscription(job: AISubtitleJob, audioURL: URL?) async throws -> [SubtitleLine] {
        guard let audioURL else {
            throw AISubtitleError.missingAudioFile
        }
        let id = job.id
        let willTranslate = job.translateToChinese && !job.sourceLanguage.isChinese
        let checkpoint = await storage.loadChunkCheckpoint(for: job.localWorkID, trackKey: job.trackKey)
        try Task.checkCancellation()
        let initialStageDetail = CloudMultimodalSubtitleEngine.scanStageDetail(for: checkpoint)
        updateJob(id) {
            $0.status = .transcribing
            $0.progress = 0.02
            $0.stageDetail = initialStageDetail
        }
        let trackHash = DiagnosticRedactor.shortHash(job.trackTitle)
        if let checkpoint {
            Self.logDebug("云端听译续传（\(trackHash)）：chunk \(checkpoint.completedChunkCount + 1)/\(checkpoint.totalChunkCount)")
        } else {
            Self.logDebug("云端听译开始（\(trackHash)）")
        }
        syncBackgroundProgress()
        let workContext = await library?.subtitleWorkContext(for: job.localWorkID, workTitle: job.workTitle, trackTitle: job.trackTitle) ?? AISubtitleWorkContext(workTitle: job.workTitle, trackTitle: job.trackTitle)
        try Task.checkCancellation()
        let (localWorkID, trackKey) = (job.localWorkID, job.trackKey)
        let completed = checkpoint?.completedChunkCount ?? 0
        let skipNextChunk = resolveSkipFlag(for: id, target: job.skipIndex, completed: completed)
        let shouldSkip: Bool
        switch skipNextChunk {
        case .skip:
            shouldSkip = true
        case .none:
            shouldSkip = false
        case .missingCheckpoint:
            throw AISubtitleError.transcriptionFailed("缺少跳过位置之前的断点，请重试")
        }
        let runID = activeRunID
        let projector = CloudPreviewProjector()
        return try await multimodalEngine.generateSubtitles(
            audioURL: audioURL,
            language: job.sourceLanguage,
            translateToChinese: willTranslate,
            options: job.multimodalOptions,
            context: workContext,
            checkpoint: checkpoint,
            skipNextChunk: shouldSkip,
            onStageDetail: { [weak self] detail in
                guard !Task.isCancelled, let self, self.activeRunID == runID, self.activeJobID == id else { return }
                self.updateJob(id) { current in
                    if current.status == .transcribing || current.status == .translating {
                        current.stageDetail = detail
                    }
                }
                self.syncBackgroundProgress()
            },
            onCheckpoint: { [weak self, storage] updated in
                try await storage.saveChunkCheckpoint(updated, for: localWorkID, trackKey: trackKey)
                Self.logDebug("OpenRouter 听译分片进度：\(updated.completedChunkCount)/\(updated.totalChunkCount)，累计 \(updated.accumulatedLines.count) 条")
                let sequence = await MainActor.run { [weak self] in self?.nextPreviewSequence() ?? 0 }
                let snapshot = await projector.project(checkpoint: updated, job: job, sequence: sequence)
                let stageDetail = "已完成 \(updated.completedChunkCount)/\(updated.totalChunkCount) 片 · 已出 \(snapshot.lines.count) 条"
                await MainActor.run { [weak self] in
                    if shouldSkip, updated.completedChunkCount > completed {
                        self?.updateJob(id) { $0.skipIndex = nil }
                    }
                    self?.publishLivePreview(snapshot, jobID: id, runID: runID, stageDetail: stageDetail)
                }
            },
            onProgress: { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard self?.activeRunID == runID, self?.activeJobID == id else { return }
                    self?.updateJob(id) { current in
                        if current.status == .transcribing || current.status == .translating {
                            current.progress = max(current.progress, min(0.98, fraction))
                        }
                    }
                    self?.syncBackgroundProgress()
                }
            }
        )
    }

    private func executeOfflinePipeline(
        job: AISubtitleJob,
        resolvedURLs: (audioURL: URL?, subtitleURL: URL?)
    ) async throws -> (lines: [SubtitleLine], degradedCount: Int) {
        let sourceLines: [SubtitleLine]
        switch job.mode {
        case .transcribeAudio:
            sourceLines = try await executeAppleSpeechTranscription(job: job, audioURL: resolvedURLs.audioURL)
        case .translateExistingSubtitle:
            sourceLines = try loadExistingSubtitleLines(from: resolvedURLs.subtitleURL)
        }

        try Task.checkCancellation()
        let shouldTranslate = (job.mode == .translateExistingSubtitle)
            || (job.translateToChinese && !job.sourceLanguage.isChinese)
        guard shouldTranslate else {
            return (sourceLines, 0)
        }
        return try await translateSubtitleLines(sourceLines, for: job)
    }

    private func executeAppleSpeechTranscription(job: AISubtitleJob, audioURL: URL?) async throws -> [SubtitleLine] {
        if job.hasIntermediateTranscript,
           let cached = await storage.loadIntermediate(for: job.localWorkID, trackKey: job.trackKey),
           !cached.isEmpty {
            return cached
        }
        guard let audioURL else {
            throw AISubtitleError.missingAudioFile
        }

        let id = job.id
        let localWorkID = job.localWorkID
        let trackKey = job.trackKey
        let runID = activeRunID
        let asrCheckpoint = await storage.loadChunkCheckpoint(for: localWorkID, trackKey: trackKey)
        try Task.checkCancellation()
        updateJob(id) {
            $0.status = .transcribing
            $0.progress = max($0.progress, 0.02)
            $0.stageDetail = nil
        }
        if let asrCheckpoint {
            Self.logDebug("离线语音识别续传（\(DiagnosticRedactor.shortHash(job.trackTitle))）：segment \(asrCheckpoint.completedChunkCount + 1)/\(asrCheckpoint.totalChunkCount)")
        }
        syncBackgroundProgress()
        let weight = job.translateToChinese && !job.sourceLanguage.isChinese ? 0.6 : 0.95
        let projector = OfflinePreviewProjector()
        let lines = try await appleTranscriber.transcribe(
            audioURL: audioURL,
            language: job.sourceLanguage,
            modelID: nil,
            checkpoint: asrCheckpoint,
            onCheckpoint: { [weak self, storage] updated in
                try await storage.saveChunkCheckpoint(updated, for: localWorkID, trackKey: trackKey)
                Self.logDebug("离线识别分段进度：\(updated.completedChunkCount)/\(updated.totalChunkCount)，累计 \(updated.accumulatedLines.count) 条")
                let sequence = await MainActor.run { [weak self] in self?.nextPreviewSequence() ?? 0 }
                let snapshot = await projector.project(checkpoint: updated, job: job, sequence: sequence)
                let stageDetail = "已识别 \(updated.completedChunkCount)/\(updated.totalChunkCount) 段 · 已出 \(snapshot.lines.count) 条"
                await MainActor.run { [weak self] in
                    self?.publishLivePreview(snapshot, jobID: id, runID: runID, stageDetail: stageDetail)
                }
            },
            onProgress: { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard self?.activeRunID == runID, self?.activeJobID == id else { return }
                    self?.updateJob(id) { current in
                        if current.status == .transcribing {
                            current.progress = max(current.progress, fraction * weight)
                        }
                    }
                    self?.syncBackgroundProgress()
                }
            }
        )
        try Task.checkCancellation()
        let previousLines = await projector.currentLines()
        let reconciledLines = previousLines.isEmpty
            ? lines
            : SubtitleLineReconciler.reconcileIDs(previous: previousLines, incoming: lines)
        try await storage.saveIntermediate(lines: reconciledLines, for: localWorkID, trackKey: trackKey)
        await storage.clearChunkCheckpoint(for: localWorkID, trackKey: trackKey)
        try Task.checkCancellation()
        updateJob(id) {
            $0.hasIntermediateTranscript = true
            $0.stageDetail = nil
            $0.progress = weight
        }
        if job.translateToChinese && !job.sourceLanguage.isChinese {
            let transition = AISubtitlePreviewBuilder.fromIntermediateTranscript(
                reconciledLines,
                job: job,
                sequence: nextPreviewSequence(),
                previousLines: previousLines
            )
            publishLivePreview(transition, jobID: id, runID: runID, stageDetail: nil)
        } else {
            syncBackgroundProgress()
        }
        return reconciledLines
    }

    private func loadExistingSubtitleLines(from subtitleURL: URL?) throws -> [SubtitleLine] {
        guard let subtitleURL, FileManager.default.fileExists(atPath: subtitleURL.path) else {
            throw AISubtitleError.missingExistingSubtitle
        }
        let content = try TrackTextDecoder.decode(Data(contentsOf: subtitleURL), maxBytes: 10_000_000)
        let parsed = SubtitleParser.parse(content)
        guard !parsed.isEmpty else {
            throw AISubtitleError.existingSubtitleUnreadable
        }
        return parsed
    }

    private func translateSubtitleLines(
        _ sourceLines: [SubtitleLine],
        for job: AISubtitleJob
    ) async throws -> (lines: [SubtitleLine], degradedCount: Int) {
        let id = job.id
        let localWorkID = job.localWorkID
        let trackKey = job.trackKey
        let startProgress = job.mode == .transcribeAudio ? 0.6 : 0.05
        let translationCheckpoint = await storage.loadTranslationCheckpoint(for: localWorkID, trackKey: trackKey)
        try Task.checkCancellation()
        updateJob(id) {
            $0.status = .translating
            $0.progress = max($0.progress, startProgress)
            $0.stageDetail = nil
        }
        if let translationCheckpoint {
            Self.logDebug("字幕翻译续传（\(DiagnosticRedactor.shortHash(job.trackTitle))）：\(translationCheckpoint.completedCount)/\(translationCheckpoint.totalCount)")
        }
        syncBackgroundProgress()
        let engine: any SubtitleTranslating = job.translationEngine == .cloudAI
            ? cloudTranslator
            : appleTranslator
        let completed = translationCheckpoint?.completedCount ?? 0
        let shouldSkip: Bool
        switch resolveSkipFlag(for: id, target: job.skipIndex, completed: completed) {
        case .skip:
            shouldSkip = true
        case .none:
            shouldSkip = false
        case .missingCheckpoint:
            throw AISubtitleError.transcriptionFailed("缺少跳过位置之前的断点，请重试")
        }
        let runID = activeRunID
        storeTranslationSources(sourceLines, for: id)
        let result = try await engine.translate(
            sourceLines,
            sourceLanguage: job.sourceLanguage,
            options: job.translationOptions,
            checkpoint: translationCheckpoint,
            skipNextUnit: shouldSkip,
            onCheckpoint: { [weak self, storage] updated in
                try await storage.saveTranslationCheckpoint(updated, for: localWorkID, trackKey: trackKey)
                Self.logDebug("字幕翻译进度：\(updated.completedCount)/\(updated.totalCount)")
                let sequence = await MainActor.run { [weak self] in self?.nextPreviewSequence() ?? 0 }
                let snapshot = AISubtitlePreviewBuilder.fromTranslationCheckpoint(
                    updated,
                    sourceLines: sourceLines,
                    job: job,
                    sequence: sequence
                )
                let stageDetail = "已翻译 \(updated.completedCount)/\(updated.totalCount) 句"
                await MainActor.run { [weak self] in
                    if shouldSkip, updated.completedCount > completed {
                        self?.updateJob(id) { $0.skipIndex = nil }
                    }
                    self?.publishLivePreview(snapshot, jobID: id, runID: runID, stageDetail: stageDetail)
                }
            },
            onProgress: { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard self?.activeRunID == runID, self?.activeJobID == id else { return }
                    self?.updateJob(id) { current in
                        if current.status == .translating {
                            let mapped = startProgress + fraction * (0.98 - startProgress)
                            current.progress = max(current.progress, mapped)
                        }
                    }
                    self?.syncBackgroundProgress()
                }
            }
        )
        return (result.lines, result.degradedCount)
    }

    private func saveCompletedSubtitles(
        for job: AISubtitleJob,
        lines: [SubtitleLine],
        degradedCount: Int,
        resolvedURLs: (audioURL: URL?, subtitleURL: URL?)
    ) async throws {
        let origin: AISubtitleVTTOrigin = job.mode == .translateExistingSubtitle ? .translate : .asr
        let isBilingual = lines.contains(where: \.isBilingual)
        let header = AISubtitleVTTHeader(
            bilingual: isBilingual,
            source: origin,
            languageCode: job.sourceLanguage.rawValue,
            degradedCount: degradedCount
        )
        if let siblingURL = Self.targetSiblingSubtitleURL(
            for: job,
            isBilingual: isBilingual,
            resolvedURLs: resolvedURLs
        ) {
            try await storage.save(lines: lines, header: header, to: siblingURL)
        } else {
            let record = AISubtitleTrackRecord(
                trackKey: job.trackKey,
                trackTitle: job.trackTitle,
                fileName: "\(job.trackKey).vtt",
                bilingual: isBilingual,
                source: origin,
                languageCode: job.sourceLanguage.rawValue,
                degradedCueCount: degradedCount,
                updatedAt: Date()
            )
            try await storage.save(lines: lines, header: header, record: record, localWorkID: job.localWorkID)
        }

        try Task.checkCancellation()
        if degradedCount > 0 {
            noticeMessage = "「\(job.trackTitle)」已生成字幕，其中 \(degradedCount) 句因翻译策略限制保留了原文。"
        }
        await loadRecordsIfNeeded(for: job.localWorkID)
        await library?.refreshSubtitleAvailability(for: job.localWorkID, storage: storage)
        try Task.checkCancellation()
        removePreview(for: job.id)
        updateJob(job.id) {
            $0.status = .completed
            $0.progress = 1.0
            $0.stageDetail = nil
            $0.skipIndex = nil
            $0.degradedCueCount = degradedCount
            $0.hasIntermediateTranscript = false
            $0.errorMessage = nil
        }
        try writeQueue()
        await storage.clearIntermediate(for: job.localWorkID, trackKey: job.trackKey)
        revision += 1
        onSubtitleEvent?(.finalized(
            localWorkID: job.localWorkID,
            trackID: job.trackID,
            trackKey: job.trackKey,
            trackTitle: job.trackTitle,
            mediaURLString: job.existingSubtitleURLString ?? job.audioURLString
        ))
    }

    private enum SkipResolution {
        case none
        case skip
        case missingCheckpoint
    }

    private func resolveSkipFlag(for jobID: UUID, target: Int?, completed: Int) -> SkipResolution {
        guard let target else { return .none }
        if completed < target {
            updateJob(jobID) { $0.skipIndex = nil }
            return .missingCheckpoint
        }
        if completed > target {
            updateJob(jobID) { $0.skipIndex = nil }
            return .none
        }
        return .skip
    }

    func job(withID id: UUID) -> AISubtitleJob? {
        jobs.first { $0.id == id }
    }

    func updateJob(_ id: UUID, mutate: (inout AISubtitleJob) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        mutate(&jobs[index])
    }
}
