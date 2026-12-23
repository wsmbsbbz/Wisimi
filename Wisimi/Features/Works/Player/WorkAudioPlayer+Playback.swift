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

    func loadCurrent(siblings: [TrackNode], autoPlay: Bool, resumePosition: TimeInterval = 0) {
        loadTask?.cancel()
        durationLoadTask?.cancel()
        guard let track = currentTrack,
              let url = track.playbackURL else { return }

        endObserver.map(NotificationCenter.default.removeObserver)
        failureObserver.map(NotificationCenter.default.removeObserver)
        itemStatusCancellable = nil
        setPlaybackError(nil)
        activeSeekID &+= 1
        isSeekingPlayer = false

        let item = AVPlayerItem(url: url)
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
        seekPlayer(to: position)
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
                preview: self.subtitleController.previewSnapshot
            )
            self.updateSubtitle()
            self.syncNarration()
            self.prefetchUpcomingNarration()
        }

        if autoPlay {
            playCurrent()
        } else {
            updateNowPlaying()
        }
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
        if duration != previousDuration || playbackState != previousState {
            updateNowPlaying()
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

    func configureAudioSession() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        #endif
    }

    func trackDidEnd() {
        switch PlayerTimelineIndex.trackEndAction(
            isEndOfTrackSleepTimer: sleepTimer == .endOfTrack,
            repeatMode: repeatMode
        ) {
        case .stopAtEndOfTrack:
            setSleepTimer(.off)
            let finishedWork = clearWorkProgressIfFinishedInQueue()
            pauseCurrent(flushingWorkProgress: !finishedWork)
        case .repeatCurrentTrack:
            seek(to: 0)
            if !playbackState.wantsPlayback {
                playCurrent()
            } else {
                player.play()
            }
        case .advanceToNextTrack:
            let finishedWork = clearWorkProgressIfFinishedInQueue()
            next(flushingCurrentWorkProgress: !finishedWork)
        }
    }

    func playCurrent() {
        guard !stopIfSleepTimerExpired(), currentTrack != nil else { return }
        if playbackError != nil {
            retryPlayback()
            return
        }
        updatePlaybackProgress(state: playbackState.receiving(.play))
        updateNowPlaying()
        activateAudioSession()
    }

    func pauseCurrent(preservingInterruption: Bool = false, flushingWorkProgress: Bool = true) {
        if !preservingInterruption { wasPlayingBeforeInterruption = false }
        updatePlaybackProgress(state: playbackState.receiving(.pause))
        player.pause()
        setNarrationState(narrationSettings.isEnabled ? .enabled : .off)
        stopNarration(clearLast: true)
        cancelPrefetchTasks()
        syncProgress(flushingWorkProgress: flushingWorkProgress)
        updateNowPlaying()
        savePlayback(force: true, flushingWorkProgress: flushingWorkProgress)
    }

    func failPlayback(_ message: String) {
        pauseCurrent()
        setPlaybackError(message)
    }

    func activateAudioSession() {
        #if os(iOS)
        guard !isActivatingAudioSession else { return }
        isActivatingAudioSession = true
        AVAudioSession.sharedInstance().activate(options: []) { [weak self] activated, error in
            guard let self else { return }
            let message = error?.userFacingMessage
            Task { @MainActor in
                self.isActivatingAudioSession = false
                guard self.playbackState.wantsPlayback, !self.stopIfSleepTimerExpired() else { return }
                guard activated else {
                    self.failPlayback(message ?? "无法启用音频播放，请重试")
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
                guard let self,
                      reason == .setRateCalled,
                      self.playbackState == .playing,
                      !self.isActivatingAudioSession,
                      !self.isSeekingPlayer,
                      self.player.rate == 0,
                      let pausedItem = self.player.currentItem else {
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
                    self.pauseCurrent()
                }
            }
        }
    }

    private func observeItemLifecycle(_ item: AVPlayerItem) {
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.player.currentItem === item, self.playbackState.wantsPlayback else { return }
                self.trackDidEnd()
            }
        }
        itemStatusCancellable = item.publisher(for: \.status).sink { [weak self, weak item] status in
            guard status == .failed else { return }
            Task { @MainActor in
                guard let self, let item, self.player.currentItem === item else { return }
                self.failPlayback(item.error?.userFacingMessage ?? "媒体加载失败，请重试")
            }
        }
        failureObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] notification in
            let message = (notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.userFacingMessage
            MainActor.assumeIsolated {
                guard let self, self.player.currentItem === item else { return }
                self.failPlayback(message ?? "媒体播放失败，请重试")
            }
        }
    }
}
