import SwiftUI

@MainActor
final class WisimiAppRuntime {
    let client: ASMRClient
    let source: WorkSource
    let narrationSettings: AINarrationSettings
    let diagnosticLogService: DiagnosticLogService
    let browser: WorksBrowserState
    let player: WorkAudioPlayer
    let auth: AuthSession
    #if DEBUG
    let debugInitialState: DebugLaunchConfig.InitialState
    #endif

    init() {
        #if DEBUG
        let debugConfig = DebugLaunchConfig.current
        let client = debugConfig.makeClient()
        #else
        let client = ASMRClient()
        #endif
        let narrationSettings = AINarrationSettings()
        let source = WorkSource(client: client, library: .shared)
        let browser = WorksBrowserState(client: client, catalog: PlaylistCatalog(client: client))
        let player = WorkAudioPlayer(
            source: source,
            narrationSettings: narrationSettings,
            subtitlePreviewProvider: { localWorkID, track in
                await AISubtitleStore.shared.loadPreviewIfAvailable(localWorkID: localWorkID, track: track)
            }
        )
        AISubtitleStore.shared.onSubtitleEvent = { [weak player] event in
            player?.handleSubtitleEvent(event)
        }
        AISubtitleStore.shared.isAudioPlaybackActiveProvider = { [weak player] in
            player?.playbackState.wantsPlayback ?? false
        }
        player.onPlaybackIntentChanged = { AISubtitleStore.shared.handlePlaybackStateChanged(wantsPlayback: $0) }
        self.client = client
        self.source = source
        self.narrationSettings = narrationSettings
        self.diagnosticLogService = .shared
        self.browser = browser
        self.player = player
        self.auth = AuthSession(client: client)
        #if DEBUG
        self.debugInitialState = debugConfig.configureInitialState(player: player)
        #endif
    }
}

@main
struct WisimiApp: App {
    @UIApplicationDelegateAdaptor(WisimiAppDelegate.self) private var appDelegate
    @State private var runtime = WisimiAppRuntime()

    var body: some Scene {
        WindowGroup {
            WorksListView(runtime: runtime)
        }
    }
}

final class WisimiAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        if identifier == DownloadStore.sessionIdentifier {
            DownloadStore.shared.backgroundCompletion = completionHandler
        } else if identifier == BackgroundAIRequestTransport.sessionIdentifier {
            let store = AISubtitleStore.shared
            BackgroundAIRequestTransport.shared.attachBackgroundCompletion(store: store, completionHandler)
        } else {
            completionHandler()
        }
    }
}
