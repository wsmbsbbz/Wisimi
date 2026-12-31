import AVFoundation
import Foundation
import WisimiCore

extension PlaybackRoute {
    nonisolated init(_ route: AVAudioSessionRouteDescription) {
        self.init(ports: route.outputs.map(\.portType))
    }

    nonisolated init(ports: [AVAudioSession.Port]) {
        if ports.isEmpty {
            self = .unknown
        } else if ports.contains(.builtInSpeaker) {
            self = .speaker
        } else if ports.contains(where: { [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .headphones, .usbAudio, .headsetMic].contains($0) }) {
            self = .headphones
        } else {
            self = .other
        }
    }
}

extension WorkAudioPlayer {
    var playbackEnvironment: PlaybackMachine.Environment {
        .init(route: outputRoute(), occupied: otherAudioPlaying())
    }

    func handleRouteChange(previous: PlaybackRoute?, reason: AVAudioSession.RouteChangeReason?) {
        logPlayback(.info, "routeChanged previous=\(previous ?? .unknown) reason=\(reason?.rawValue ?? 0)")
        send(.route(previous: previous, current: outputRoute(), removed: reason == .oldDeviceUnavailable))
    }

    func handleAudioSessionDidBecomeInactive(
        source: AVAudioSession.DeactivationSource?,
        interruptionReason: AVAudioSession.InterruptionReason?
    ) {
        logPlayback(.notice, "sessionInactive source=\(source?.rawValue ?? -1) reason=\(interruptionReason.map { String($0.rawValue) } ?? "none")")
        send(.inactive(interruption: source == .system && interruptionReason == .default))
    }

    func handleAudioSessionResumption(shouldResume: Bool?) {
        logPlayback(.info, "sessionResumption recommendation=\(shouldResume.map(String.init) ?? "missing")")
        send(.recommendation(shouldResume, playbackEnvironment))
    }

    func handleMediaServicesLost() {
        removeItemObservers()
        send(.lost)
    }

    func handleMediaServicesWereReset() {
        if machine.session != .lost { handleMediaServicesLost() }
        rebuildPlayers()
        send(.reset)
        configureRemoteCommands()
        logPlayback(.warning, "mediaServicesReset")
        guard currentTrack != nil else { return }
        loadCurrent(siblings: siblings, autoPlay: false, resumePosition: position)
    }

    func activateAudioSession(generation: UInt64) {
        guard configureAudioSession() else {
            send(.activation(generation, success: false, playbackEnvironment))
            return
        }
        beginPlaybackKeepAlive(reason: "activateSession")
        logPlayback(.info, "activationBegin")
        AVAudioSession.sharedInstance().activate(options: []) { [weak self] activated, error in
            let failure = error as NSError?
            Task { @MainActor [weak self] in
                guard let self else { return }
                let result = self.send(.activation(generation, success: activated, self.playbackEnvironment))
                self.logPlayback(activated ? .info : .error, "activationEnd expected=\(generation) result=\(result) \(Self.diagnosticError(failure))")
            }
        }
    }
}
