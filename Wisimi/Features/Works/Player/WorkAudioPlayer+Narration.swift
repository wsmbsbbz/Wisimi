import AVFoundation
import Foundation
import WisimiCore

enum NarrationState: Equatable {
    case off
    case enabled
    case preparing
    case fallback
    case failed(String)
}

extension WorkAudioPlayer {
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

    func syncNarration() {
        guard narrationSettings.isEnabled, playbackState == .playing, let currentTrack else {
            stopNarration(clearLast: false)
            return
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
        let cached = synthesis.cachedAudio(for: synthesisRequest, hasCredential: narrationSettings.isPaidTTSAvailable)
        setNarrationState(cached != nil ? .enabled : .preparing)
        narrationTask = Task { [weak self] in
            guard let self else { return }
            do {
                let audio = try await self.synthesizeWithFallback(synthesisRequest)
                guard !Task.isCancelled else { return }
                let effectiveCutoff = self.lastNarrationWindow?.upperBound ?? cutoff
                guard self.narrationSettings.isEnabled,
                      self.playbackState == .playing,
                      self.lastNarrationID == narrationID,
                      self.position < effectiveCutoff else { return }
                self.setNarrationState(audio.isFallback ? .fallback : .enabled)
                if let notice = audio.notice { self.narrationSettings.runtimeNotice = notice }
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
        let subtitle = subtitles[index]
        guard !isSubtitleAwaitingTranslation(subtitle) else { return }
        let text = subtitle.narrationText
        guard !text.isEmpty else { return }

        let synthesisRequest = narrationSettings.synthesisRequest(text: text)
        let fingerprint = TTSCache.fingerprint(for: synthesisRequest)
        if synthesis.cachedAudio(for: synthesisRequest, hasCredential: narrationSettings.isPaidTTSAvailable) != nil {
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
                _ = try await self.synthesizeWithFallback(synthesisRequest)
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
        for subtitle in subtitles where trackedIDs.contains(subtitle.id) && !isSubtitleAwaitingTranslation(subtitle) {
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
        narrationCutoffTask?.cancel()
        let delay = max(0, cutoff - position)
        narrationCutoffTask = Task {
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            await MainActor.run {
                guard self.lastNarrationID == narrationID || self.currentNarrationID() == narrationID else { return }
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
        let subtitle = subtitles[currentSubtitleIndex]
        guard !isSubtitleAwaitingTranslation(subtitle) else { return nil }
        let text = subtitle.narrationText
        guard !text.isEmpty else { return nil }
        let request = narrationSettings.synthesisRequest(text: text)
        return "\(currentTrack.id)|\(subtitle.id.uuidString)|\(TTSCache.fingerprint(for: request))"
    }

    func reloadNarrationConfiguration() {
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

    func synthesizeWithFallback(_ request: TTSSynthesisRequest) async throws -> TTSCoordinator.Audio {
        let credential = request.model == .edge ? nil : try narrationSettings.paidTTSToken()
        return try await synthesis.audio(for: request, credential: credential)
    }
}
