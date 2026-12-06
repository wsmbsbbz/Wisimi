import Foundation
import Testing
@testable import WisimiCore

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
            DownloadQueueItemSnapshot(id: id1, workID: 1, localWorkID: workA, state: .downloading, received: 50, expected: 100),
            DownloadQueueItemSnapshot(id: id2, workID: 1, localWorkID: workA, state: .paused, received: 25, expected: 100),
            DownloadQueueItemSnapshot(id: id3, workID: 2, localWorkID: workB, state: .downloading, received: 10, expected: 100)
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
}
