import Foundation
import Testing
@testable import Wisimi
import WisimiCore

@Suite("DownloadSummary Progress Scope")
struct DownloadSummaryProgressTests {
    private static let sampleTrack = TrackNode(
        type: "audio",
        title: "01.mp3",
        hash: "01.mp3",
        duration: nil,
        children: nil,
        mediaStreamUrl: nil,
        mediaDownloadUrl: nil,
        size: nil
    )

    private func makeEntry(
        localWorkID: UUID,
        state: DownloadEntry.State,
        received: Int64,
        expected: Int64,
        workID: Int = 1
    ) -> DownloadEntry {
        DownloadEntry(
            id: UUID(),
            key: UUID().uuidString,
            workID: workID,
            localWorkID: localWorkID,
            trackID: "01.mp3",
            track: Self.sampleTrack,
            relativePath: "01.mp3",
            state: state,
            received: received,
            expected: expected
        )
    }

    @Test
    func largeCompletedLibraryDoesNotSkewNewZeroPercentDownload() {
        let historicalWorkA = UUID()
        let historicalWorkB = UUID()
        let activeWork = UUID()
        let fiveGB: Int64 = 5_000_000_000
        let hundredMB: Int64 = 100_000_000

        let startingEntries = [
            makeEntry(localWorkID: historicalWorkA, state: .completed, received: fiveGB, expected: fiveGB, workID: 1),
            makeEntry(localWorkID: historicalWorkB, state: .completed, received: fiveGB, expected: fiveGB, workID: 2),
            makeEntry(localWorkID: activeWork, state: .downloading, received: 0, expected: hundredMB, workID: 3)
        ]
        let startingSummary = DownloadSummary(entries: startingEntries)
        #expect(startingSummary.hasUnfinished)
        #expect(startingSummary.unfinishedWorkCount == 1)
        #expect(startingSummary.progress == 0.0)

        let halfwayEntries = [
            makeEntry(localWorkID: historicalWorkA, state: .completed, received: fiveGB, expected: fiveGB, workID: 1),
            makeEntry(localWorkID: historicalWorkB, state: .completed, received: fiveGB, expected: fiveGB, workID: 2),
            makeEntry(localWorkID: activeWork, state: .downloading, received: 50_000_000, expected: hundredMB, workID: 3)
        ]
        #expect(DownloadSummary(entries: halfwayEntries).progress == 0.5)
    }

    @Test
    func historicalCompletedEntryWithZeroExpectedDoesNotLockIndeterminate() {
        let historicalWork = UUID()
        let activeWork = UUID()

        let crossWorkEntries = [
            makeEntry(localWorkID: historicalWork, state: .completed, received: 0, expected: 0, workID: 1),
            makeEntry(localWorkID: historicalWork, state: .completed, received: 1024, expected: 0, workID: 1),
            makeEntry(localWorkID: activeWork, state: .downloading, received: 50_000_000, expected: 100_000_000, workID: 2)
        ]
        #expect(DownloadSummary(entries: crossWorkEntries).progress == 0.5)

        let sameWorkEntries = [
            makeEntry(localWorkID: activeWork, state: .completed, received: 0, expected: 0, workID: 2),
            makeEntry(localWorkID: activeWork, state: .downloading, received: 25_000_000, expected: 100_000_000, workID: 2)
        ]
        #expect(DownloadSummary(entries: sameWorkEntries).progress == 0.25)
    }

    @Test
    func unfinishedWorkProgressPreservesValidCompletedSiblingsAndIndeterminateActiveItems() {
        let historicalWork = UUID()
        let activeWork = UUID()
        let tenGB: Int64 = 10_000_000_000

        let mixedSummary = DownloadSummary(entries: [
            makeEntry(localWorkID: historicalWork, state: .completed, received: tenGB, expected: tenGB, workID: 1),
            makeEntry(localWorkID: activeWork, state: .completed, received: 100, expected: 100, workID: 2),
            makeEntry(localWorkID: activeWork, state: .downloading, received: 50, expected: 300, workID: 2),
            makeEntry(localWorkID: activeWork, state: .paused, received: 0, expected: 100, workID: 2),
            makeEntry(localWorkID: activeWork, state: .failed, received: 0, expected: 100, workID: 2)
        ])
        #expect(mixedSummary.unfinishedWorkCount == 1)
        #expect(mixedSummary.progress == 0.25)

        let unknownActiveSummary = DownloadSummary(entries: [
            makeEntry(localWorkID: historicalWork, state: .completed, received: tenGB, expected: tenGB, workID: 1),
            makeEntry(localWorkID: activeWork, state: .completed, received: 100, expected: 100, workID: 2),
            makeEntry(localWorkID: activeWork, state: .downloading, received: 10, expected: 0, workID: 2)
        ])
        #expect(unknownActiveSummary.progress == nil)

        let allCompletedSummary = DownloadSummary(entries: [
            makeEntry(localWorkID: historicalWork, state: .completed, received: tenGB, expected: tenGB, workID: 1)
        ])
        #expect(!allCompletedSummary.hasUnfinished)
        #expect(allCompletedSummary.unfinishedWorkCount == 0)
        #expect(allCompletedSummary.progress == nil)
    }
}
