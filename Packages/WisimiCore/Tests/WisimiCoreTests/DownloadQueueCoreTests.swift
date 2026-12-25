import Foundation
import Testing
@testable import WisimiCore

private struct TestQueueItem: DownloadQueueItem, Equatable {
    let id: UUID
    let workID: Int
    let localWorkID: UUID
    var state: DownloadEntryState
    var received: Int64 = 0
    var expected: Int64 = 0
}

@Suite("DownloadQueueCore")
struct DownloadQueueCoreTests {
    @Test
    func pathSanitizationAndKeyDeterminism() {
        let k1 = DownloadQueueCore.entryKey(workID: 42, identity: "01.mp3")
        let k2 = DownloadQueueCore.entryKey(workID: 42, identity: "01.mp3")
        let k3 = DownloadQueueCore.entryKey(workID: 43, identity: "01.mp3")
        #expect(k1 == k2)
        #expect(k1 != k3)
        #expect(k1.count == 64)

        var used: Set<String> = []
        #expect(DownloadQueueCore.sanitizedPathComponent("a/b.mp3", used: &used) == "a_b.mp3")
        #expect(DownloadQueueCore.sanitizedPathComponent("a/b.mp3", used: &used) == "a_b (2).mp3")
        #expect(DownloadQueueCore.sanitizedPathComponent("folder/file", used: &used) == "folder_file")
        #expect(DownloadQueueCore.sanitizedPathComponent("..", used: &used) == "_")

        #expect(DownloadQueueCore.isRootCoverFilename("Cover.WEBP"))
        #expect(!DownloadQueueCore.isRootCoverFilename("images/cover.jpg"))
        #expect(DownloadQueueCore.safeCoverExtension(from: URL(string: "https://example.com/a.webp")!) == "webp")
        #expect(DownloadQueueCore.safeCoverExtension(from: URL(string: "https://example.com/a.exe")!) == "jpg")
        #expect(DownloadQueueCore.itemProgress(received: -5, expected: 100) == 0)
        #expect(DownloadQueueCore.itemProgress(received: 150, expected: 100) == 1)
    }

