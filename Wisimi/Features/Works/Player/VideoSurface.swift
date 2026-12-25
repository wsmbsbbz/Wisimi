import AVFoundation
import SwiftUI
import UIKit

/// A presentation surface only; playback commands stay in WorkAudioPlayer.
struct VideoSurface: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> VideoSurfaceView {
        let view = VideoSurfaceView()
        view.backgroundColor = .black
        view.playerLayer.videoGravity = .resizeAspect
        view.setBoundPlayer(player)
        return view
    }

    func updateUIView(_ view: VideoSurfaceView, context: Context) {
        view.setBoundPlayer(player)
    }

    static func dismantleUIView(_ view: VideoSurfaceView, coordinator: ()) {
        view.stopObservingLifecycle()
        view.setBoundPlayer(nil)
    }
}

final class VideoSurfaceView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }
    // swiftlint:disable:next force_cast
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    private weak var boundPlayer: AVPlayer?
    private var backgroundObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?

    override init(frame: CGRect) {
        super.init(frame: frame)
        startObservingLifecycle()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        startObservingLifecycle()
    }

    isolated deinit {
        stopObservingLifecycle()
    }

    func setBoundPlayer(_ player: AVPlayer?) {
        boundPlayer = player
        syncLayerAttachment(isBackground: UIApplication.shared.applicationState == .background)
    }

    func startObservingLifecycle() {
        guard backgroundObserver == nil, foregroundObserver == nil else { return }
        let center = NotificationCenter.default
        backgroundObserver = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncLayerAttachment(isBackground: true)
            }
        }
        foregroundObserver = center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncLayerAttachment(isBackground: false)
            }
        }
    }

    func stopObservingLifecycle() {
        if let backgroundObserver {
            NotificationCenter.default.removeObserver(backgroundObserver)
            self.backgroundObserver = nil
        }
        if let foregroundObserver {
            NotificationCenter.default.removeObserver(foregroundObserver)
            self.foregroundObserver = nil
        }
    }

    private func syncLayerAttachment(isBackground: Bool) {
        let target = isBackground ? nil : boundPlayer
        if playerLayer.player !== target {
            playerLayer.player = target
        }
    }
}
