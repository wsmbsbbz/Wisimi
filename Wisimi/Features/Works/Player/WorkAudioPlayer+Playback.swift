import AVFoundation
import Combine
import Foundation
import WisimiCore

extension WorkAudioPlayer {
    func seek(to seconds: TimeInterval) {
        let target = PlayerTimelineIndex.clampedSeekTarget(seconds, duration: duration)
        seekPlayer(to: target)
        updatePlaybackProgress(position: target)
        updateSubtitle()
        stopNarration(clearLast: true)
        cancelPrefetchTasks()
        syncNarration()
        updateNowPlaying()
        savePlayback(force: true)
    }

    func seek(to subtitle: SubtitleLine) {
        seek(to: subtitle.start)
    }

    func seekPlayer(to seconds: TimeInterval) {
        activeSeekID &+= 1
        let seekID = activeSeekID
        guard player.currentItem != nil, seconds.isFinite else {
            isSeekingPlayer = false
            return
        }
        isSeekingPlayer = true
        player.seek(
            to: CMTime(seconds: seconds, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.activeSeekID == seekID else { return }
                self.isSeekingPlayer = false
            }
        }
    }

    func loadCurrent(
        siblings: [TrackNode],
        autoPlay: Bool,
        resumePosition: TimeInterval = 0,
        reuseActiveAudioSession: Bool = false
    ) {
        loadTask?.cancel()
        durationLoadTask?.cancel()
        guard let track = currentTrack,
              let url = track.playbackURL else { return }

        cancelStallRecovery()
        appBackgroundedRecoveryAttempt = 0
        if autoPlay {
            beginPlaybackKeepAlive(reason: reuseActiveAudioSession ? "trackAdvance" : "loadTrack")
        }
        removeItemObservers()
        setPlaybackError(nil)
        activeSeekID &+= 1
        isSeekingPlayer = false

        let item = makePlayerItem(url)
        player.replaceCurrentItem(with: item)
        stopNarration(clearLast: true)
        cancelPrefetchTasks()
        resetNarrationSession()
        setNarrationState(narrationSettings.isEnabled ? .enabled : .off)

        let clampedResume = PlayerTimelineIndex.clampedResumePosition(resumePosition, trackDuration: track.duration)
        updatePlaybackProgress(
            position: clampedResume,
            duration: track.duration ?? 0,
            state: autoPlay ? .preparing : .paused
        )
        if url.isFileURL, duration == 0 {
            // A restored item stays paused, so its playback clock may never publish a tick.
            durationLoadTask = Task { [weak self] in
                guard let seconds = try? await item.asset.load(.duration).seconds,
                      seconds.isFinite, seconds > 0, !Task.isCancelled,
                      let self, self.player.currentItem === item, self.duration == 0 else { return }
                self.updatePlaybackProgress(duration: seconds)
                self.updateNowPlaying()
            }
        }

        setCurrentSubtitleIndex(nil)
        setSubtitleState(lines: [], sources: [], active: .original, preview: nil)
        subtitleController.reset()
        subtitleLoadGeneration &+= 1
        let expectedGeneration = subtitleLoadGeneration
        if position > 0 {
            seekPlayer(to: position)
        }
        savePlayback(force: true)
        observeItemLifecycle(item)

        let localWorkID = workReference?.localID
        loadTask = Task {
            let lines = await subtitleController.load(track: track, siblings: siblings, localWorkID: localWorkID)
            guard !Task.isCancelled,
                  self.subtitleLoadGeneration == expectedGeneration,
                  self.currentTrack?.id == track.id else { return }
            self.setSubtitleState(
                lines: lines,
                sources: self.subtitleController.availableSources,
                active: self.subtitleController.activeSource,
                preview: self.subtitleController.previewSnapshot,
                header: self.subtitleController.activeHeader
            )
            self.updateSubtitle()
            self.syncNarration()
            self.prefetchUpcomingNarration()
        }

        if autoPlay {
            playCurrent(reuseActiveAudioSession: reuseActiveAudioSession)
        } else {
            updateNowPlaying()
        }
    }

