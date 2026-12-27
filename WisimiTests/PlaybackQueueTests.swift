import Foundation
import Testing
@testable import Wisimi
import WisimiCore

@Suite("Playback Queue & Controls", .serialized)
@MainActor
struct PlaybackQueueTests {
    private static func makeTrack(id: String, title: String, subtitleURL: URL? = nil) throws -> TrackNode {
        if let subtitleURL {
            let json = """
            {"id":"\(id)","title":"\(title)","type":"text","mediaStreamUrl":"\(subtitleURL.absoluteString)"}
            """
            return try JSONDecoder().decode(TrackNode.self, from: Data(json.utf8))
        }
        let json = """
        {"id":"\(id)","title":"\(title)","type":"audio","mediaStreamUrl":"file:///tmp/\(id).mp3","duration":120}
        """
        return try JSONDecoder().decode(TrackNode.self, from: Data(json.utf8))
    }

    private static func makeFolder(id: String, title: String, children: [TrackNode]) throws -> TrackNode {
        let childrenData = try JSONEncoder().encode(children)
        let childrenJSON = String(data: childrenData, encoding: .utf8) ?? "[]"
        let json = """
        {"id":"\(id)","title":"\(title)","type":"folder","children":\(childrenJSON)}
        """
        return try JSONDecoder().decode(TrackNode.self, from: Data(json.utf8))
    }

    private static func makeWork(id: Int, title: String, circle: String) -> WorkPresentation {
        WorkPresentation(
            reference: .asmrOne(id),
            title: title,
            circle: circle,
            duration: 240,
            rating: nil,
            sales: nil,
            catalogCode: nil,
            hasSubtitle: false,
            coverURL: URL(string: "https://example.com/\(id).jpg"),
            tags: [],
            voiceActors: []
        )
    }

    private static func makeIsolatedPlayer() -> (player: WorkAudioPlayer, defaults: UserDefaults, suite: String) {
        let suite = "wisimi.queue-test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let snapshotStore = PlaybackSnapshotStore(defaults: defaults, key: "snapshot")
        let source = WorkSource(client: makeStubClient(), library: .shared)
        let player = WorkAudioPlayer(
            source: source,
            narrationSettings: AINarrationSettings(),
            snapshotStore: snapshotStore
        )
        return (player, defaults, suite)
    }

    @Test func crossWorkQueuePreservesContextAndSupportsReorderRemoveClear() throws {
        let (player, defaults, suite) = Self.makeIsolatedPlayer()
        defer { defaults.removePersistentDomain(forName: suite) }

        let workA = Self.makeWork(id: 101, title: "作品A", circle: "社团A")
        let workB = Self.makeWork(id: 202, title: "作品B", circle: "社团B")
        let a1 = try Self.makeTrack(id: "a1", title: "01_第一幕")
        let aSub = try Self.makeTrack(id: "a1-sub", title: "01_第一幕.vtt", subtitleURL: URL(string: "file:///tmp/01.vtt"))
        let a2 = try Self.makeTrack(id: "a2", title: "02_第二幕")
        let b1 = try Self.makeTrack(id: "b1", title: "B1_特典")
        let bSub = try Self.makeTrack(id: "b1-sub", title: "B1_特典.vtt", subtitleURL: URL(string: "file:///tmp/b1.vtt"))
        let bFolder = try Self.makeFolder(id: "bf", title: "特典文件夹", children: [b1, bSub])

        player.play(queue: [a1, a2], start: a1, siblings: [a1, aSub, a2], work: workA)
        #expect(player.queueItems.count == 2)
        #expect(player.workTitle == "作品A")
        #expect(player.currentTrackMatchingSubtitleURL?.lastPathComponent == "01.vtt")

        player.enqueueNext(nodes: [bFolder], siblings: [bFolder], work: workB)
        #expect(player.queueItems.map(\.track.id) == [a1.id, b1.id, a2.id])
        #expect(player.queueItems[1].workTitle == "作品B")
        #expect(player.queueItems[1].siblings.contains(where: { $0.id == bSub.id }))

        player.jumpToQueueItem(id: player.queueItems[1].id)
        #expect(player.currentIndex == 1)
        #expect(player.workTitle == "作品B")
        #expect(player.circleName == "社团B")
        #expect(player.currentTrackMatchingSubtitleURL?.lastPathComponent == "b1.vtt")

        // Move a2 (index 2) before b1 (index 1)
        player.moveQueueItems(fromOffsets: IndexSet(integer: 2), toOffset: 1)
        #expect(player.queueItems.map(\.track.id) == [a1.id, a2.id, b1.id])
        #expect(player.currentIndex == 2)

        player.removeQueueItem(id: player.queueItems[0].id)
        #expect(player.queueItems.map(\.track.id) == [a2.id, b1.id])
        #expect(player.currentIndex == 1)

        player.pauseCurrent()
    }

