import Foundation
import Testing
@testable import WisimiCore

@Suite("PlayerTimelineIndex")
struct PlayerTimelineIndexTests {
    @Test
    func subtitleIndexRespectsGraceWindowAndNextCueStart() {
        let lines = [
            SubtitleLine(start: 1.0, end: 2.5, text: "First"),
            SubtitleLine(start: 4.0, end: 5.0, text: "Second"),
            SubtitleLine(start: 5.2, end: 7.0, text: "Third")
        ]

        #expect(PlayerTimelineIndex.currentSubtitleIndex(at: 0.5, in: lines) == nil)
        #expect(PlayerTimelineIndex.currentSubtitleIndex(at: 1.0, in: lines) == 0)
        #expect(PlayerTimelineIndex.currentSubtitleIndex(at: 2.8, in: lines) == 0)
        #expect(PlayerTimelineIndex.currentSubtitleIndex(at: 3.1, in: lines) == nil)
        #expect(PlayerTimelineIndex.currentSubtitleIndex(at: 5.15, in: lines) == 1)
        #expect(PlayerTimelineIndex.currentSubtitleIndex(at: 5.2, in: lines) == 2)
        #expect(PlayerTimelineIndex.currentSubtitleIndex(at: .nan, in: lines) == nil)
    }

    @Test
    func prefetchIndicesBoundsLookahead() {
        #expect(PlayerTimelineIndex.prefetchIndices(after: 0, subtitleCount: 10) == [1, 2, 3, 4, 5])
        #expect(PlayerTimelineIndex.prefetchIndices(after: 8, subtitleCount: 10) == [9])
        #expect(PlayerTimelineIndex.prefetchIndices(after: 9, subtitleCount: 10).isEmpty)
        #expect(PlayerTimelineIndex.prefetchIndices(after: 0, subtitleCount: 0).isEmpty)
    }

    @Test
    func seekAndResumeClampingAndProgressState() {
        #expect(PlayerTimelineIndex.clampedSeekTarget(-5, duration: 30) == 0)
        #expect(PlayerTimelineIndex.clampedSeekTarget(42, duration: 30) == 30)
        #expect(PlayerTimelineIndex.clampedSeekTarget(.infinity, duration: 30) == 0)
        #expect(PlayerTimelineIndex.clampedResumePosition(12, trackDuration: nil) == 12)
        #expect(PlayerTimelineIndex.clampedResumePosition(18, trackDuration: 10) == 10)

        let subtitles = [
            SubtitleLine(start: 0, end: 4, text: "One"),
            SubtitleLine(start: 6, end: 9, text: "Two")
        ]
        let initial = PlaybackProgressState()
        let updated = initial.updating(position: 2, itemDuration: 10, subtitles: subtitles)
        #expect(updated.position == 2)
        #expect(updated.duration == 10)
        #expect(updated.currentSubtitleIndex == 0)
        #expect(abs(updated.progressFraction - 0.2) < 0.0001)
        #expect(PlayerTimelineIndex.narrationCutoff(forSubtitleAt: 0, in: subtitles, trackDuration: 10) == 6)
        #expect(PlayerTimelineIndex.narrationCutoff(forSubtitleAt: 1, in: subtitles, trackDuration: 10) == 10)
    }
}