    func reloadStalledCurrentItem(at targetPosition: TimeInterval) {
        guard let url = currentTrack?.playbackURL, playbackState.wantsPlayback else { return }
        removeItemObservers()
        activeSeekID &+= 1
        isSeekingPlayer = false

        let item = makePlayerItem(url)
        player.replaceCurrentItem(with: item)
        updatePlaybackProgress(position: targetPosition, state: .preparing)
        if targetPosition > 0 {
            seekPlayer(to: targetPosition)
        }
        observeItemLifecycle(item)
        beginPlaybackKeepAlive(reason: "stallReload")
        playCurrent(reuseActiveAudioSession: isAudioSessionActive)
    }

    func syncProgress(flushingWorkProgress: Bool = true) {
        guard !stopIfSleepTimerExpired() else { return }
        let sampledPosition = isSeekingPlayer ? position : player.currentTime().seconds
        let nextModel = PlaybackProgressState(
            position: position,
            duration: duration,
            currentSubtitleIndex: currentSubtitleIndex
        ).updating(
            position: sampledPosition,
            itemDuration: player.currentItem?.duration.seconds,
            subtitles: subtitles
        )
        let nextState: PlaybackState? = switch player.timeControlStatus {
        case .playing: playbackState.receiving(.outputStarted)
        case .waitingToPlayAtSpecifiedRate: playbackState.receiving(.waiting)
        case .paused: nil
        @unknown default: nil
        }
        let previousDuration = duration
        let previousState = playbackState
        updatePlaybackProgress(
            position: nextModel.position != position ? nextModel.position : nil,
            duration: nextModel.duration != duration ? nextModel.duration : nil,
            state: nextState
        )
        if playbackState == .playing {
            cancelStallRecovery()
            shouldPreserveNowPlayingRate = false
            appBackgroundedRecoveryAttempt = 0
            endPlaybackKeepAlive()
        } else if player.timeControlStatus == .waitingToPlayAtSpecifiedRate, playbackState.wantsPlayback {
            beginPlaybackKeepAlive(reason: "waitingToPlay")
            if currentTrack?.playbackURL?.isFileURL == false,
               stallRecoveryTask == nil,
               let item = player.currentItem {
                if previousState == .playing {
                    let waitReason = player.reasonForWaitingToPlay?.rawValue ?? "unknown"
                    logPlayback(.notice, "waitingToPlay reason=\(waitReason) pos=\(position.rounded())")
                }
                scheduleStallRecovery(for: item)
            }
        }
        if duration != previousDuration || playbackState != previousState {
            updateNowPlaying(preserveActiveRate: shouldPreserveNowPlayingRate && playbackState.wantsPlayback)
        }
        if currentSubtitleIndex != nextModel.currentSubtitleIndex {
            setCurrentSubtitleIndex(nextModel.currentSubtitleIndex)
        }
        syncNarration()
        prefetchUpcomingNarration()
        savePlayback(flushingWorkProgress: flushingWorkProgress)
    }

    func updateSubtitle() {
        let index = Self.currentSubtitleIndex(at: position, in: subtitles)
        if currentSubtitleIndex != index {
            setCurrentSubtitleIndex(index)
        }
    }

    func savePlayback(force: Bool = false, flushingWorkProgress: Bool = true) {
        guard let workReference, let currentTrack else { return }
        guard force || abs(position - lastSavedPosition) >= 5 || lastSavedPosition < 0 else { return }
        lastSavedPosition = position
        let snapshot = PlaybackSnapshot(
            workID: workReference.onlineID,
            localWorkID: workReference.localID,
            trackID: currentTrack.id,
            position: position,
            workTitle: workTitle,
            circleName: circleName,
            coverURL: workReference.onlineID == nil ? nil : coverURL?.absoluteString
        )
        snapshotStore.save(snapshot)
        if flushingWorkProgress {
            flushCurrentWorkProgress()
        }
    }

    func restorePlayback() async {
        guard let (snapshot, rawData) = snapshotStore.load(),
              let reference = snapshot.reference, currentTrack == nil,
              let loaded = try? await source.loadWork(reference) else { return }
        guard currentTrack == nil,
              snapshotStore.hasUnchangedData(rawData),
              let context = Self.playbackContext(for: snapshot.trackID, in: loaded.tracks) else { return }
        let restoredCover = loaded.work.coverURL ?? (reference.onlineID == nil ? nil : snapshot.coverURL.flatMap(URL.init(string:)))
        applyRestoredPlayback(
            context: context,
            work: loaded.work,
            coverURL: restoredCover,
            onlineWorkID: loaded.onlineWorkID,
            resumePosition: snapshot.position
        )
    }

