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
        let safeMessage = DiagnosticRedactor.redact(message + " " + diagnosticSnapshot())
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
        guard token != PlaybackKeepAliveController.invalidToken else {
            logPlayback(.warning, "keepAliveDenied reason=\(reason)")
            return
        }
        keepAliveHandle = PlaybackKeepAliveHandle(id: handleID, reason: reason, token: token)
        logPlayback(.info, "keepAliveBegin reason=\(reason)")
    }

    func endPlaybackKeepAlive() {
        guard let handle = keepAliveHandle else { return }
        keepAliveHandle = nil
        keepAliveController.end(handle.token)
        logPlayback(.info, "keepAliveEnd reason=\(handle.reason)")
    }

    @discardableResult
    func configureAudioSession() -> Bool {
        #if os(iOS)
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            return true
        } catch {
            logPlayback(.error, "setCategoryFailed \(Self.diagnosticError(error as NSError))")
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
        info[MPNowPlayingInfoPropertyPlaybackRate] = playbackState == .playing && isOutputPlaying(player) ? Double(player.rate) : 0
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

        registerRemoteCommand(commands.playCommand) { _ in .play }
        registerRemoteCommand(commands.pauseCommand) { _ in .pause }
        registerRemoteCommand(commands.togglePlayPauseCommand) { _ in .toggle }
        registerRemoteCommand(commands.nextTrackCommand) { _ in .next }
        registerRemoteCommand(commands.previousTrackCommand) { _ in .previous }
        registerRemoteCommand(commands.changePlaybackPositionCommand) { event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return nil }
            return .seek(event.positionTime)
        }
        commands.skipBackwardCommand.preferredIntervals = [15]
        registerRemoteCommand(commands.skipBackwardCommand) { event in
            .backward((event as? MPSkipIntervalCommandEvent)?.interval ?? 15)
        }
        commands.skipForwardCommand.preferredIntervals = [15]
        registerRemoteCommand(commands.skipForwardCommand) { event in
            .forward((event as? MPSkipIntervalCommandEvent)?.interval ?? 15)
        }
        #endif
    }

    func removeRemoteCommands() {
        #if os(iOS)
        remoteCommandGeneration &+= 1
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
    enum RemoteAction: Sendable {
        case play, pause, toggle, next, previous
        case seek(TimeInterval), backward(TimeInterval), forward(TimeInterval)
    }

    func executeRemote(_ action: RemoteAction, receivedAt: TimeInterval) {
        logPlayback(.info, "remote action=\(action) receivedAt=\(receivedAt)")
        switch action {
        case .play: playCurrent()
        case .pause: pauseCurrent(reason: "remotePause")
        case .toggle: togglePlayback()
        case .next: next()
        case .previous: previous()
        case .seek(let position): seek(to: position)
        case .backward(let interval): skipBackward(seconds: interval)
        case .forward(let interval): skipForward(seconds: interval)
        }
    }

    private func registerRemoteCommand(
        _ command: MPRemoteCommand,
        decode: @escaping @Sendable (MPRemoteCommandEvent) -> RemoteAction?
    ) {
        let generation = remoteCommandGeneration
        let target = command.addTarget { [weak self] event in
            let receivedAt = ProcessInfo.processInfo.systemUptime
            guard let action = decode(event) else { return .commandFailed }
            DispatchQueue.main.async { [weak self] in
                guard let self, Self.activeRemoteCommandOwner === self, self.remoteCommandGeneration == generation else { return }
                self.executeRemote(action, receivedAt: receivedAt)
            }
            return .success
        }
        remoteCommandTargets.append((command, target))
    }
    #endif

    func observeAudioSession() {
        #if os(iOS)
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.didBecomeActiveNotification] {
            lifecycleObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.logPlayback(.info, "sceneChanged")
                    if name == UIApplication.didBecomeActiveNotification { self?.syncProgress() }
                }
            })
        }
        activeSessionObserver = center.addObserver(
            forName: AVAudioSession.didBecomeActiveNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.logPlayback(.info, "sessionDidBecomeActive")
            }
        }
        interruptionObserver = center.addObserver(
            forName: AVAudioSession.didBecomeInactiveNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let context = notification.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
            MainActor.assumeIsolated {
                self?.handleAudioSessionDidBecomeInactive(source: context?.source, interruptionReason: context?.interruptionContext?.reason)
            }
        }
        resumptionObserver = center.addObserver(
            forName: AVAudioSession.resumptionRecommendationNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let shouldResume = (notification.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext)
                .map { $0.recommendation == .shouldResume }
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
                self?.handleMediaServicesLost()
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
            let previous = previousRoute.map(PlaybackRoute.init)
            MainActor.assumeIsolated {
                self?.handleRouteChange(previous: previous, reason: rawReason.flatMap(AVAudioSession.RouteChangeReason.init))
            }
        }
        #endif
    }
}
