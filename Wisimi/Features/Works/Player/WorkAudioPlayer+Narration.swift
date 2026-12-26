import AVFoundation
import Combine
import Foundation
import WisimiCore

enum NarrationState: Equatable {
    case off
    case enabled
    case preparing
    case failed(String)
}

extension WorkAudioPlayer {
    struct NarrationSkipInputKey: Equatable {
        let localWorkID: UUID?
        let trackID: String
        let source: SubtitleSourceKind
        let subtitleRevision: UInt64
        let modelID: String
    }

    func observePlayerAndSettings() {
        playerStatusCancellable = player.publisher(for: \.timeControlStatus)
            .sink { [weak self] _ in
                guard let self else { return }
                Task { @MainActor in self.syncProgress() }
            }
        narrationSettingsObserverID = narrationSettings.addChangeObserver { [weak self] change in
            guard let self else { return }
            switch change {
            case .volume(let volume):
                self.narrationPlayer.volume = Float(volume)
            case .isEnabled(let isEnabled):
                self.setIsNarrationEnabledValue(isEnabled)
                if isEnabled {
                    self.setNarrationState(.enabled)
                    self.syncNarration()
                    self.prefetchUpcomingNarration()
                } else {
                    self.cancelInFlightNarrationSkipIfNeeded()
                    self.stopNarration(clearLast: true)
                    self.cancelPrefetchTasks()
                    self.synthesis.reset()
                    self.setNarrationState(.off)
                }
            case .isAIFilterEnabled(let enabled):
                self.handleNarrationAIFilterChanged(enabled)
            case .configuration:
                self.reloadNarrationConfiguration()
            }
        }
    }

    func setNarrationEnabled(_ enabled: Bool) {
        narrationSettings.isEnabled = enabled
    }

    func toggleNarration() {
        narrationSettings.isEnabled.toggle()
    }

    func isSubtitleAwaitingTranslation(_ subtitle: SubtitleLine) -> Bool {
        isDisplayingActivePreview
            && activeSubtitlePreview?.isLineAwaitingTranslation(subtitle) == true
    }

    func isSubtitleSkippedByAIFilter(at index: Int) -> Bool {
        narrationSettings.isAIFilterEnabled
            && !isDisplayingActivePreview
            && narrationSkipFingerprint != nil
            && narrationSkippedIndices.contains(index)
    }

    func resetNarrationSkipState() {
        narrationSkipTask?.cancel()
        narrationSkipTask = nil
        narrationSkipGeneration &+= 1
        narrationSkipInputKey = nil
        narrationSkipFingerprint = nil
        narrationSkippedIndices = []
    }

    private func cancelInFlightNarrationSkipIfNeeded() {
        guard narrationSkipTask != nil else { return }
        narrationSkipTask?.cancel()
        narrationSkipTask = nil
        narrationSkipGeneration &+= 1
        narrationSkipInputKey = nil
    }

    func handleNarrationAIFilterChanged(_ enabled: Bool) {
        if enabled {
            scheduleNarrationSkipIfNeeded()
        } else {
            resetNarrationSkipState()
            syncNarration()
            prefetchUpcomingNarration()
        }
    }

    func loadCachedNarrationSkipIfAvailable() async {
        guard narrationSettings.isAIFilterEnabled,
              !isDisplayingActivePreview,
              !subtitles.isEmpty,
              let track = currentTrack else { return }
        let modelID = narrationSkipModelProvider()
        let localWorkID = workReference?.localID
        let expectedRevision = subtitleRevision
        let inputKey = NarrationSkipInputKey(
            localWorkID: localWorkID,
            trackID: track.id,
            source: activeSubtitleSource,
            subtitleRevision: expectedRevision,
            modelID: modelID
        )
        let narrationLines = NarrationSkipFingerprint.narrationLines(for: subtitles)
        let fingerprint = NarrationSkipFingerprint.compute(
            narrationLines: narrationLines,
            modelID: modelID
        )
        let cached = await narrationSkipStore.cachedMap(
            fingerprint: fingerprint,
            localWorkID: localWorkID,
            modelID: modelID
        )
        guard !Task.isCancelled,
              let cached,
              narrationSettings.isAIFilterEnabled,
              !isDisplayingActivePreview,
              currentTrack?.id == track.id,
              subtitleRevision == expectedRevision else { return }
        narrationSkipInputKey = inputKey
        narrationSkipFingerprint = fingerprint
        narrationSkippedIndices = cached.skippedIndices
    }