    static func playbackContext(for trackID: String, in nodes: [TrackNode]) -> (queue: [TrackNode], siblings: [TrackNode], index: Int)? {
        playbackContext(in: nodes, matching: { $0.id == trackID })
    }

    static func playbackContext(
        in nodes: [TrackNode],
        matching predicate: (TrackNode) -> Bool
    ) -> (queue: [TrackNode], siblings: [TrackNode], index: Int)? {
        let queue = nodes.playableTracks
        if let index = queue.firstIndex(where: predicate) {
            return (queue, nodes, index)
        }
        for node in nodes {
            if let children = node.children,
               let context = playbackContext(in: children, matching: predicate) {
                return context
            }
        }
        return nil
    }

    func trackDidEnd() {
        let action = PlayerTimelineIndex.trackEndAction(
            isEndOfTrackSleepTimer: sleepTimer == .endOfTrack,
            repeatMode: repeatMode
        )
        logPlayback(.info, "trackDidEnd action=\(action) repeat=\(repeatMode.rawValue) hasNext=\(currentIndex + 1 < queueItems.count)")
        switch action {
        case .stopAtEndOfTrack:
            setSleepTimer(.off)
            let finishedWork = clearWorkProgressIfFinishedInQueue()
            pauseCurrent(flushingWorkProgress: !finishedWork, reason: "sleepTimerEndOfTrack")
        case .repeatCurrentTrack:
            seek(to: 0)
            if !playbackState.wantsPlayback {
                playCurrent()
            } else {
                player.play()
            }
        case .advanceToNextTrack:
            let finishedWork = clearWorkProgressIfFinishedInQueue()
            next(flushingCurrentWorkProgress: !finishedWork, isAutoAdvance: true)
        }
    }

    func playCurrent(reuseActiveAudioSession: Bool = false) {
        guard !stopIfSleepTimerExpired(), currentTrack != nil else { return }
        if playbackError != nil {
            retryPlayback()
            return
        }
        let canPlayDirectly = reuseActiveAudioSession && isAudioSessionActive && !isActivatingAudioSession
        shouldPreserveNowPlayingRate = canPlayDirectly
        updatePlaybackProgress(state: playbackState.receiving(.play))
        updateNowPlaying(preserveActiveRate: canPlayDirectly)
        if canPlayDirectly {
            beginPlaybackKeepAlive(reason: "trackAdvancePlay")
            player.play()
            syncProgress()
            return
        }
        activateAudioSession()
    }

    func pauseCurrent(
        preservingInterruption: Bool = false,
        flushingWorkProgress: Bool = true,
        reason: String = "unspecified"
    ) {
        if !preservingInterruption { wasPlayingBeforeInterruption = false }
        if playbackState != .paused || reason != "unspecified" {
            logPlayback(.info, "pause reason=\(reason) preserveInterrupt=\(preservingInterruption) pos=\(position.rounded()) dur=\(duration.rounded())")
        }
        cancelStallRecovery()
        shouldPreserveNowPlayingRate = false
        appBackgroundedRecoveryAttempt = 0
        updatePlaybackProgress(state: playbackState.receiving(.pause))
        player.pause()
        setNarrationState(narrationSettings.isEnabled ? .enabled : .off)
        stopNarration(clearLast: true)
        cancelPrefetchTasks()
        endPlaybackKeepAlive()
        syncProgress(flushingWorkProgress: flushingWorkProgress)
        updateNowPlaying()
        savePlayback(force: true, flushingWorkProgress: flushingWorkProgress)
    }

    func failPlayback(_ message: String, reason: String = "playbackFailed") {
        logPlayback(.error, "fail reason=\(reason) message=\(message)")
        pauseCurrent(reason: reason)
        setPlaybackError(message)
    }

