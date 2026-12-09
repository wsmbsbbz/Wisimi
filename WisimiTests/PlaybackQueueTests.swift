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

        player.clearUpcomingQueue()
        #expect(player.queueItems.map(\.track.id) == [b1.id])
        #expect(player.currentIndex == 0)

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
}
