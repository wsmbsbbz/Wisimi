import Foundation
import Testing
@testable import WisimiCore

@Suite("Work Playback Progress")
struct WorkPlaybackProgressTests {
    @Test func resumableThresholdsAndFormatting() {
        #expect(!WorkPlaybackProgress.isResumable(position: 0, duration: 120))
        #expect(!WorkPlaybackProgress.isResumable(position: 4.9, duration: 120))
        #expect(WorkPlaybackProgress.isResumable(position: 5, duration: 120))
        #expect(WorkPlaybackProgress.isResumable(position: 115, duration: 120))
        #expect(!WorkPlaybackProgress.isResumable(position: 115.1, duration: 120))
        #expect(WorkPlaybackProgress.isResumable(position: 18, duration: nil))
        #expect(!WorkPlaybackProgress.isResumable(position: .nan, duration: 100))

        #expect(WorkPlaybackProgress.formattedTimestamp(0) == "00:00")
        #expect(WorkPlaybackProgress.formattedTimestamp(862) == "14:22")
        #expect(WorkPlaybackProgress.formattedTimestamp(3665) == "1:01:05")
        #expect(WorkPlaybackProgress.formattedTimestamp(-3) == "00:00")

        let entry = WorkPlaybackProgress(
            workKey: "online:42",
            onlineWorkID: 42,
            localWorkID: nil,
            trackID: "t1",
            trackTitle: "01.mp3",
            position: 862,
            duration: 1942
        )
        #expect(entry.formattedSummary == "14:22 · 剩 18 分钟")
        #expect(abs(entry.progressFraction - (862.0 / 1942.0)) < 0.0001)

        let unknownDuration = WorkPlaybackProgress(
            workKey: "local:test",
            onlineWorkID: nil,
            localWorkID: UUID(),
            trackID: "t2",
            trackTitle: "02.mp3",
            position: 65,
            duration: nil
        )
        #expect(unknownDuration.formattedSummary == "01:05")
        #expect(unknownDuration.progressFraction == 0)
    }

    @Test func aliasMergingAcrossOnlineAndLocalIDs() {
        var index = WorkPlaybackProgressIndex()
        let localID = UUID()
        let t1 = Date(timeIntervalSince1970: 100)
        let t2 = Date(timeIntervalSince1970: 200)

        let ignored = index.upsert(
            onlineWorkID: 101,
            localWorkID: nil,
            trackID: "t1",
            trackTitle: "Track 1",
            position: 3,
            duration: 100,
            updatedAt: t1
        )
        #expect(ignored == nil)
        #expect(index.entries.isEmpty)

        // Initially saved locally without onlineWorkID
        index.upsert(
            onlineWorkID: nil,
            localWorkID: localID,
            trackID: "path/01.mp3",
            trackTitle: "Track 1",
            position: 40,
            duration: 240,
            updatedAt: t1
        )
        #expect(index.progress(onlineWorkID: nil, localWorkID: localID)?.position == 40)

        // Later linked to onlineWorkID 101: canonicalizes under online:101 and removes local alias
        index.upsert(
            onlineWorkID: 101,
            localWorkID: localID,
            trackID: "api-hash-2",
            trackTitle: "Track 2",
            position: 95,
            duration: 300,
            updatedAt: t2
        )
        #expect(index.entries.count == 1)
        #expect(index.entries["online:101"]?.localWorkID == localID)
        #expect(index.progress(onlineWorkID: 101, localWorkID: nil)?.trackID == "api-hash-2")
        #expect(index.progress(onlineWorkID: nil, localWorkID: localID)?.trackID == "api-hash-2")

        let removedOther = index.removeIfMatches(localWorkID: localID, onlineWorkID: 101, trackID: "other")
        #expect(!removedOther)
        let removedMatching = index.removeIfMatches(localWorkID: localID, onlineWorkID: 101, trackID: "local-id", trackTitle: "Track 2")
        #expect(removedMatching)
        #expect(index.entries.isEmpty)
    }

    @Test func lruEvictsOldestBeyondMaxCount() {
        var index = WorkPlaybackProgressIndex()
        for step in 1...55 {
            index.upsert(
                onlineWorkID: step,
                localWorkID: nil,
                trackID: "t\(step)",
                trackTitle: "Track \(step)",
                position: 30,
                duration: 300,
                updatedAt: Date(timeIntervalSince1970: Double(step * 10)),
                maxCount: 50
            )
        }
        #expect(index.entries.count == 50)
        for evicted in 1...5 {
            #expect(index.progress(onlineWorkID: evicted, localWorkID: nil) == nil)
        }
        for retained in 6...55 {
            #expect(index.progress(onlineWorkID: retained, localWorkID: nil) != nil)
        }
    }
}