    func activateAudioSession() {
        #if os(iOS)
        guard !isActivatingAudioSession else { return }
        configureAudioSession()
        beginPlaybackKeepAlive(reason: "activateSession")
        isActivatingAudioSession = true
        audioSessionActivationGeneration &+= 1
        let expectedGeneration = audioSessionActivationGeneration
        AVAudioSession.sharedInstance().activate(options: []) { [weak self] activated, error in
            guard let self else { return }
            let message = error?.userFacingMessage
            let errorCode = (error as NSError?)?.code
            Task { @MainActor in
                guard self.audioSessionActivationGeneration == expectedGeneration else { return }
                self.isActivatingAudioSession = false
                self.isAudioSessionActive = activated
                guard self.playbackState.wantsPlayback, !self.stopIfSleepTimerExpired() else {
                    if !self.playbackState.wantsPlayback {
                        self.endPlaybackKeepAlive()
                    }
                    return
                }
                guard activated else {
                    self.logPlayback(.error, "sessionActivateFailed code=\(errorCode.map(String.init) ?? "none")")
                    self.failPlayback(message ?? "无法启用音频播放，请重试", reason: "sessionActivateFailed")
                    return
                }
                self.player.play()
                self.syncProgress()
            }
        }
        #else
        guard playbackState.wantsPlayback else { return }
        player.play()
        syncProgress()
        #endif
    }

    func observeRateChanges() {
        let reasonKey = AVPlayer.rateDidChangeReasonKey
        rateDidChangeObserver = NotificationCenter.default.addObserver(
            forName: AVPlayer.rateDidChangeNotification,
            object: player,
            queue: .main
        ) { [weak self] notification in
            let reason = notification.userInfo?[reasonKey] as? AVPlayer.RateDidChangeReason
            MainActor.assumeIsolated {
                guard let self else { return }
                self.handleRateDidChange(reason: reason)
            }
        }
    }

    func handleRateDidChange(reason: AVPlayer.RateDidChangeReason?) {
        guard player.rate == 0, playbackState.wantsPlayback else { return }
        let reasonName = reason?.rawValue ?? "nil"
        let statusName = String(describing: player.timeControlStatus.rawValue)
        switch reason {
        case .setRateCalled:
            guard playbackState == .playing,
                  !isActivatingAudioSession,
                  !isSeekingPlayer,
                  let pausedItem = player.currentItem else {
                return
            }
            Task { @MainActor [weak self, weak pausedItem] in
                guard let self,
                      let pausedItem,
                      self.player.currentItem === pausedItem,
                      self.playbackState == .playing,
                      !self.isActivatingAudioSession,
                      !self.isSeekingPlayer,
                      self.player.timeControlStatus == .paused,
                      self.player.rate == 0 else {
                    return
                }
                self.logPlayback(.info, "externalPause confirmed reason=\(reasonName) status=\(statusName)")
                self.pauseCurrent(reason: "externalSetRateCalled")
            }
        case .appBackgrounded:
            guard !isActivatingAudioSession, player.currentItem != nil else { return }
            guard appBackgroundedRecoveryAttempt < 2 else {
                logPlayback(.error, "appBackgroundedRecoveryExhausted attempts=\(appBackgroundedRecoveryAttempt)")
                failPlayback("后台播放被系统暂停，请重试", reason: "appBackgroundedExhausted")
                return
            }
            appBackgroundedRecoveryAttempt += 1
            logPlayback(.warning, "rateZeroWhilePlaying reason=\(reasonName) status=\(statusName) attempt=\(appBackgroundedRecoveryAttempt) sessionActive=\(isAudioSessionActive)")
            beginPlaybackKeepAlive(reason: "appBackgroundedRecovery")
            if isAudioSessionActive {
                player.play()
                syncProgress()
            } else {
                activateAudioSession()
            }
        case .setRateFailed:
            logPlayback(.error, "rateZeroWhilePlaying reason=\(reasonName) status=\(statusName)")
            failPlayback("无法继续播放，请重试", reason: "setRateFailed")
        case .audioSessionInterrupted:
            logPlayback(.notice, "rateZeroWhilePlaying reason=\(reasonName) status=\(statusName)")
        default:
            logPlayback(.warning, "rateZeroWhilePlaying reason=\(reasonName) status=\(statusName)")
        }
    }

