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
        guard player.currentItem != nil, seconds.isFinite else { return }
        send(.seek)
        let seekID = machine.seekID
        logPlayback(.info, "seekBegin")
        player.seek(
            to: CMTime(seconds: seconds, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        ) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.send(.seekFinished(seekID, position: self.player.currentTime().seconds))
                self.logPlayback(.info, "seekEnd expected=\(seekID) finished=\(finished)")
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

        send(.replace(autoPlay: autoPlay))
        let autoPlay = playbackState.wantsPlayback
        logPlayback(.info, "load auto=\(autoPlay)")
        if autoPlay {
            beginPlaybackKeepAlive(reason: reuseActiveAudioSession ? "trackAdvance" : "loadTrack")
        } else {
            endPlaybackKeepAlive()
        }
        removeItemObservers()
        setPlaybackError(nil)

        let item = makePlayerItem(url)
        player.pause()
        player.replaceCurrentItem(with: item)
        resetNarrationSkipState()
        stopNarration(clearLast: true)
        cancelPrefetchTasks()
        resetNarrationSession()
        setNarrationState(narrationSettings.isEnabled ? .enabled : .off)

        let clampedResume = PlayerTimelineIndex.clampedResumePosition(resumePosition, trackDuration: track.duration)
        updatePlaybackProgress(
            position: clampedResume,
            duration: track.duration ?? 0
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
            await self.loadSubtitlesForCurrentTrack(
                track: track,
                siblings: siblings,
                localWorkID: localWorkID,
                expectedGeneration: expectedGeneration
            )
        }

        updateNowPlaying()
        if autoPlay { playCurrent(reuseActiveAudioSession: reuseActiveAudioSession) }
    }

    func reloadStalledCurrentItem(at targetPosition: TimeInterval) {
        guard let url = currentTrack?.playbackURL else { return }
        timeline.replaceItem()
        stopNarration(clearLast: true)
        removeItemObservers()

        let item = makePlayerItem(url)
        player.pause()
        player.replaceCurrentItem(with: item)
        updatePlaybackProgress(position: targetPosition)
        if targetPosition > 0 {
            seekPlayer(to: targetPosition)
        }
        observeItemLifecycle(item)
        send(.continuePlaying(playbackEnvironment))
    }

    func syncProgress(flushingWorkProgress: Bool = true, periodic: Bool = false) {
        guard machine.session != .lost, !stopIfSleepTimerExpired() else { return }
        let sampledPosition = machine.seeking ? position : player.currentTime().seconds
        let nextModel = PlaybackProgressState(
            position: position,
            duration: duration,
            currentSubtitleIndex: currentSubtitleIndex
        ).updating(
            position: sampledPosition,
            itemDuration: player.currentItem?.duration.seconds,
            subtitles: subtitles
        )
        let previousDuration = duration
        updatePlaybackProgress(
            position: nextModel.position != position ? nextModel.position : nil,
            duration: nextModel.duration != duration ? nextModel.duration : nil
        )
        let effect = send(.sample(item: machine.itemID, output: sampledOutput, position: sampledPosition, periodic: periodic))
        recordTransport(advanced: effect == .advanced, periodic: periodic)
        if duration != previousDuration { updateNowPlaying() }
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

    func trackDidEnd(itemID: UInt64) {
        send(.ended(item: itemID, mode: repeatMode, sleep: sleepTimer == .endOfTrack, environment: playbackEnvironment))
    }

    func playCurrent(reuseActiveAudioSession: Bool = false) {
        guard currentTrack != nil else { return }
        if playbackError != nil {
            retryPlayback()
            return
        }
        if machine.block == .queueEnd {
            restartSequentialQueueFromBeginning()
            return
        }
        let reuse = reuseActiveAudioSession && machine.session == .active
        logPlayback(.info, "play reuse=\(reuse)")
        send(reuse ? .continuePlaying(playbackEnvironment) : .play(playbackEnvironment))
    }

    private func restartSequentialQueueFromBeginning() {
        guard !queueItems.isEmpty else { return }
        if currentIndex != 0 || player.currentItem == nil {
            replaceQueue(queueItems, currentIndex: 0, syncContext: true)
            resetNarrationSession()
            loadCurrent(siblings: siblings, autoPlay: true)
            return
        }
        seek(to: 0)
        send(.play(playbackEnvironment))
    }

    func pauseCurrent(reason: String = "unspecified") {
        logPlayback(.info, "pause reason=\(reason)")
        send(.stop(.user))
    }

    func applyPause(flushingWorkProgress: Bool) {
        cancelStallRecovery()
        player.pause()
        setNarrationState(narrationSettings.isEnabled ? .enabled : .off)
        stopNarration(clearLast: true)
        cancelPrefetchTasks()
        endPlaybackKeepAlive()
        syncProgress(flushingWorkProgress: flushingWorkProgress)
        updateNowPlaying()
        savePlayback(force: true, flushingWorkProgress: flushingWorkProgress)
    }

    private func observeRateChanges() {
        let itemID = machine.itemID
        let reasonKey = AVPlayer.rateDidChangeReasonKey
        rateDidChangeObserver = NotificationCenter.default.addObserver(
            forName: AVPlayer.rateDidChangeNotification,
            object: player,
            queue: .main
        ) { [weak self, weak player] notification in
            let reason = notification.userInfo?[reasonKey] as? AVPlayer.RateDidChangeReason
            MainActor.assumeIsolated {
                guard let self, self.player === player, self.machine.itemID == itemID else { return }
                self.handleRateDidChange(reason: reason)
            }
        }
    }

    func removeItemObservers() {
        rateDidChangeObserver.map(NotificationCenter.default.removeObserver)
        rateDidChangeObserver = nil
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
        observeRateChanges()
        let itemID = machine.itemID
        let center = NotificationCenter.default
        endObserver = center.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.player.currentItem === item else { return }
                self.trackDidEnd(itemID: itemID)
            }
        }
        stalledObserver = center.addObserver(
            forName: AVPlayerItem.playbackStalledNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.player.currentItem === item else { return }
                self.logPlayback(.warning, "playbackStalled")
                self.send(.stalled(item: itemID))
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
                let error = NSError(domain: entry.errorDomain, code: entry.errorStatusCode)
                self.logPlayback(.warning, "itemErrorLog \(Self.diagnosticError(error))")
            }
        }
        itemStatusCancellable = item.publisher(for: \.status).sink { [weak self, weak item] status in
            guard status == .failed else { return }
            Task { @MainActor in
                guard let self, let item, self.machine.session != .lost, self.player.currentItem === item else { return }
                self.logPlayback(.error, "itemStatusFailed \(Self.diagnosticError(item.error as NSError?))")
                self.send(.stop(.mediaFailed))
            }
        }
        failureObserver = center.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] notification in
            let rawError = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            let error = rawError as NSError?
            MainActor.assumeIsolated {
                guard let self, self.player.currentItem === item else { return }
                self.logPlayback(.error, "failedToPlayToEnd \(Self.diagnosticError(error))")
                self.send(.stop(.mediaFailed))
            }
        }
    }
}
