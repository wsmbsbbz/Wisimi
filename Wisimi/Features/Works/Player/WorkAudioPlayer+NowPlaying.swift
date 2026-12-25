import AVFoundation
import Foundation
import os
import OSLog
import WisimiCore
#if os(iOS)
import MediaPlayer
import UIKit
#endif

struct PlaybackKeepAliveHandle: Equatable, Sendable {
    let id: UUID
    let reason: String
    let token: UInt64
}

@MainActor
struct PlaybackKeepAliveController {
    typealias Token = UInt64
    static let invalidToken: Token = 0

    let begin: @MainActor (String, @escaping @MainActor () -> Void) -> Token
    let end: @MainActor (Token) -> Void

    #if os(iOS)
    private struct TaskState {
        var taskID: UIBackgroundTaskIdentifier = .invalid
        var didExpire = false
    }

    private nonisolated static let activeTaskLocks = OSAllocatedUnfairLock<[Token: OSAllocatedUnfairLock<TaskState>]>(initialState: [:])

    private nonisolated static func endTask(for token: Token, using box: OSAllocatedUnfairLock<TaskState>?) {
        let taskID: UIBackgroundTaskIdentifier = activeTaskLocks.withLock { locks in
            let resolvedBox = (token != invalidToken ? locks.removeValue(forKey: token) : nil) ?? box
            guard let resolvedBox else { return .invalid }
            return resolvedBox.withLock { state in
                let value = state.taskID
                state.taskID = .invalid
                return value
            }
        }
        if taskID != .invalid {
            UIApplication.shared.endBackgroundTask(taskID)
        }
    }

    static let live = PlaybackKeepAliveController(
        begin: { name, onExpire in
            let box = OSAllocatedUnfairLock<TaskState>(initialState: TaskState())
            let id = UIApplication.shared.beginBackgroundTask(withName: name) {
                let expiredID: UIBackgroundTaskIdentifier = activeTaskLocks.withLock { locks in
                    let value = box.withLock { state -> UIBackgroundTaskIdentifier in
                        state.didExpire = true
                        let current = state.taskID
                        state.taskID = .invalid
                        return current
                    }
                    if value != .invalid {
                        locks.removeValue(forKey: Token(value.rawValue))
                    }
                    return value
                }
                if expiredID != .invalid {
                    UIApplication.shared.endBackgroundTask(expiredID)
                }
                Task { @MainActor in onExpire() }
            }
            guard id != .invalid else { return invalidToken }
            let token = Token(id.rawValue)
            let expiredDuringBegin = activeTaskLocks.withLock { locks in
                box.withLock { state in
                    if state.didExpire {
                        return true
                    }
                    state.taskID = id
                    locks[token] = box
                    return false
                }
            }
            if expiredDuringBegin {
                UIApplication.shared.endBackgroundTask(id)
                return invalidToken
            }
            return token
        },
        end: { token in
            guard token != invalidToken else { return }
            endTask(for: token, using: nil)
        }
    )
    #else
    static let live = PlaybackKeepAliveController(
        begin: { _, _ in invalidToken },
        end: { _ in }
    )
    #endif
}

extension WorkAudioPlayer {
    nonisolated static let playbackLogger = Logger(subsystem: "com.wsmbsbbz.wisimi", category: "WorkAudioPlayer")

    func logPlayback(_ level: DiagnosticLogLevel, _ message: String) {
        let safeMessage = DiagnosticRedactor.redact(message)
        switch level {
        case .debug:
            Self.playbackLogger.debug("\(safeMessage, privacy: .public)")
        case .info:
            Self.playbackLogger.info("\(safeMessage, privacy: .public)")
        case .notice:
            Self.playbackLogger.notice("\(safeMessage, privacy: .public)")
        case .warning:
            Self.playbackLogger.warning("\(safeMessage, privacy: .public)")
        case .error:
            Self.playbackLogger.error("\(safeMessage, privacy: .public)")
        }
        DiagnosticLogService.shared.record(level: level, category: "WorkAudioPlayer", message: safeMessage)
    }

    func beginPlaybackKeepAlive(reason: String) {
        guard keepAliveHandle == nil else { return }
        let handleID = UUID()
        let token = keepAliveController.begin("WisimiPlayback.\(reason)") { [weak self] in
            guard let self, self.keepAliveHandle?.id == handleID else { return }
            self.logPlayback(.warning, "keepAliveExpired reason=\(reason) pos=\(self.position.rounded())")
            self.endPlaybackKeepAlive()
        }
        guard token != PlaybackKeepAliveController.invalidToken else { return }
        keepAliveHandle = PlaybackKeepAliveHandle(id: handleID, reason: reason, token: token)
    }

    func endPlaybackKeepAlive() {
        guard let handle = keepAliveHandle else { return }
        keepAliveHandle = nil
        keepAliveController.end(handle.token)
    }