    func scheduleStallRecovery(for item: AVPlayerItem) {
        guard stallRecoveryTask == nil, let delay = stallRecoveryDelays.dropFirst(stallRecoveryAttempt).first else { return }
        let isFinalAttempt = stallRecoveryAttempt >= max(0, stallRecoveryDelays.count - 1)
        stallRecoveryTask = Task { [weak self, weak item] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self,
                  let item,
                  !Task.isCancelled,
                  self.player.currentItem === item,
                  self.playbackState.wantsPlayback,
                  self.player.timeControlStatus != .playing else { return }
            self.stallRecoveryTask = nil
            if isFinalAttempt {
                self.failPlayback("网络缓冲超时，请检查网络后重试", reason: "stallTimeout")
                return
            }
            self.stallRecoveryAttempt += 1
            let currentAttempt = self.stallRecoveryAttempt
            if currentAttempt == 1 {
                self.logPlayback(.notice, "stallRecovery attempt=\(currentAttempt) action=play pos=\(self.position.rounded())")
                self.player.play()
            } else {
                self.logPlayback(.notice, "stallRecovery attempt=\(currentAttempt) action=reload pos=\(self.position.rounded())")
                self.reloadStalledCurrentItem(at: self.position)
            }
            if let currentItem = self.player.currentItem {
                self.scheduleStallRecovery(for: currentItem)
            }
        }
    }

    func cancelStallRecovery() {
        stallRecoveryTask?.cancel()
        stallRecoveryTask = nil
        stallRecoveryAttempt = 0
    }

    private func removeItemObservers() {
        endObserver.map(NotificationCenter.default.removeObserver)
        endObserver = nil
        failureObserver.map(NotificationCenter.default.removeObserver)
        failureObserver = nil
        stalledObserver.map(NotificationCenter.default.removeObserver)
        stalledObserver = nil
        errorLogObserver.map(NotificationCenter.default.removeObserver)
        errorLogObserver = nil
        itemStatusCancellable = nil
    }

    private func observeItemLifecycle(_ item: AVPlayerItem) {
        let center = NotificationCenter.default
        endObserver = center.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.player.currentItem === item, self.playbackState.wantsPlayback else { return }
                self.trackDidEnd()
            }
        }
        stalledObserver = center.addObserver(
            forName: AVPlayerItem.playbackStalledNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.player.currentItem === item, self.playbackState.wantsPlayback else { return }
                self.logPlayback(.warning, "playbackStalled pos=\(self.position.rounded()) attempt=\(self.stallRecoveryAttempt)")
                self.beginPlaybackKeepAlive(reason: "playbackStalled")
                self.scheduleStallRecovery(for: item)
            }
        }
        errorLogObserver = center.addObserver(
            forName: AVPlayerItem.newErrorLogEntryNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self,
                      self.player.currentItem === item,
                      let entry = item.errorLog()?.events.last else { return }
                let domain = entry.errorDomain
                let status = entry.errorStatusCode
                let comment = String((entry.errorComment ?? "").prefix(120))
                self.logPlayback(.warning, "itemErrorLog domain=\(domain) status=\(status) comment=\(comment)")
            }
        }
        itemStatusCancellable = item.publisher(for: \.status).sink { [weak self, weak item] status in
            guard status == .failed else { return }
            Task { @MainActor in
                guard let self, let item, self.player.currentItem === item else { return }
                let code = (item.error as NSError?)?.code
                self.logPlayback(.error, "itemStatusFailed code=\(code.map(String.init) ?? "none")")
                self.failPlayback(item.error?.userFacingMessage ?? "媒体加载失败，请重试", reason: "itemStatusFailed")
            }
        }
        failureObserver = center.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] notification in
            let rawError = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            let message = rawError?.userFacingMessage
            let code = (rawError as NSError?)?.code
            MainActor.assumeIsolated {
                guard let self, self.player.currentItem === item else { return }
                self.logPlayback(.error, "failedToPlayToEnd code=\(code.map(String.init) ?? "none")")
                self.failPlayback(message ?? "媒体播放失败，请重试", reason: "failedToPlayToEnd")
            }
        }
    }
}
