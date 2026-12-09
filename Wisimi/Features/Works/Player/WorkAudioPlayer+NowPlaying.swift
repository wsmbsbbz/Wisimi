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
        let commands = MPRemoteCommandCenter.shared()

        commands.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.playCurrent() }
            return .success
        }
        commands.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pauseCurrent() }
            return .success
        }
        commands.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.next() }
            return .success
        }
        commands.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.previous() }
            return .success
        }
        commands.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in self?.seek(to: event.positionTime) }
            return .success
        }
        commands.skipBackwardCommand.preferredIntervals = [15]
        commands.skipBackwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 15
            Task { @MainActor in self?.skipBackward(seconds: interval) }
            return .success
        }
        commands.skipForwardCommand.preferredIntervals = [15]
        commands.skipForwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 15
            Task { @MainActor in self?.skipForward(seconds: interval) }
            return .success
        }
        #endif
    }

    func observeAudioSession() {
        #if os(iOS)
        let center = NotificationCenter.default
        interruptionObserver = center.addObserver(
            forName: AVAudioSession.didBecomeInactiveNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.wasPlayingBeforeInterruption = self.playbackState.wantsPlayback
                self.pauseCurrent(preservingInterruption: true)
            }
        }
        resumptionObserver = center.addObserver(
            forName: AVAudioSession.resumptionRecommendationNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let context = notification.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext else {
                return
            }
            let shouldResume = context.recommendation == .shouldResume
            Task { @MainActor in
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
            guard let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  AVAudioSession.RouteChangeReason(rawValue: rawReason) == .oldDeviceUnavailable else { return }
            let previousRoute = notification.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
            guard previousRoute?.outputs.contains(where: \.isDisconnectableAudioOutput) == true else { return }
            guard let self else { return }
            Task { @MainActor in self.pauseCurrent() }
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