    @Test
    func queueTransitionsAndCompletionValidation() {
        let workA = UUID()
        let workB = UUID()
        let id1 = UUID()
        let id2 = UUID()
        let id3 = UUID()

        var items = [
            TestQueueItem(id: id1, workID: 1, localWorkID: workA, state: .downloading, received: 50, expected: 100),
            TestQueueItem(id: id2, workID: 1, localWorkID: workA, state: .paused, received: 25, expected: 100),
            TestQueueItem(id: id3, workID: 2, localWorkID: workB, state: .downloading, received: 10, expected: 100)
        ]

        #expect(DownloadQueueCore.aggregateProgress(for: []) == nil)
        #expect(DownloadQueueCore.aggregateProgress(for: [(0, 0)]) == nil)
        #expect(DownloadQueueCore.itemProgress(received: 0, expected: 0) == nil)
        #expect(DownloadEntryState.downloading.title == "下载中")
        #expect(DownloadEntryState.paused.symbol == "pause.circle")
        #expect(DownloadEntryState.completed.title == "已下载")
        #expect(DownloadEntryState.failed.symbol == "exclamationmark.circle")
        #expect(!DownloadCompletionError.emptyFile.userMessage.isEmpty)
        #expect(!DownloadCompletionError.sizeMismatch(expected: 2, actual: 1).userMessage.isEmpty)

        #expect(DownloadQueueCore.aggregateProgress(for: items.map { ($0.received, $0.expected) }) == 0.2833333333333333)
        #expect(DownloadQueueCore.pause(id: id1, in: &items) == 0)
        #expect(items[0].state == .paused)
        #expect(DownloadQueueCore.pause(id: id1, in: &items) == nil)
        #expect(DownloadQueueCore.resume(id: id1, in: &items) == 0)
        #expect(DownloadQueueCore.resume(id: id1, in: &items) == nil)
        #expect(DownloadQueueCore.pause(id: id1, in: &items) == 0)

        let resumedWorkA = DownloadQueueCore.resumeAll(localWorkID: workA, in: &items)
        #expect(resumedWorkA == [0, 1])
        #expect(items[0].state == .downloading)
        #expect(items[1].state == .downloading)

        let pausedWorkA = DownloadQueueCore.pauseAll(localWorkID: workA, in: &items)
        #expect(pausedWorkA == [0, 1])
        #expect(items[2].state == .downloading)

        #expect(DownloadQueueCore.resume(id: id2, in: &items) == 1)
        #expect(items[1].state == .downloading)

        #expect(throws: DownloadCompletionError.emptyFile) {
            try DownloadQueueCore.validateDownloadedFileSize(0, expectedTrackSize: 10)
        }
        #expect(throws: DownloadCompletionError.sizeMismatch(expected: 100, actual: 50)) {
            try DownloadQueueCore.validateDownloadedFileSize(50, expectedTrackSize: 100)
        }
        #expect((try? DownloadQueueCore.validateDownloadedFileSize(100, expectedTrackSize: 100)) == 100)
    }

    @Test
    func randomizedQueueOperationsAndProgressInvariants() {
        let allStates: [DownloadEntryState] = [.downloading, .paused, .completed, .failed]
        var prng = DeterministicPRNG(seed: 0xD00D_10AD_0002)

        for _ in 0..<25 {
            let workIDs = [UUID(), UUID()]
            var items: [TestQueueItem] = (0..<prng.nextInt(in: 2...12)).map { idx in
                let expected = Int64(prng.nextInt(in: 0...10_000))
                let received = Int64(prng.nextInt(in: -50...12_000))
                return TestQueueItem(
                    id: UUID(),
                    workID: idx + 1,
                    localWorkID: workIDs[prng.nextInt(in: 0...1)],
                    state: allStates[prng.nextInt(in: 0...(allStates.count - 1))],
                    received: received,
                    expected: expected
                )
            }

            for _ in 0..<30 {
                let targetIndex = prng.nextInt(in: 0...(items.count - 1))
                let targetID = items[targetIndex].id
                let workID = workIDs[prng.nextInt(in: 0...1)]
                let snapshotBefore = items

                switch prng.nextInt(in: 0...3) {
                case 0:
                    let changedAt = DownloadQueueCore.pause(id: targetID, in: &items)
                    if snapshotBefore[targetIndex].state == .downloading {
                        #expect(changedAt == targetIndex)
                        #expect(items[targetIndex].state == .paused)
                        #expect(DownloadQueueCore.pause(id: targetID, in: &items) == nil)
                    } else {
                        #expect(changedAt == nil)
                    }
                case 1:
                    let changedIndices = DownloadQueueCore.pauseAll(localWorkID: workID, in: &items)
                    let expected = snapshotBefore.indices.filter {
                        snapshotBefore[$0].localWorkID == workID && snapshotBefore[$0].state == .downloading
                    }
                    #expect(changedIndices == expected)
                    #expect(DownloadQueueCore.pauseAll(localWorkID: workID, in: &items).isEmpty)
                    for idx in items.indices where snapshotBefore[idx].localWorkID != workID {
                        #expect(items[idx].state == snapshotBefore[idx].state)
                    }
                case 2:
                    let changedAt = DownloadQueueCore.resume(id: targetID, in: &items)
                    if snapshotBefore[targetIndex].state == .paused {
                        #expect(changedAt == targetIndex)
                        #expect(items[targetIndex].state == .downloading)
                        #expect(DownloadQueueCore.resume(id: targetID, in: &items) == nil)
                    } else {
                        #expect(changedAt == nil)
                    }
                default:
                    let changedIndices = DownloadQueueCore.resumeAll(localWorkID: workID, in: &items)
                    let expected = snapshotBefore.indices.filter {
                        snapshotBefore[$0].localWorkID == workID && snapshotBefore[$0].state == .paused
                    }
                    #expect(changedIndices == expected)
                    #expect(DownloadQueueCore.resumeAll(localWorkID: workID, in: &items).isEmpty)
                    for idx in items.indices where snapshotBefore[idx].localWorkID != workID {
                        #expect(items[idx].state == snapshotBefore[idx].state)
                    }
                }

                #expect(items.map(\.id) == snapshotBefore.map(\.id))

                for item in items {
                    let itemFraction = DownloadQueueCore.itemProgress(received: item.received, expected: item.expected)
                    if item.expected <= 0 {
                        #expect(itemFraction == nil)
                    } else if let itemFraction {
                        #expect(itemFraction >= 0 && itemFraction <= 1)
                    } else {
                        Issue.record("Expected non-nil itemProgress when expected > 0")
                    }
                }

                let aggregate = DownloadQueueCore.aggregateProgress(for: items.map { ($0.received, $0.expected) })
                if items.isEmpty || !items.allSatisfy({ $0.expected > 0 }) {
                    #expect(aggregate == nil)
                } else if let aggregate {
                    #expect(aggregate >= 0 && aggregate <= 1)
                } else {
                    Issue.record("Expected non-nil aggregateProgress when all items have expected > 0")
                }
            }
        }
    }

    @Test
    func sanitizedPathComponentNeverCollides() {
        let samples = ["..", ".", "a/b.mp3", "dir:file?.wav", "track", "folder/sub/track.flac", ""]
        var prng = DeterministicPRNG(seed: 0x5A17_F11E_0003)
        var used: Set<String> = []
        var outputs: [String] = []

        for _ in 0..<80 {
            let candidate = samples[prng.nextInt(in: 0...(samples.count - 1))]
            let sanitized = DownloadQueueCore.sanitizedPathComponent(candidate, used: &used)
            #expect(!sanitized.isEmpty)
            #expect(sanitized != "." && sanitized != "..")
            #expect(!sanitized.contains("/"))
            outputs.append(sanitized)
        }

        #expect(Set(outputs).count == outputs.count)
    }

    @Test
    func sanitizedPathComponentDeduplicatesCaseInsensitively() {
        var used: Set<String> = []
        let first = DownloadQueueCore.sanitizedPathComponent("Track.mp3", used: &used)
        let second = DownloadQueueCore.sanitizedPathComponent("track.mp3", used: &used)
        let third = DownloadQueueCore.sanitizedPathComponent("TRACK.MP3", used: &used)

        #expect(first == "Track.mp3")
        #expect(second.lowercased() != first.lowercased())
        #expect(third.lowercased() != first.lowercased())
        #expect(third.lowercased() != second.lowercased())

        var folders: Set<String> = []
        let f1 = DownloadQueueCore.sanitizedPathComponent("Bonus", used: &folders)
        let f2 = DownloadQueueCore.sanitizedPathComponent("bonus", used: &folders)
        #expect(f1.lowercased() != f2.lowercased())
    }
}