    func scheduleNarrationSkipIfNeeded() {
        guard narrationSettings.isEnabled,
              narrationSettings.isAIFilterEnabled,
              !isDisplayingActivePreview,
              !subtitles.isEmpty,
              let currentTrack else { return }

        let modelID = narrationSkipModelProvider()
        let localWorkID = workReference?.localID
        let inputKey = NarrationSkipInputKey(
            localWorkID: localWorkID,
            trackID: currentTrack.id,
            source: activeSubtitleSource,
            subtitleRevision: subtitleRevision,
            modelID: modelID
        )
        guard narrationSkipInputKey != inputKey else { return }

        let narrationLines = NarrationSkipFingerprint.narrationLines(for: subtitles)
        let fingerprint = NarrationSkipFingerprint.compute(
            narrationLines: narrationLines,
            modelID: modelID
        )
        narrationSkipInputKey = inputKey
        if narrationSkipFingerprint != fingerprint {
            narrationSkipFingerprint = fingerprint
            narrationSkippedIndices = []
        }
        narrationSkipTask?.cancel()
        narrationSkipGeneration &+= 1
        let expectedGeneration = narrationSkipGeneration
        let prioritizedLineIndex = currentSubtitleIndex
        let store = narrationSkipStore

        narrationSkipTask = Task { [weak self] in
            _ = await store.classify(
                narrationLines: narrationLines,
                fingerprint: fingerprint,
                localWorkID: localWorkID,
                modelID: modelID,
                prioritizedLineIndex: prioritizedLineIndex
            ) { [weak self] updatedSkipped in
                guard let self,
                      !Task.isCancelled,
                      self.narrationSkipGeneration == expectedGeneration,
                      self.narrationSkipFingerprint == fingerprint,
                      self.narrationSettings.isEnabled,
                      self.narrationSettings.isAIFilterEnabled,
                      !self.isDisplayingActivePreview else { return }
                self.narrationSkippedIndices = updatedSkipped
                self.reconcilePrefetchTasks()
                if let idx = self.currentSubtitleIndex, updatedSkipped.contains(idx) {
                    self.syncNarration()
                }
            }
            guard let self, self.narrationSkipGeneration == expectedGeneration else { return }
            self.narrationSkipTask = nil
        }
    }