    @Test func repeatModePersistenceSkipAndEndOfTrackPrecedence() throws {
        let suite = "wisimi.repeat-test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PlaybackSnapshotStore(defaults: defaults, key: "snapshot")
        let source = WorkSource(client: makeStubClient(), library: .shared)
        let player = WorkAudioPlayer(source: source, narrationSettings: AINarrationSettings(), snapshotStore: store)

        #expect(player.repeatMode == .sequential)
        player.cycleRepeatMode()
        #expect(player.repeatMode == .singleTrack)

        let restoredPlayer = WorkAudioPlayer(source: source, narrationSettings: AINarrationSettings(), snapshotStore: store)
        #expect(restoredPlayer.repeatMode == .singleTrack)

        let work = Self.makeWork(id: 303, title: "测试作品", circle: "测试社团")
        let t1 = try Self.makeTrack(id: "t1", title: "01.mp3")
        let t2 = try Self.makeTrack(id: "t2", title: "02.mp3")
        restoredPlayer.play(queue: [t1, t2], start: t1, siblings: [t1, t2], work: work)

        restoredPlayer.skipForward(seconds: 15)
        #expect(restoredPlayer.position == 15)
        restoredPlayer.skipBackward(seconds: 15)
        #expect(restoredPlayer.position == 0)

        // Single track repeat keeps index at 0 on trackDidEnd
        restoredPlayer.trackDidEnd()
        #expect(restoredPlayer.currentIndex == 0)

        // Sleep timer .endOfTrack overrides singleTrack repeat
        restoredPlayer.setSleepTimer(.endOfTrack)
        restoredPlayer.trackDidEnd()
        #expect(restoredPlayer.sleepTimer == .off)
        #expect(restoredPlayer.playbackState == .paused)
    }

    @Test func perWorkProgressFlushesResumesAndAutoClears() throws {
        let (player, defaults, suite) = Self.makeIsolatedPlayer()
        defer { defaults.removePersistentDomain(forName: suite) }

        let workA = Self.makeWork(id: 501, title: "作品甲", circle: "社团甲")
        let workB = Self.makeWork(id: 502, title: "作品乙", circle: "社团乙")
        let a1 = try Self.makeTrack(id: "a1", title: "01_序曲.mp3")
        let a2 = try Self.makeTrack(id: "a2", title: "02_本篇.mp3")
        let aFolder = try Self.makeFolder(id: "af", title: "正篇", children: [a1, a2])
        let b1 = try Self.makeTrack(id: "b1", title: "B1_开始.mp3")

        // Play Work A inside nested folder, advance to 45s, then switch to Work B
        player.play(queue: [a1, a2], start: a1, siblings: [a1, a2], work: workA, onlineWorkID: 501)
        player.updatePlaybackProgress(position: 45, duration: 120)
        #expect(player.isActiveWork(onlineWorkID: 501, localWorkID: nil))

        player.play(queue: [b1], start: b1, siblings: [b1], work: workB, onlineWorkID: 502)
        #expect(!player.isActiveWork(onlineWorkID: 501, localWorkID: nil))
        let savedA = try #require(player.savedWorkProgress(onlineWorkID: 501, localWorkID: nil))
        #expect(savedA.trackID == a1.id)
        #expect(savedA.position == 45)
        #expect(savedA.duration == 120)

        // Switching to a local representation that shares onlineWorkID marks it active and resolves by title fallback
        let localID = UUID()
        let localA1 = try Self.makeTrack(id: "local-path-01", title: "01_序曲.mp3")
        let localWork = WorkPresentation(
            reference: .local(localID),
            title: "作品甲",
            circle: "社团甲",
            duration: 240,
            rating: nil,
            sales: nil,
            catalogCode: nil,
            hasSubtitle: false,
            coverURL: nil,
            tags: [],
            voiceActors: []
        )
        let didResume = player.resumeWork(tracks: [aFolder.children != nil ? localA1 : localA1], work: localWork, onlineWorkID: 501, progress: savedA)
        #expect(didResume)
        #expect(player.isActiveWork(onlineWorkID: 501, localWorkID: nil))
        #expect(player.isActiveWork(onlineWorkID: nil, localWorkID: localID))
        #expect(player.currentTrack?.id == localA1.id)

        // Nested folder resolution works directly when original folder hierarchy is passed
        player.play(queue: [b1], start: b1, siblings: [b1], work: workB, onlineWorkID: 502)
        let savedFromLocal = try #require(player.savedWorkProgress(onlineWorkID: 501, localWorkID: localID))
        #expect(player.resumeWork(tracks: [aFolder], work: workA, onlineWorkID: 501, progress: savedFromLocal))
        #expect(player.currentTrack?.id == a1.id)

        // Completing final track of Work A in a cross-work queue clears Work A's saved breakpoint automatically
        player.appendToQueue(nodes: [b1], siblings: [b1], work: workB, onlineWorkID: 502)
        player.jumpToQueueItem(id: player.queueItems[1].id) // jump to a2 (final track of Work A)
        player.updatePlaybackProgress(position: 118, duration: 120)
        player.trackDidEnd()
        #expect(player.workReference == .asmrOne(502))
        #expect(player.savedWorkProgress(onlineWorkID: 501, localWorkID: localID) == nil)

        // End-of-track sleep timer on final track of current work also clears progress
        player.updatePlaybackProgress(position: 50, duration: 120)
        player.savePlayback(force: true)
        #expect(player.savedWorkProgress(onlineWorkID: 502, localWorkID: nil) != nil)
        player.setSleepTimer(.endOfTrack)
        player.trackDidEnd()
        #expect(player.savedWorkProgress(onlineWorkID: 502, localWorkID: nil) == nil)

        // Removing local track or entire local work clears matching shared checkpoint
        player.play(queue: [localA1], start: localA1, siblings: [localA1], work: localWork, onlineWorkID: 501)
        player.updatePlaybackProgress(position: 35, duration: 120)
        player.savePlayback(force: true)
        #expect(player.savedWorkProgress(onlineWorkID: 501, localWorkID: localID) != nil)
        player.removeLocalWorkFromPlayback(localID, onlineWorkID: 501, trackID: "non-matching", trackTitle: nil)
        #expect(player.savedWorkProgress(onlineWorkID: 501, localWorkID: localID) != nil)
        player.removeLocalWorkFromPlayback(localID, onlineWorkID: 501, trackID: localA1.id, trackTitle: localA1.title)
        #expect(player.savedWorkProgress(onlineWorkID: 501, localWorkID: localID) == nil)
    }

