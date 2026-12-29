import Foundation
import Observation
import Testing
import WisimiCore
import os
@testable import Wisimi

@MainActor
struct DownloadProgressTests {
    @Test func throttlesEachTransferIndependentlyAndAlwaysDeliversCompletion() {
        let throttle = DownloadProgressThrottle()
        let first = UUID()
        let second = UUID()
        #expect(throttle.accept(first, completed: false, now: 1))
        #expect(!throttle.accept(first, completed: false, now: 1.2))
        #expect(throttle.accept(second, completed: false, now: 1.2))
        #expect(throttle.accept(first, completed: false, now: 1.25))
        #expect(throttle.accept(first, completed: true, now: 1.26))
        throttle.reset(second)
        #expect(throttle.accept(second, completed: false, now: 1.26))
    }

    @Test func transferProgressInvalidatesSummaryButNotCardBadge() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = DownloadStore(directory: directory, configuration: .ephemeral)
        defer {
            store.closeForCheck()
            try? FileManager.default.removeItem(at: directory)
        }
        try await waitUntil { store.isReady }
        let localID = UUID()
        let id = UUID()
        let track = TrackNode(type: "audio", title: "1.mp3", hash: nil, duration: nil, children: nil,
                              mediaStreamUrl: nil, mediaDownloadUrl: nil, size: nil)
        store.entries = [DownloadEntry(id: id, key: "1", workID: 1, localWorkID: localID, trackID: track.id,
                                       track: track, relativePath: track.title, state: .downloading)]
        let badgeChanged = OSAllocatedUnfairLock(initialState: false)
        let progressChanged = OSAllocatedUnfairLock(initialState: false)
        let badge = withObservationTracking {
            store.cardBadge(forLocalWork: localID)
        } onChange: {
            badgeChanged.withLock { $0 = true }
        }
        #expect(badge?.text == "下载中 0/1")
        withObservationTracking {
            _ = store.summary(forLocalWork: localID)?.progress
        } onChange: {
            progressChanged.withLock { $0 = true }
        }

        let task = store.session.downloadTask(with: directory)
        task.taskDescription = id.uuidString
        store.urlSession(store.session, downloadTask: task, didWriteData: 64,
                         totalBytesWritten: 64, totalBytesExpectedToWrite: 128)
        try await waitUntil { store.entries.first?.received == 64 }
        #expect(store.summary(forLocalWork: localID)?.progress == 0.5)
        #expect(progressChanged.withLock { $0 })
        #expect(!badgeChanged.withLock { $0 })

        store.entries[0].state = .paused
        #expect(badgeChanged.withLock { $0 })
        #expect(store.cardBadge(forLocalWork: localID)?.text == "已暂停 0/1")
        store.entries.removeAll()
        #expect(store.cardBadge(forLocalWork: localID) == nil)
    }
}