    func syncNarration() {
        guard narrationSettings.isEnabled, playbackState == .playing, let currentTrack else {
            stopNarration(clearLast: false)
            return
        }
        if !isDisplayingActivePreview {
            scheduleNarrationSkipIfNeeded()
        }
        guard let currentSubtitleIndex, subtitles.indices.contains(currentSubtitleIndex) else {
            if lastNarrationID != nil,
               let window = lastNarrationWindow,
               window.contains(position) {
                return
            }
            stopNarration(clearLast: true)
            setNarrationState(.enabled)
            return
        }

        let subtitle = subtitles[currentSubtitleIndex]
        if isSubtitleAwaitingTranslation(subtitle) {
            stopNarration(clearLast: true)
            setNarrationState(.enabled)
            return
        }
        if isSubtitleSkippedByAIFilter(at: currentSubtitleIndex) {
            let skipKey = "\(currentTrack.id)|\(subtitle.id)|aiSkip"
            if lastSkippedNarrationKey != skipKey {
                lastSkippedNarrationKey = skipKey
                DiagnosticLogService.shared.record(
                    level: .debug,
                    category: "TTSNarration",
                    message: "skipByAIFilter index=\(currentSubtitleIndex)"
                )
            }
            stopNarration(clearLast: true)
            setNarrationState(.enabled)
            return
        }
        let text = subtitle.narrationText
        guard !text.isEmpty else {
            let skipKey = "\(currentTrack.id)|\(subtitle.id)"
            if lastSkippedNarrationKey != skipKey {
                lastSkippedNarrationKey = skipKey
                let hasTranslation = subtitle.translatedText?.isEmpty == false
                let rawText = (hasTranslation ? subtitle.translatedText : nil) ?? subtitle.originalText
                if !rawText.isEmpty {
                    DiagnosticLogService.shared.record(
                        level: .debug,
                        category: "TTSNarration",
                        message: "skipEmptyAfterClean rawChars=\(rawText.count) hasTranslation=\(hasTranslation)"
                    )
                }
            }
            stopNarration(clearLast: true)
            setNarrationState(.enabled)
            return
        }
        lastSkippedNarrationKey = nil

        let synthesisRequest = narrationSettings.synthesisRequest(text: text)
        let narrationID = "\(currentTrack.id)|\(subtitle.id.uuidString)|\(TTSCache.fingerprint(for: synthesisRequest))"
        guard lastNarrationID != narrationID else { return }
        let cutoff = narrationCutoff(forSubtitleAt: currentSubtitleIndex)
        lastNarrationID = narrationID
        lastNarrationWindow = subtitle.start ..< max(subtitle.start, cutoff)
        stopNarration(clearLast: false)
        let cached = synthesis.cachedAudio(for: synthesisRequest)
        setNarrationState(cached != nil ? .enabled : .preparing)
        narrationTask = Task { [weak self] in
            guard let self else { return }
            do {
                let audio = try await self.synthesis.audio(for: synthesisRequest)
                guard !Task.isCancelled else { return }
                let effectiveCutoff = self.lastNarrationWindow?.upperBound ?? cutoff
                guard self.narrationSettings.isEnabled,
                      self.playbackState == .playing,
                      self.lastNarrationID == narrationID,
                      self.position < effectiveCutoff else { return }
                self.setNarrationState(.enabled)
                if self.narrationSettings.runtimeNotice != nil {
                    self.narrationSettings.runtimeNotice = nil
                }
                let item = AVPlayerItem(url: audio.url)
                self.narrationPlayer.replaceCurrentItem(with: item)
                self.narrationPlayer.volume = Float(self.narrationSettings.volume)
                self.narrationPlayer.play()
                self.scheduleNarrationCutoff(at: effectiveCutoff, narrationID: narrationID)
            } catch {
                guard !Task.isCancelled else { return }
                guard self.currentNarrationID() == narrationID else { return }
                self.setNarrationState(.failed(error.localizedDescription))
                self.narrationSettings.runtimeNotice = "旁白生成失败：\(error.localizedDescription)"
            }
        }
    }

    func stopNarration(clearLast: Bool) {
        narrationTask?.cancel()
        narrationTask = nil
        narrationCutoffGeneration &+= 1
        narrationCutoffTask?.cancel()
        narrationCutoffTask = nil
        narrationPlayer.pause()
        narrationPlayer.replaceCurrentItem(with: nil)
        if clearLast {
            lastNarrationID = nil
            lastNarrationWindow = nil
        }
    }

    func prefetchUpcomingNarration() {
        guard narrationSettings.isEnabled, playbackState == .playing, let currentSubtitleIndex else { return }
        let indices = Self.prefetchIndices(after: currentSubtitleIndex, subtitleCount: subtitles.count)
        for index in indices {
            prefetchNarration(at: index)
        }
    }