    @Test func trackCompletionDoesNotRewriteUnknownDurationOrEarlyEndedWorkProgress() throws {
        let (player, defaults, suite) = Self.makeIsolatedPlayer()
        defer { defaults.removePersistentDomain(forName: suite) }

        let unknownDurationJSON = """
        {"id":"u1","title":"unknown.mp3","type":"audio","mediaStreamUrl":"file:///tmp/u1.mp3"}
        """
        let u1 = try JSONDecoder().decode(TrackNode.self, from: Data(unknownDurationJSON.utf8))
        let workU = Self.makeWork(id: 601, title: "未知时长作品", circle: "社团U")

        // Completing a track with duration == nil at end of queue must keep progress cleared
        player.play(queue: [u1], start: u1, siblings: [u1], work: workU, onlineWorkID: 601)
        player.updatePlaybackProgress(position: 40, duration: 0)
        player.savePlayback(force: true)
        #expect(player.savedWorkProgress(onlineWorkID: 601, localWorkID: nil) != nil)
        player.trackDidEnd()
        #expect(player.savedWorkProgress(onlineWorkID: 601, localWorkID: nil) == nil)

        // Completing a work with metadata duration >> position before advancing to next queued work must not resurrect progress
        let workM = Self.makeWork(id: 602, title: "虚高时长作品", circle: "社团M")
        let workNext = Self.makeWork(id: 603, title: "下一作品", circle: "社团N")
        let m1 = try Self.makeTrack(id: "m1", title: "m1.mp3")
        let n1 = try Self.makeTrack(id: "n1", title: "n1.mp3")

        player.play(queue: [m1], start: m1, siblings: [m1], work: workM, onlineWorkID: 602)
        player.enqueueNext(nodes: [n1], siblings: [n1], work: workNext, onlineWorkID: 603)
        player.updatePlaybackProgress(position: 50, duration: 120)
        player.savePlayback(force: true)
        #expect(player.savedWorkProgress(onlineWorkID: 602, localWorkID: nil) != nil)

        player.trackDidEnd()
        #expect(player.workReference == .asmrOne(603))
        #expect(player.savedWorkProgress(onlineWorkID: 602, localWorkID: nil) == nil)

        // End-of-track sleep timer on an unknown-duration track must likewise keep progress cleared
        player.play(queue: [u1], start: u1, siblings: [u1], work: workU, onlineWorkID: 601)
        player.updatePlaybackProgress(position: 42, duration: 0)
        player.savePlayback(force: true)
        player.setSleepTimer(.endOfTrack)
        player.trackDidEnd()
        #expect(player.savedWorkProgress(onlineWorkID: 601, localWorkID: nil) == nil)
    }

