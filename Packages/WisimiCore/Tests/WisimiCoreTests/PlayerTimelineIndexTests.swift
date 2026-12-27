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
    func returnAnchorSurvivesGapsWithoutExtendingHighlight() {
        let lines = [SubtitleLine(start: 2, end: 3, text: "A"), SubtitleLine(start: 6, end: 7, text: "B"), SubtitleLine(start: 10, end: 12, text: "C")]
        #expect(SubtitleScrollPolicy.returnIndex(at: 0, in: []) == nil)
        #expect(SubtitleScrollPolicy.returnIndex(at: 1, in: lines) == 0)
        #expect(SubtitleScrollPolicy.returnIndex(at: 6, in: lines) == 1)
        #expect(PlayerTimelineIndex.currentSubtitleIndex(at: 9, in: lines) == nil)
        #expect(SubtitleScrollPolicy.returnIndex(at: 9, in: lines) == 1)
        #expect(SubtitleScrollPolicy.returnIndex(at: 15, in: lines) == 2)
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

    @Test
    func randomizedTimelineIndexingAndClampingInvariants() {
        var prng = DeterministicPRNG(seed: 0x71DE_11DE_0004)

        for _ in 0..<40 {
            let count = prng.nextInt(in: 1...20)
            var cursor = prng.nextDouble(in: 0...3)
            var lines: [SubtitleLine] = []
            for idx in 0..<count {
                let gap = prng.nextDouble(in: 0...2.5)
                let start = cursor + gap
                let length = prng.nextDouble(in: 0.2...5.0)
                let end = start + length
                lines.append(SubtitleLine(start: start, end: end, text: "Cue \(idx)"))
                cursor = end
            }
            let trackDuration = cursor + prng.nextDouble(in: 0...10)
            let grace = prng.nextDouble(in: -0.2...1.0)

            for _ in 0..<50 {
                let probe = prng.nextDouble(in: -2...(trackDuration + 3))
                let resolved = PlayerTimelineIndex.currentSubtitleIndex(at: probe, in: lines, graceSeconds: grace)
                if let resolved {
                    #expect(lines.indices.contains(resolved))
                    let cue = lines[resolved]
                    let nextStart = resolved + 1 < lines.count ? lines[resolved + 1].start : .infinity
                    let effectiveEnd = min(nextStart, cue.end + max(0, grace))
                    #expect(probe >= cue.start && probe <= effectiveEnd)
                    #expect(lines.lastIndex { probe >= $0.start } == resolved)
                }

                let clamped = PlayerTimelineIndex.clampedSeekTarget(probe, duration: trackDuration)
                #expect(clamped.isFinite && clamped >= 0 && clamped <= trackDuration)
            }

            for idx in lines.indices {
                let lookahead = prng.nextInt(in: -1...8)
                let prefetch = PlayerTimelineIndex.prefetchIndices(
                    after: idx,
                    subtitleCount: lines.count,
                    lookaheadCount: lookahead
                )
                #expect(prefetch.count <= max(0, lookahead))
                #expect(prefetch.allSatisfy { $0 > idx && $0 < lines.count })
                #expect(prefetch == prefetch.sorted() && Set(prefetch).count == prefetch.count)

                let cutoff = PlayerTimelineIndex.narrationCutoff(
                    forSubtitleAt: idx,
                    in: lines,
                    trackDuration: trackDuration
                )
                if idx + 1 < lines.count {
                    #expect(cutoff == lines[idx + 1].start)
                } else {
                    #expect(cutoff == trackDuration)
                }
            }
        }
    }

    @Test func repeatModeAndSkipTargetBoundaries() {
        #expect(PlaybackRepeatMode.sequential.next == .singleTrack)
        #expect(PlaybackRepeatMode.singleTrack.next == .sequential)
        #expect(PlaybackRepeatMode.sequential.displayName == "顺序播放")
        #expect(PlaybackRepeatMode.singleTrack.displayName == "单曲循环")
        #expect(PlaybackRepeatMode.sequential.systemImageName == "repeat")
        #expect(PlaybackRepeatMode.singleTrack.systemImageName == "repeat.1")

        #expect(PlayerTimelineIndex.skipTarget(from: 5, delta: -15, duration: 100) == 0)
        #expect(PlayerTimelineIndex.skipTarget(from: 92, delta: 15, duration: 100) == 100)
        #expect(PlayerTimelineIndex.skipTarget(from: 20, delta: 15, duration: 100) == 35)
        #expect(PlayerTimelineIndex.skipTarget(from: .nan, delta: 15, duration: 100) == 15)
        #expect(PlayerTimelineIndex.skipTarget(from: 20, delta: .infinity, duration: 100) == 20)

        #expect(PlayerTimelineIndex.trackEndAction(isEndOfTrackSleepTimer: true, repeatMode: .singleTrack) == .stopAtEndOfTrack)
        #expect(PlayerTimelineIndex.trackEndAction(isEndOfTrackSleepTimer: true, repeatMode: .sequential) == .stopAtEndOfTrack)
        #expect(PlayerTimelineIndex.trackEndAction(isEndOfTrackSleepTimer: false, repeatMode: .singleTrack) == .repeatCurrentTrack)
        #expect(PlayerTimelineIndex.trackEndAction(isEndOfTrackSleepTimer: false, repeatMode: .sequential) == .advanceToNextTrack)
    }

    @Test func subtitleScrollPolicyDistinguishesUserGesturesFromProgrammaticScroll() {
        #expect(!SubtitleScrollPolicy.nextIsUserScrolling(wasUserScrolling: false, newPhase: .animating))
        #expect(!SubtitleScrollPolicy.nextIsUserScrolling(wasUserScrolling: false, newPhase: .decelerating))
        #expect(SubtitleScrollPolicy.nextIsUserScrolling(wasUserScrolling: false, newPhase: .interacting))
        #expect(SubtitleScrollPolicy.nextIsUserScrolling(wasUserScrolling: true, newPhase: .decelerating))
        #expect(!SubtitleScrollPolicy.nextIsUserScrolling(wasUserScrolling: true, newPhase: .idle))
        #expect(!SubtitleScrollPolicy.nextIsUserScrolling(wasUserScrolling: true, newPhase: .animating))

        #expect(!SubtitleScrollPolicy.nextIsFollowing(isFollowing: true, newPhase: .interacting))
        #expect(!SubtitleScrollPolicy.nextIsFollowing(isFollowing: false, newPhase: .interacting))
        #expect(SubtitleScrollPolicy.nextIsFollowing(isFollowing: true, newPhase: .decelerating))
        #expect(!SubtitleScrollPolicy.nextIsFollowing(isFollowing: false, newPhase: .decelerating))
        #expect(SubtitleScrollPolicy.nextIsFollowing(isFollowing: true, newPhase: .animating))
        #expect(!SubtitleScrollPolicy.nextIsFollowing(isFollowing: false, newPhase: .animating))
        #expect(SubtitleScrollPolicy.nextIsFollowing(isFollowing: true, newPhase: .idle))
        #expect(!SubtitleScrollPolicy.nextIsFollowing(isFollowing: false, newPhase: .idle))

        #expect(!SubtitleScrollPolicy.shouldShowReturnToCurrentButton(
            isFollowing: true,
            isSubtitleListEmpty: false
        ))
        #expect(SubtitleScrollPolicy.shouldShowReturnToCurrentButton(
            isFollowing: false,
            isSubtitleListEmpty: false
        ))
        #expect(!SubtitleScrollPolicy.shouldShowReturnToCurrentButton(
            isFollowing: false,
            isSubtitleListEmpty: true
        ))
    }

    @Test func formatPlaybackTimeHandlesStandardAndEdgeValues() {
        #expect(PlayerTimelineIndex.formatPlaybackTime(0) == "00:00")
        #expect(PlayerTimelineIndex.formatPlaybackTime(0.9) == "00:00")
        #expect(PlayerTimelineIndex.formatPlaybackTime(84.8) == "01:24")
        #expect(PlayerTimelineIndex.formatPlaybackTime(3600) == "1:00:00")
        #expect(PlayerTimelineIndex.formatPlaybackTime(3665) == "1:01:05")
        #expect(PlayerTimelineIndex.formatPlaybackTime(-5) == "00:00")
        #expect(PlayerTimelineIndex.formatPlaybackTime(.nan) == "00:00")
        #expect(PlayerTimelineIndex.formatPlaybackTime(.infinity) == "00:00")
        #expect(PlayerTimelineIndex.formatPlaybackTime(-.infinity) == "00:00")

        let maxDoubleResult = PlayerTimelineIndex.formatPlaybackTime(Double(Int.max))
        let hugeResult = PlayerTimelineIndex.formatPlaybackTime(.greatestFiniteMagnitude)
        #expect(!maxDoubleResult.isEmpty)
        #expect(maxDoubleResult == hugeResult)
        #expect(maxDoubleResult.split(separator: ":").count == 3)
        #expect(!maxDoubleResult.hasPrefix("-"))

        // SubtitleFrontierFormatter delegates directly without trapping on non-finite/negative input.
        #expect(SubtitleFrontierFormatter.formatTimestamp(-5) == "00:00")
        #expect(SubtitleFrontierFormatter.formatTimestamp(.nan) == "00:00")
        #expect(SubtitleFrontierFormatter.formatTimestamp(.infinity) == "00:00")
        #expect(SubtitleFrontierFormatter.formatTimestamp(84.8) == "01:24")
        #expect(SubtitleFrontierFormatter.formatTimestamp(3665) == "1:01:05")
    }
}