    func prefetchNarration(at index: Int) {
        guard subtitles.indices.contains(index) else { return }
        guard !isSubtitleSkippedByAIFilter(at: index) else { return }
        let subtitle = subtitles[index]
        guard !isSubtitleAwaitingTranslation(subtitle) else { return }
        let text = subtitle.narrationText
        guard !text.isEmpty else { return }

        let synthesisRequest = narrationSettings.synthesisRequest(text: text)
        let fingerprint = TTSCache.fingerprint(for: synthesisRequest)
        if synthesis.cachedAudio(for: synthesisRequest) != nil {
            return
        }
        let key = PrefetchKey(subtitleID: subtitle.id, fingerprint: fingerprint)
        guard prefetchTasks[key] == nil, !failedPrefetchKeys.contains(key) else { return }

        let expectedGeneration = prefetchGeneration
        prefetchTasks[key] = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.prefetchGeneration == expectedGeneration {
                    self.prefetchTasks.removeValue(forKey: key)
                }
            }
            do {
                _ = try await self.synthesis.audio(for: synthesisRequest)
            } catch {
                if !Task.isCancelled, self.prefetchGeneration == expectedGeneration {
                    self.failedPrefetchKeys.insert(key)
                }
                // Current playback will surface a remembered failure, without hot-loop retries.
            }
        }
    }

    func reconcilePrefetchTasks() {
        guard !prefetchTasks.isEmpty || !failedPrefetchKeys.isEmpty else { return }
        var trackedIDs = Set(prefetchTasks.keys.map(\.subtitleID))
        trackedIDs.formUnion(failedPrefetchKeys.map(\.subtitleID))

        var validKeys = Set<PrefetchKey>()
        validKeys.reserveCapacity(trackedIDs.count)
        for (index, subtitle) in subtitles.enumerated()
            where trackedIDs.contains(subtitle.id)
            && !isSubtitleAwaitingTranslation(subtitle)
            && !isSubtitleSkippedByAIFilter(at: index) {
            let text = subtitle.narrationText
            guard !text.isEmpty else { continue }
            let request = narrationSettings.synthesisRequest(text: text)
            validKeys.insert(PrefetchKey(subtitleID: subtitle.id, fingerprint: TTSCache.fingerprint(for: request)))
        }

        for (key, task) in prefetchTasks where !validKeys.contains(key) {
            task.cancel()
            prefetchTasks.removeValue(forKey: key)
        }
        failedPrefetchKeys.formIntersection(validKeys)
    }

    func cancelPrefetchTasks() {
        prefetchGeneration &+= 1
        for task in prefetchTasks.values {
            task.cancel()
        }
        prefetchTasks = [:]
        failedPrefetchKeys = []
        synthesis.cancelPending()
    }

    func scheduleNarrationCutoff(at cutoff: TimeInterval, narrationID: String) {
        narrationCutoffGeneration &+= 1
        let expectedGeneration = narrationCutoffGeneration
        narrationCutoffTask?.cancel()
        let delay = max(0, cutoff - position)
        narrationCutoffTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard !Task.isCancelled,
                      let self,
                      self.narrationCutoffGeneration == expectedGeneration,
                      self.lastNarrationID == narrationID || self.currentNarrationID() == narrationID else { return }
                self.stopNarration(clearLast: false)
            }
        }
    }

    func narrationCutoff(forSubtitleAt index: Int) -> TimeInterval {
        PlayerTimelineIndex.narrationCutoff(forSubtitleAt: index, in: subtitles, trackDuration: duration)
    }

    func currentNarrationID() -> String? {
        guard let currentTrack,
              let currentSubtitleIndex,
              subtitles.indices.contains(currentSubtitleIndex) else { return nil }
        guard !isSubtitleSkippedByAIFilter(at: currentSubtitleIndex) else { return nil }
        let subtitle = subtitles[currentSubtitleIndex]
        guard !isSubtitleAwaitingTranslation(subtitle) else { return nil }
        let text = subtitle.narrationText
        guard !text.isEmpty else { return nil }
        let request = narrationSettings.synthesisRequest(text: text)
        return "\(currentTrack.id)|\(subtitle.id.uuidString)|\(TTSCache.fingerprint(for: request))"
    }

    func reloadNarrationConfiguration() {
        resetNarrationSkipState()
        stopNarration(clearLast: true)
        cancelPrefetchTasks()
        synthesis.reset()
        setNarrationState(narrationSettings.isEnabled ? .enabled : .off)
        syncNarration()
        prefetchUpcomingNarration()
    }

    func resetNarrationSession() {
        synthesis.reset()
    }

    func retryNarration() {
        narrationSettings.runtimeNotice = nil
        reloadNarrationConfiguration()
    }
}
