import Testing
import UIKit
@testable import Wisimi

@MainActor
struct SubtitleBackgroundTests {
    private final class Application: BackgroundTaskApplication {
        var applicationState: UIApplication.State = .background
        var requests: [@MainActor @Sendable () -> Void] = []
        var ended: [UIBackgroundTaskIdentifier] = []

        func beginBackgroundTask(
            withName _: String?,
            expirationHandler handler: (@MainActor @Sendable () -> Void)?
        ) -> UIBackgroundTaskIdentifier {
            if let handler { requests.append(handler) }
            return requests.count == 1 ? .invalid : UIBackgroundTaskIdentifier(rawValue: requests.count)
        }

        func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) {
            ended.append(identifier)
        }
    }

    @Test func rejectedGraceWindowCanRetryAndLateExpiryEndsOnlyItsOwnTaskOnce() async throws {
        let app = Application()
        let executor = IOSAISubtitleBackgroundExecutor(application: app)
        var expired = 0
        func start() {
            executor.beginRun(
                title: "track", subtitle: "processing", isAudioPlaybackActive: { false },
                shouldSuspendOnExpire: { true }, onExpire: { expired += 1 }
            )
        }
        start()
        executor.ensureGraceWindowIfNeeded()
        try #require(app.requests.count == 2)
        executor.endRun(success: true)
        start()
        app.requests[1]()
        app.requests[2]()
        try await waitUntil { expired == 1 }
        executor.endRun(success: false)
        #expect(app.ended.map(\.rawValue) == [2, 3])
        #expect(expired == 1)
    }
}
