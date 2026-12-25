import Foundation
import WisimiCore

actor CloudPreviewProjector {
    private var splitCache = AISubtitleSplitCache()

    func project(
        checkpoint: AISubtitleChunkCheckpoint,
        job: AISubtitleJob,
        sequence: UInt64
    ) -> AISubtitlePreviewSnapshot {
        let (snapshot, nextCache) = AISubtitlePreviewBuilder.fromCloudChunkCheckpoint(
            checkpoint,
            job: job,
            sequence: sequence,
            splitCache: splitCache
        )
        splitCache = nextCache
        return snapshot
    }
}

actor OfflinePreviewProjector {
    private var previousLines: [SubtitleLine] = []

    func project(
        checkpoint: AISubtitleChunkCheckpoint,
        job: AISubtitleJob,
        sequence: UInt64
    ) -> AISubtitlePreviewSnapshot {
        let snapshot = AISubtitlePreviewBuilder.fromOfflineASRCheckpoint(
            checkpoint,
            job: job,
            sequence: sequence,
            previousLines: previousLines
        )
        previousLines = snapshot.lines
        return snapshot
    }

    func currentLines() -> [SubtitleLine] {
        previousLines
    }
}

extension AISubtitleStore {
    struct PreviewCacheEntry {
        var snapshot: AISubtitlePreviewSnapshot
        var translationSourceLines: [SubtitleLine]?
    }

    static let maxCachedPreviewTracks = 2

    func matchingUnfinishedJob(localWorkID: UUID, track: TrackNode) -> AISubtitleJob? {
        let key = AISubtitleKey.trackKey(for: track)
        if let exact = jobs.first(where: {
            $0.localWorkID == localWorkID && $0.trackKey == key && !$0.status.isFinished
        }) {
            return exact
        }
        return jobs.first { job in
            job.localWorkID == localWorkID
                && !job.status.isFinished
                && job.mode == .translateExistingSubtitle
                && AISubtitleTrackMatcher.matches(
                    subtitleTitle: job.trackTitle,
                    subtitleURL: job.existingSubtitleURL ?? job.audioURL,
                    audioTitle: track.title,
                    audioURL: track.playbackURL
                )
        }
    }

    func cachedPreview(localWorkID: UUID, track: TrackNode) -> AISubtitlePreviewSnapshot? {
        guard let job = matchingUnfinishedJob(localWorkID: localWorkID, track: track) else { return nil }
        return livePreviewEntries[job.id]?.snapshot
    }

    func loadPreviewIfAvailable(localWorkID: UUID, track: TrackNode) async -> AISubtitlePreviewSnapshot? {
        guard let job = matchingUnfinishedJob(localWorkID: localWorkID, track: track) else { return nil }
        if let cached = livePreviewEntries[job.id]?.snapshot {
            touchPreviewLRU(job.id)
            return cached
        }

        let jobID = job.id
        let sequence = nextPreviewSequence()
        let hydrated = await hydratePreviewFromCheckpoints(for: job, sequence: sequence)
        guard let hydrated, !hydrated.lines.isEmpty else { return nil }
        guard let current = self.job(withID: jobID), !current.status.isFinished else { return nil }

        if let newer = livePreviewEntries[jobID]?.snapshot, newer.sequence > hydrated.sequence {
            return newer
        }
        storePreviewEntry(
            PreviewCacheEntry(snapshot: hydrated, translationSourceLines: livePreviewEntries[jobID]?.translationSourceLines),
            for: jobID
        )
        return hydrated
    }

    func nextPreviewSequence() -> UInt64 {
        previewSequence &+= 1
        return previewSequence
    }

    func publishLivePreview(
        _ snapshot: AISubtitlePreviewSnapshot,
        jobID: UUID,
        runID: UUID?,
        stageDetail: String?
    ) {
        guard !Task.isCancelled,
              activeRunID == runID,
              activeJobID == jobID,
              job(withID: jobID)?.status.isActive == true else {
            return
        }
        if let existing = livePreviewEntries[jobID]?.snapshot, existing.sequence > snapshot.sequence {
            return
        }
        if let stageDetail {
            updateJob(jobID) { current in
                if current.status == .transcribing || current.status == .translating {
                    current.stageDetail = stageDetail
                }
            }
        }
        let existingSources = livePreviewEntries[jobID]?.translationSourceLines
        storePreviewEntry(
            PreviewCacheEntry(snapshot: snapshot, translationSourceLines: existingSources),
            for: jobID
        )
        syncBackgroundProgress()
        onSubtitleEvent?(.incremental(snapshot))
    }

    func storeTranslationSources(_ lines: [SubtitleLine], for jobID: UUID) {
        if var entry = livePreviewEntries[jobID] {
            entry.translationSourceLines = lines
            livePreviewEntries[jobID] = entry
        } else {
            pendingTranslationSources[jobID] = lines
        }
    }