    @discardableResult
    func configureAudioSession() -> Bool {
        #if os(iOS)
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            return true
        } catch {
            logPlayback(.error, "setCategoryFailed code=\((error as NSError).code) desc=\(error.localizedDescription)")
            return false
        }
        #else
        return true
        #endif
    }

    func clearNowPlayingState() {
        #if os(iOS)
        artworkTask?.cancel()
        nowPlayingArtworkURL = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        #endif
    }

    func updateNowPlaying(preserveActiveRate: Bool = false) {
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
        if !preserveActiveRate {
            info[MPNowPlayingInfoPropertyPlaybackRate] = playbackState == .playing ? 1 : 0
        }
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
            Task { @MainActor in self?.pauseCurrent(reason: "remotePause") }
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
        let session = AVAudioSession.sharedInstance()
        activeSessionObserver = center.addObserver(
            forName: AVAudioSession.didBecomeActiveNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isAudioSessionActive = true
                self.logPlayback(.info, "sessionDidBecomeActive")
            }
        }
        interruptionObserver = center.addObserver(
            forName: AVAudioSession.didBecomeInactiveNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let context = notification.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
            let sourceName = context.map { String(describing: $0.source.rawValue) } ?? "unknown"
            let reasonName = context?.interruptionContext.map { String(describing: $0.reason.rawValue) } ?? "none"
            MainActor.assumeIsolated {
                self?.handleAudioSessionDidBecomeInactive(source: sourceName, interruptionReason: reasonName)
            }
        }
        resumptionObserver = center.addObserver(
            forName: AVAudioSession.resumptionRecommendationNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let shouldResume = (notification.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext)?
                .recommendation == .shouldResume
            MainActor.assumeIsolated {
                self?.handleAudioSessionResumption(shouldResume: shouldResume)
            }
        }
        mediaLostObserver = center.addObserver(
            forName: AVAudioSession.mediaServicesWereLostNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.audioSessionActivationGeneration &+= 1
                self.isAudioSessionActive = false
                self.isActivatingAudioSession = false
                self.logPlayback(.error, "mediaServicesWereLost pos=\(self.position.rounded())")
            }
        }
        mediaResetObserver = center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleMediaServicesWereReset()
            }
        }
        routeChangeObserver = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let previousRoute = notification.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
            guard let rawReason,
                  AVAudioSession.RouteChangeReason(rawValue: rawReason) == .oldDeviceUnavailable,
                  previousRoute?.outputs.contains(where: \.isDisconnectableAudioOutput) == true else { return }
            MainActor.assumeIsolated {
                self?.logPlayback(.info, "routeDisconnected reason=\(rawReason)")
                self?.pauseCurrent(reason: "routeDisconnected")
            }
        }
        #endif
    }

    func handleAudioSessionDidBecomeInactive(source: String = "unknown", interruptionReason: String = "none") {
        let hadWantsPlayback = playbackState.wantsPlayback
        audioSessionActivationGeneration &+= 1
        isAudioSessionActive = false
        isActivatingAudioSession = false
        if hadWantsPlayback {
            wasPlayingBeforeInterruption = true
        }
        logPlayback(
            .notice,
            "sessionDidBecomeInactive source=\(source) reason=\(interruptionReason) wantsPlayback=\(hadWantsPlayback) willResume=\(wasPlayingBeforeInterruption)"
        )
        pauseCurrent(preservingInterruption: true, reason: "audioSessionInactive")
    }

    func handleAudioSessionResumption(shouldResume: Bool) {
        let resume = shouldResume && wasPlayingBeforeInterruption
        logPlayback(
            .info,
            "sessionResumption shouldResume=\(shouldResume) wasPlaying=\(wasPlayingBeforeInterruption) willResume=\(resume)"
        )
        wasPlayingBeforeInterruption = false
        if resume {
            playCurrent()
        }
    }

    func handleMediaServicesWereReset() {
        let shouldResume = playbackState.wantsPlayback || wasPlayingBeforeInterruption
        logPlayback(.warning, "mediaServicesWereReset shouldResume=\(shouldResume) pos=\(position.rounded())")
        audioSessionActivationGeneration &+= 1
        isAudioSessionActive = false
        isActivatingAudioSession = false
        wasPlayingBeforeInterruption = false
        appBackgroundedRecoveryAttempt = 0
        configureAudioSession()
        configureRemoteCommands()
        guard currentTrack != nil else { return }
        loadCurrent(siblings: siblings, autoPlay: shouldResume, resumePosition: position)
    }
}

#if os(iOS)
nonisolated private extension AVAudioSessionPortDescription {
    var isDisconnectableAudioOutput: Bool {
        [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .headphones].contains(portType)
    }
}
#endif
