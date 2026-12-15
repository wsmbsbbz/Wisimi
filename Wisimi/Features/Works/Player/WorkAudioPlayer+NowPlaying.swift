import AVFoundation
import Foundation
#if os(iOS)
import MediaPlayer
import UIKit
#endif

extension WorkAudioPlayer {
    func clearNowPlayingState() {
        #if os(iOS)
        artworkTask?.cancel()
        nowPlayingArtworkURL = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        #endif
    }

    func updateNowPlaying() {
        #if os(iOS)
        guard let currentTrack else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }

        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPMediaItemPropertyTitle] = currentTrack.title
        info[MPMediaItemPropertyAlbumTitle] = workTitle
        info[MPMediaItemPropertyArtist] = circleName
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = position
        info[MPNowPlayingInfoPropertyPlaybackRate] = playbackState == .playing ? 1 : 0
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        } else {
            info.removeValue(forKey: MPMediaItemPropertyPlaybackDuration)
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        loadArtworkIfNeeded()
        #endif
    }

    func loadArtworkIfNeeded() {
        #if os(iOS)
        guard nowPlayingArtworkURL != coverURL else { return }
        nowPlayingArtworkURL = coverURL
        artworkTask?.cancel()
        MPNowPlayingInfoCenter.default().nowPlayingInfo?.removeValue(forKey: MPMediaItemPropertyArtwork)
        guard let coverURL else { return }

        artworkTask = Task { [coverURL] in
            let data = try? await Data.load(from: coverURL)
            guard let data, !Task.isCancelled,
                  let image = UIImage(data: data) else { return }

            await MainActor.run {
                guard self.coverURL == coverURL else { return }
                var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
                info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                MPNowPlayingInfoCenter.default().nowPlayingInfo = info
            }
        }
        #endif
    }

    func configureRemoteCommands() {
        #if os(iOS)
        if let previousOwner = Self.activeRemoteCommandOwner, previousOwner !== self {
            previousOwner.removeRemoteCommands()
        }
        removeRemoteCommands()
        Self.activeRemoteCommandOwner = self

        let commands = MPRemoteCommandCenter.shared()

        registerRemoteCommand(commands.playCommand) { [weak self] _ in
            Task { @MainActor in self?.playCurrent() }
            return .success
        }
        registerRemoteCommand(commands.pauseCommand) { [weak self] _ in
            Task { @MainActor in self?.pauseCurrent() }
            return .success
        }
        registerRemoteCommand(commands.togglePlayPauseCommand) { [weak self] _ in
            Task { @MainActor in self?.togglePlayback() }
            return .success
        }
        registerRemoteCommand(commands.nextTrackCommand) { [weak self] _ in
            Task { @MainActor in self?.next() }
            return .success
        }
        registerRemoteCommand(commands.previousTrackCommand) { [weak self] _ in
            Task { @MainActor in self?.previous() }
            return .success
        }
        registerRemoteCommand(commands.changePlaybackPositionCommand) { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let positionTime = event.positionTime
            Task { @MainActor in self?.seek(to: positionTime) }
            return .success
        }
        commands.skipBackwardCommand.preferredIntervals = [15]
        registerRemoteCommand(commands.skipBackwardCommand) { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 15
            Task { @MainActor in self?.skipBackward(seconds: interval) }
            return .success
        }
        commands.skipForwardCommand.preferredIntervals = [15]
        registerRemoteCommand(commands.skipForwardCommand) { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 15
            Task { @MainActor in self?.skipForward(seconds: interval) }
            return .success
        }
        #endif
    }

    func removeRemoteCommands() {
        #if os(iOS)
        for (command, target) in remoteCommandTargets {
            command.removeTarget(target)
        }
        remoteCommandTargets.removeAll()
        if Self.activeRemoteCommandOwner === self {
            Self.activeRemoteCommandOwner = nil
        }
        #endif
    }

    #if os(iOS)
    private func registerRemoteCommand(
        _ command: MPRemoteCommand,
        handler: @escaping @Sendable (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus
    ) {
        let target = command.addTarget(handler: handler)
        remoteCommandTargets.append((command, target))
    }
    #endif

    func observeAudioSession() {
        #if os(iOS)
        let center = NotificationCenter.default
        interruptionObserver = center.addObserver(
            forName: AVAudioSession.didBecomeInactiveNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.wasPlayingBeforeInterruption = self.playbackState.wantsPlayback
                self.pauseCurrent(preservingInterruption: true)
            }
        }
        resumptionObserver = center.addObserver(
            forName: AVAudioSession.resumptionRecommendationNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let shouldResume = (notification.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext)?
                .recommendation == .shouldResume
            MainActor.assumeIsolated {
                guard let self else { return }
                let resume = shouldResume && self.wasPlayingBeforeInterruption
                self.wasPlayingBeforeInterruption = false
                if resume { self.playCurrent() }
            }
        }

        routeChangeObserver = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let previousRoute = notification.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
            guard let rawReason,
                  AVAudioSession.RouteChangeReason(rawValue: rawReason) == .oldDeviceUnavailable,
                  previousRoute?.outputs.contains(where: \.isDisconnectableAudioOutput) == true else { return }
            MainActor.assumeIsolated {
                self?.pauseCurrent()
            }
        }
        #endif
    }
}

#if os(iOS)
nonisolated private extension AVAudioSessionPortDescription {
    var isDisconnectableAudioOutput: Bool {
        [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .headphones].contains(portType)
    }
}
#endif