    func removePreview(for jobID: UUID) {
        livePreviewEntries.removeValue(forKey: jobID)
        pendingTranslationSources.removeValue(forKey: jobID)
        livePreviewOrder.removeAll { $0 == jobID }
    }

    private func storePreviewEntry(_ entry: PreviewCacheEntry, for jobID: UUID) {
        var updated = entry
        if updated.translationSourceLines == nil, let pending = pendingTranslationSources.removeValue(forKey: jobID) {
            updated.translationSourceLines = pending
        }
        livePreviewEntries[jobID] = updated
        touchPreviewLRU(jobID)
        evictOverflowPreviews()
    }

    private func touchPreviewLRU(_ jobID: UUID) {
        livePreviewOrder.removeAll { $0 == jobID }
        livePreviewOrder.append(jobID)
    }

    private func evictOverflowPreviews() {
        while livePreviewOrder.count > Self.maxCachedPreviewTracks {
            guard let evictIndex = livePreviewOrder.firstIndex(where: { $0 != activeJobID }) else { break }
            let evictedID = livePreviewOrder.remove(at: evictIndex)
            livePreviewEntries.removeValue(forKey: evictedID)
        }
    }

    private func hydratePreviewFromCheckpoints(
        for job: AISubtitleJob,
        sequence: UInt64
    ) async -> AISubtitlePreviewSnapshot? {
        let localWorkID = job.localWorkID
        let trackKey = job.trackKey

        if let translationCheckpoint = await storage.loadTranslationCheckpoint(for: localWorkID, trackKey: trackKey) {
            let sourceLines = await resolveTranslationSourceLinesForHydration(for: job)
            guard !sourceLines.isEmpty else { return nil }
            return AISubtitlePreviewBuilder.fromTranslationCheckpoint(
                translationCheckpoint,
                sourceLines: sourceLines,
                job: job,
                sequence: sequence
            )
        }

        if job.hasIntermediateTranscript,
           let intermediate = await storage.loadIntermediate(for: localWorkID, trackKey: trackKey),
           !intermediate.isEmpty {
            return AISubtitlePreviewBuilder.fromIntermediateTranscript(
                intermediate,
                job: job,
                sequence: sequence
            )
        }

        if let chunkCheckpoint = await storage.loadChunkCheckpoint(for: localWorkID, trackKey: trackKey) {
            if job.asrEngine == .cloudAI {
                return AISubtitlePreviewBuilder.fromCloudChunkCheckpoint(
                    chunkCheckpoint,
                    job: job,
                    sequence: sequence
                ).snapshot
            }
            return AISubtitlePreviewBuilder.fromOfflineASRCheckpoint(
                chunkCheckpoint,
                job: job,
                sequence: sequence
            )
        }
        return nil
    }

    private func resolveTranslationSourceLinesForHydration(for job: AISubtitleJob) async -> [SubtitleLine] {
        if let cached = livePreviewEntries[job.id]?.translationSourceLines ?? pendingTranslationSources[job.id],
           !cached.isEmpty {
            return cached
        }
        if let intermediate = await storage.loadIntermediate(for: job.localWorkID, trackKey: job.trackKey),
           !intermediate.isEmpty {
            return intermediate
        }
        let resolvedURLs = await resolveTrackMediaURLs(for: job)
        guard let subtitleURL = resolvedURLs.subtitleURL,
              FileManager.default.fileExists(atPath: subtitleURL.path) else {
            return []
        }
        do {
            let data = try Data(contentsOf: subtitleURL)
            let text = try TrackTextDecoder.decode(data, maxBytes: 10_000_000)
            return SubtitleParser.parse(text)
        } catch {
            Self.logDebug("字幕预览水合读取原字幕失败：\(error.localizedDescription)")
            return []
        }
    }

    func jobsConflict(existing: AISubtitleJob, incomingItem: AISubtitleRequestItem) -> Bool {
        let incomingTrack = incomingItem.track
        let incomingMode = incomingItem.mode
        let incomingKey = AISubtitleKey.trackKey(for: incomingTrack)
        if existing.trackKey == incomingKey { return true }

        let existingSubURL = existing.existingSubtitleURL ?? (existing.mode == .translateExistingSubtitle ? existing.audioURL : nil)
        let incomingSubURL = incomingItem.existingSubtitleURL ?? (incomingTrack.isSubtitle ? incomingTrack.downloadSourceURL : nil)
        if existing.mode == .translateExistingSubtitle, incomingMode == .translateExistingSubtitle {
            if let lhs = existingSubURL?.standardizedFileURL,
               let rhs = incomingSubURL?.standardizedFileURL,
               lhs == rhs {
                return true
            }
            if AISubtitleTrackMatcher.matches(
                subtitleTitle: existing.trackTitle,
                subtitleURL: existingSubURL,
                audioTitle: incomingTrack.title,
                audioURL: incomingTrack.playbackURL
            ) || AISubtitleTrackMatcher.matches(
                subtitleTitle: incomingTrack.title,
                subtitleURL: incomingSubURL,
                audioTitle: existing.trackTitle,
                audioURL: existing.audioURL
            ) {
                return true
            }
        }
        if existing.mode == .translateExistingSubtitle,
           incomingMode == .transcribeAudio,
           AISubtitleTrackMatcher.matches(
               subtitleTitle: existing.trackTitle,
               subtitleURL: existingSubURL,
               audioTitle: incomingTrack.title,
               audioURL: incomingTrack.playbackURL
           ) {
            return true
        }
        if incomingMode == .translateExistingSubtitle,
           existing.mode == .transcribeAudio,
           AISubtitleTrackMatcher.matches(
               subtitleTitle: incomingTrack.title,
               subtitleURL: incomingSubURL,
               audioTitle: existing.trackTitle,
               audioURL: existing.audioURL
           ) {
            return true
        }
        return false
    }

