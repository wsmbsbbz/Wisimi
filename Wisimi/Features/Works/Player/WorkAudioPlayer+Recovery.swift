import AVFoundation
import Foundation
import WisimiCore

extension WorkAudioPlayer {
    var mediaFailureMessage: String {
        currentTrack?.playbackURL?.isFileURL == true
            ? "本地媒体无法播放，请检查文件后重试"
            : "在线媒体无法播放，请检查网络后重试"
    }

    var sampledOutput: PlaybackMachine.Output {
        if isOutputPlaying(player) { return .playing }
        return player.timeControlStatus == .waitingToPlayAtSpecifiedRate ? .waiting : .paused
    }

    func handleRateDidChange(reason: AVPlayer.RateDidChangeReason?) {
        guard player.rate == 0 else { return }
        let cause: PlaybackMachine.RateReason = switch reason {
        case .appBackgrounded: .background
        case .setRateFailed: .failed
        case .audioSessionInterrupted: .interrupted
        default: .other
        }
        let effect = send(.rateZero(cause, playbackEnvironment))
        let name = reason == .setRateCalled ? "setRate" : String(describing: cause)
        logPlayback(.notice, "rateZero reason=\(name) effect=\(effect)")
    }

    @discardableResult
    func send(_ event: PlaybackMachine.Event, flushingWorkProgress: Bool = true) -> PlaybackMachine.Effect {
        let previous = playbackState
        let expired: Bool
        switch event {
        case .replace, .lost, .reset, .stop, .seek, .seekFinished:
            expired = false
        default:
            expired = sleepTimer.hasExpired()
        }
        let effect = transition(event, expired: expired)
        if expired { setSleepTimer(.off) }
        switch event {
        case .replace:
            cancelStallRecovery()
            timeline.replaceItem()
        case .seek:
            stallRecoveryTask?.cancel()
            stallRecoveryTask = nil
            stallRecoveryClamped = false
        default: break
        }
        if case .ended = event {
            logPlayback(.info, "trackDidEnd action=\(effect) hasNext=\(currentIndex + 1 < queueItems.count)")
        }
        if previous != playbackState { updateNowPlaying() }
        switch effect {
        case .none, .narrate: break
        case .activate(let id):
            activateAudioSession(generation: id)
        case .play:
            if case .rateZero = event, machine.backgroundAttempts == 1 {
                beginPlaybackKeepAlive(reason: "appBackgroundedRecovery")
            }
            player.play()
            syncProgress()
        case .pause(let reason):
            let failed = [.mediaFailed, .activationFailed, .backgroundLimit, .timeout].contains(reason)
            logPlayback(failed ? .error : .notice, "stop reason=\(reason)")
            applyPause(flushingWorkProgress: flushingWorkProgress)
            switch reason {
            case .activationFailed: setPlaybackError("无法启用音频播放，请重试")
            case .mediaFailed: setPlaybackError(mediaFailureMessage)
            case .backgroundLimit: setPlaybackError("后台播放被系统暂停，请重试")
            case .timeout:
                setPlaybackError(currentTrack?.playbackURL?.isFileURL == true
                    ? "本地播放超时，请检查文件后重试" : "网络缓冲超时，请检查网络后重试")
            default: break
            }
        case .advanced:
            cancelStallRecovery()
            endPlaybackKeepAlive()
        case .monitor:
            if !stallRecoveryKeepAliveAttempted {
                if case .stalled = event {
                    stallRecoveryKeepAliveAttempted = true
                    beginPlaybackKeepAlive(reason: "playbackStalled")
                } else if machine.output == .waiting {
                    stallRecoveryKeepAliveAttempted = true
                    beginPlaybackKeepAlive(reason: "waitingToPlay")
                }
            }
            scheduleStallRecovery()
        case .retry:
            logPlayback(.notice, "stallRetry")
            player.play()
            scheduleStallRecovery()
        case .reload:
            if let url = currentTrack?.playbackURL, url.isFileURL, !FileManager.default.isReadableFile(atPath: url.path) {
                send(.stop(.mediaFailed))
                break
            }
            logPlayback(.notice, "stallReload")
            reloadStalledCurrentItem(at: position)
        case .repeatTrack:
            beginPlaybackKeepAlive(reason: "repeatTrack")
            seek(to: 0)
            if machine.session == .active {
                send(.continuePlaying(playbackEnvironment))
            } else if !machine.activating {
                send(.play(playbackEnvironment))
            }
        case .advance:
            let finishedWork = clearWorkProgressIfFinishedInQueue()
            next(flushingCurrentWorkProgress: !finishedWork, isAutoAdvance: true)
        case .finish:
            setSleepTimer(.off)
            let finishedWork = clearWorkProgressIfFinishedInQueue()
            applyPause(flushingWorkProgress: !finishedWork)
        }
        return effect
    }

    private func scheduleStallRecovery() {
        let shouldClamp = machine.output == .paused && !machine.seeking
        if stallRecoveryTask != nil {
            guard stallRecoveryClamped && !shouldClamp else { return }
            stallRecoveryTask?.cancel()
            stallRecoveryTask = nil
        }
        guard let item = player.currentItem,
              let delay = stallRecoveryDelays.dropFirst(machine.stallAttempts).first else { return }
        let deadline = stallDeadline ?? ContinuousClock.now.advanced(by: stallRecoveryDelays.reduce(.zero, +))
        stallDeadline = deadline
        let interval = shouldClamp ? min(delay, .seconds(1)) : delay
        stallRecoveryClamped = shouldClamp
        let wake = min(deadline, ContinuousClock.now.advanced(by: interval))
        let id = machine.recoveryID
        logPlayback(.notice, "recoveryScheduled")
        stallRecoveryTask = Task { [weak self, weak item] in
            do {
                try await Task.sleep(until: wake, clock: .continuous)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.stallRecoveryTask = nil
            self.stallRecoveryClamped = false
            guard let item, self.player.currentItem === item else { return }
            self.send(.recovery(
                id, output: self.sampledOutput, position: self.player.currentTime().seconds,
                expired: ContinuousClock.now >= deadline, local: self.currentTrack?.playbackURL?.isFileURL == true,
                environment: self.playbackEnvironment
            ))
        }
    }

    func cancelStallRecovery() {
        stallRecoveryTask?.cancel()
        stallRecoveryTask = nil
        stallDeadline = nil
        stallRecoveryClamped = false
        stallRecoveryKeepAliveAttempted = false
    }
}
