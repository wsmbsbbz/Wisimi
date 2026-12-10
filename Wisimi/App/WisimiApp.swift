import SwiftUI

@main
struct WisimiApp: App {
    @UIApplicationDelegateAdaptor(WisimiAppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            WorksListView()
        }
    }
}

final class WisimiAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        if identifier == DownloadStore.sessionIdentifier {
            DownloadStore.shared.backgroundCompletion = completionHandler
        } else if identifier == BackgroundOpenRouterTransport.sessionIdentifier {
            BackgroundOpenRouterTransport.shared.attachBackgroundCompletion(completionHandler)
        } else {
            completionHandler()
        }
    }
}