    static func targetSiblingSubtitleURL(
        for job: AISubtitleJob,
        isBilingual: Bool,
        resolvedURLs: (audioURL: URL?, subtitleURL: URL?)
    ) -> URL? {
        switch job.mode {
        case .translateExistingSubtitle:
            guard let sourceURL = resolvedURLs.subtitleURL ?? job.existingSubtitleURL,
                  sourceURL.isFileURL else {
                return nil
            }
            let fileName = SubtitleFileNaming.translatedAIFileName(fromSubtitleFileName: sourceURL.lastPathComponent)
            return sourceURL.deletingLastPathComponent().appendingPathComponent(fileName)
        case .transcribeAudio:
            guard let audioURL = resolvedURLs.audioURL ?? job.audioURL,
                  audioURL.isFileURL else {
                return nil
            }
            let fileName = SubtitleFileNaming.aiSubtitleFileName(
                forAudioFileName: audioURL.lastPathComponent,
                bilingual: isBilingual,
                sourceLanguage: job.sourceLanguage
            )
            return audioURL.deletingLastPathComponent().appendingPathComponent(fileName)
        }
    }

    func resolveTrackMediaURLs(for job: AISubtitleJob) async -> (audioURL: URL?, subtitleURL: URL?) {
        let files = FileManager.default
        var resolvedAudio: URL?
        if let url = job.audioURL, !url.isFileURL || files.fileExists(atPath: url.path) {
            resolvedAudio = url
        }
        var resolvedSubtitle: URL?
        if let url = job.existingSubtitleURL, !url.isFileURL || files.fileExists(atPath: url.path) {
            resolvedSubtitle = url
        }

        let needsAudio = resolvedAudio == nil
        let needsSubtitle = job.mode == .translateExistingSubtitle && resolvedSubtitle == nil
        if needsAudio || needsSubtitle, let library {
            do {
                let work = try await library.loadWork(job.localWorkID)
                if let match = Self.findMatchingTrack(in: work.tracks, trackID: job.trackID, trackKey: job.trackKey) {
                    if match.track.isSubtitle {
                        if resolvedSubtitle == nil,
                           let url = match.track.downloadSourceURL,
                           !url.isFileURL || files.fileExists(atPath: url.path) {
                            resolvedSubtitle = url
                        }
                    } else {
                        if resolvedAudio == nil, let url = match.track.playbackURL, !url.isFileURL || files.fileExists(atPath: url.path) {
                            resolvedAudio = url
                        }
                        if resolvedSubtitle == nil,
                           let url = match.siblings.matchingSubtitle(for: match.track)?.downloadSourceURL,
                           !url.isFileURL || files.fileExists(atPath: url.path) {
                            resolvedSubtitle = url
                        }
                    }
                }
            } catch {
                Self.logDebug("解析字幕媒体路径时加载本地作品失败：\(error.localizedDescription)")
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

    static func findMatchingTrack(
        in nodes: [TrackNode],
        trackID: String,
        trackKey: String
    ) -> (track: TrackNode, siblings: [TrackNode])? {
        for node in nodes {
            if let children = node.children {
                if let found = findMatchingTrack(in: children, trackID: trackID, trackKey: trackKey) {
                    return found
                }
            } else if (node.isPlayable || node.isSubtitle) && (node.id == trackID || AISubtitleKey.trackKey(for: node) == trackKey) {
                return (node, nodes)
            }
        }
        return nil
    }

    static func reanchorSandboxFileURL(_ staleURL: URL?, filesRoot: URL) -> URL? {
        guard let staleURL, staleURL.isFileURL else { return nil }
        let path = staleURL.path
        guard let range = path.range(of: "/files/") else { return nil }
        let relative = String(path[range.upperBound...])
        let candidate = filesRoot.appendingPathComponent(relative)
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }
}