    @Test func clearUpcomingQueueItemsHandlesEmptySingleMiddleAndEndStates() throws {
        let (player, defaults, suite) = Self.makeIsolatedPlayer()
        defer { defaults.removePersistentDomain(forName: suite) }

        // 1. Empty queue is a safe no-op
        #expect(player.queueItems.isEmpty)
        player.clearUpcomingQueueItems()
        #expect(player.queueItems.isEmpty)
        #expect(player.currentIndex == 0)
        #expect(player.currentTrack == nil)

        let work = Self.makeWork(id: 701, title: "待播测试作品", circle: "测试社团")
        let t1 = try Self.makeTrack(id: "q1", title: "01_序章.mp3")
        let t2 = try Self.makeTrack(id: "q2", title: "02_本篇.mp3")
        let t3 = try Self.makeTrack(id: "q3", title: "03_尾声.mp3")
        let t4 = try Self.makeTrack(id: "q4", title: "04_特典.mp3")

        // 2. Single-item queue keeps current item untouched
        player.play(queue: [t1], start: t1, siblings: [t1], work: work)
        player.updatePlaybackProgress(position: 33, duration: 120, state: .playing)
        let singleID = player.queueItems[0].id
        player.clearUpcomingQueueItems()
        #expect(player.queueItems.map(\.id) == [singleID])
        #expect(player.currentIndex == 0)
        #expect(player.currentTrack?.id == t1.id)
        #expect(player.position == 33)
        #expect(player.playbackState == .playing)

        // 3. Multi-item queue with current item in middle keeps history + current, drops upcoming, preserves state
        player.play(queue: [t1, t2, t3, t4], start: t2, siblings: [t1, t2, t3, t4], work: work)
        player.updatePlaybackProgress(position: 48, duration: 120, state: .playing)
        player.setNarrationState(.enabled)
        let expectedKeptIDs = [player.queueItems[0].id, player.queueItems[1].id]

        player.clearUpcomingQueueItems()
        #expect(player.queueItems.map(\.id) == expectedKeptIDs)
        #expect(player.queueItems.map(\.track.id) == [t1.id, t2.id])
        #expect(player.currentIndex == 1)
        #expect(player.currentTrack?.id == t2.id)
        #expect(player.position == 48)
        #expect(player.playbackState == .playing)
        #expect(player.narrationState == .enabled)

        // 4. Current item at end is a safe no-op
        player.clearUpcomingQueueItems()
        #expect(player.queueItems.map(\.id) == expectedKeptIDs)
        #expect(player.currentIndex == 1)
        #expect(player.currentTrack?.id == t2.id)

        player.play(queue: [t1, t2, t3], start: t3, siblings: [t1, t2, t3], work: work)
        let endQueueIDs = player.queueItems.map(\.id)
        player.clearUpcomingQueueItems()
        #expect(player.queueItems.map(\.id) == endQueueIDs)
        #expect(player.currentIndex == 2)
        #expect(player.currentTrack?.id == t3.id)

        player.pauseCurrent()
    }

    @Test func moveQueueItemsIgnoresOutOfBoundsOffsetsSafely() throws {
        let (player, defaults, suite) = Self.makeIsolatedPlayer()
        defer { defaults.removePersistentDomain(forName: suite) }

        let work = Self.makeWork(id: 702, title: "越界测试作品", circle: "测试社团")
        let t1 = try Self.makeTrack(id: "m1", title: "01.mp3")
        let t2 = try Self.makeTrack(id: "m2", title: "02.mp3")
        let t3 = try Self.makeTrack(id: "m3", title: "03.mp3")

        player.play(queue: [t1, t2, t3], start: t1, siblings: [t1, t2, t3], work: work)
        let originalIDs = player.queueItems.map(\.id)

        // All stale out-of-range offsets must no-op without trapping
        player.moveQueueItems(fromOffsets: IndexSet(integer: 3), toOffset: 1)
        #expect(player.queueItems.map(\.id) == originalIDs)
        #expect(player.currentIndex == 0)

        // Mixed valid + stale offsets move only valid items safely
        player.moveQueueItems(fromOffsets: IndexSet([2, 99]), toOffset: 1)
        #expect(player.queueItems.map(\.track.id) == [t1.id, t3.id, t2.id])
        #expect(player.currentIndex == 0)

        player.pauseCurrent()
    }
}
