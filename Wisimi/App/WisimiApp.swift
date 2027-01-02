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
    let playerPaletteStore: AmbientArtworkPaletteStore
    #if DEBUG
    let debugInitialState: DebugLaunchConfig.InitialState
    #endif

    init(
        client: ASMRClient? = nil,
        player: WorkAudioPlayer? = nil,
        playerPaletteStore: AmbientArtworkPaletteStore = AmbientArtworkPaletteStore()
    ) {
        #if DEBUG
        let debugConfig = DebugLaunchConfig.current
        let resolvedClient = client ?? debugConfig.makeClient()
        #else
        let resolvedClient = client ?? ASMRClient()
        #endif
        let narrationSettings = player?.narrationSettings ?? AINarrationSettings()
        let source = player?.source ?? WorkSource(client: resolvedClient, library: .shared)
        let browser = WorksBrowserState(client: resolvedClient, catalog: PlaylistCatalog(client: resolvedClient))
        let resolvedPlayer = player ?? WorkAudioPlayer(
            source: source,
            narrationSettings: narrationSettings,
            subtitlePreviewProvider: { localWorkID, track in
                await AISubtitleStore.shared.loadPreviewIfAvailable(localWorkID: localWorkID, track: track)
            }
        )
        AISubtitleStore.shared.onSubtitleEvent = { [weak resolvedPlayer] event in
            resolvedPlayer?.handleSubtitleEvent(event)
        }
        AISubtitleStore.shared.isAudioPlaybackActiveProvider = { [weak resolvedPlayer] in
            resolvedPlayer?.playbackState.wantsPlayback ?? false
        }
        resolvedPlayer.onPlaybackIntentChanged = { AISubtitleStore.shared.handlePlaybackStateChanged(wantsPlayback: $0) }
        self.client = resolvedClient
        self.source = source
        self.narrationSettings = narrationSettings
        self.diagnosticLogService = .shared
        self.browser = browser
        self.player = resolvedPlayer
        self.auth = AuthSession(client: resolvedClient)
        self.playerPaletteStore = playerPaletteStore
        #if DEBUG
        self.debugInitialState = debugConfig.configureInitialState(player: resolvedPlayer)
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
