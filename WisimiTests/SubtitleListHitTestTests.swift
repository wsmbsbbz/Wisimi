import CoreGraphics
import Foundation
import Observation
import Testing
import WisimiCore
@testable import Wisimi

@MainActor
@Suite("SubtitleListHitTestTracker")
struct SubtitleListHitTestTests {
    private static let baseTime = Date(timeIntervalSinceReferenceDate: 1_000)

    @Test("Tapping inside a tracked subtitle row does not hide subtitles while tapping blank areas does")
    func hitInsideRowVersusBlankSpace() {
        let tracker = SubtitleListHitTestTracker()
        let firstID = UUID()
        let secondID = UUID()
        tracker.setSubtitleFrame(CGRect(x: 0, y: 40, width: 360, height: 44), for: firstID)
        tracker.setSubtitleFrame(CGRect(x: 0, y: 92, width: 360, height: 44), for: secondID)

        #expect(!tracker.shouldHideSubtitles(at: CGPoint(x: 120, y: 60), hasSubtitles: true, now: Self.baseTime))
        #expect(!tracker.shouldHideSubtitles(at: CGPoint(x: 0, y: 40), hasSubtitles: true, now: Self.baseTime))
        #expect(!tracker.shouldHideSubtitles(at: CGPoint(x: 120, y: 110), hasSubtitles: true, now: Self.baseTime))

        #expect(tracker.shouldHideSubtitles(at: CGPoint(x: 120, y: 16), hasSubtitles: true, now: Self.baseTime))
        #expect(tracker.shouldHideSubtitles(at: CGPoint(x: 120, y: 88), hasSubtitles: true, now: Self.baseTime))
        #expect(tracker.shouldHideSubtitles(at: CGPoint(x: 120, y: 220), hasSubtitles: true, now: Self.baseTime))
        #expect(tracker.shouldHideSubtitles(at: CGPoint(x: 360, y: 84), hasSubtitles: true, now: Self.baseTime))
    }

    @Test("Updating a row frame during scrolling moves its hit region without leaving old-position hits")
    func frameUpdateMovesHitRegion() {
        let tracker = SubtitleListHitTestTracker()
        let sharedReference = tracker
        let rowID = UUID()

        sharedReference.setSubtitleFrame(CGRect(x: 0, y: 120, width: 360, height: 48), for: rowID)
        #expect(!tracker.shouldHideSubtitles(at: CGPoint(x: 100, y: 140), hasSubtitles: true, now: Self.baseTime))

        sharedReference.setSubtitleFrame(CGRect(x: 0, y: 24, width: 360, height: 48), for: rowID)
        #expect(tracker.shouldHideSubtitles(at: CGPoint(x: 100, y: 140), hasSubtitles: true, now: Self.baseTime))
        #expect(!tracker.shouldHideSubtitles(at: CGPoint(x: 100, y: 48), hasSubtitles: true, now: Self.baseTime))
        let erased: AnyObject = tracker
        #expect(!(erased is any Observable))
    }

    @Test(
        "Null, empty, infinite, or non-finite row frames clear prior hit regions",
        arguments: [
            CGRect.null,
            CGRect.zero,
            CGRect(x: 0, y: 100, width: 360, height: 0),
            CGRect(x: 0, y: 100, width: 0, height: 44),
            CGRect.infinite,
            CGRect(x: CGFloat.nan, y: 100, width: 360, height: 44),
            CGRect(x: 0, y: 100, width: CGFloat.infinity, height: 44)
        ]
    )
    func invalidRowFramesClearPreviousHitRect(invalidFrame: CGRect) throws {
        let tracker = SubtitleListHitTestTracker()
        let rowID = UUID()
        let tapPoint = CGPoint(x: 120, y: 120)

        tracker.setSubtitleFrame(CGRect(x: 0, y: 100, width: 360, height: 44), for: rowID)
        try #require(!tracker.shouldHideSubtitles(at: tapPoint, hasSubtitles: true, now: Self.baseTime))

        tracker.setSubtitleFrame(invalidFrame, for: rowID)
        #expect(tracker.shouldHideSubtitles(at: tapPoint, hasSubtitles: true, now: Self.baseTime))
    }

    @Test("Disappeared rows, cleared frames, and source resets stop blocking taps")
    func disappearedAndResetFramesAreCleared() throws {
        let tracker = SubtitleListHitTestTracker()
        let firstID = UUID()
        let secondID = UUID()
        let firstTap = CGPoint(x: 120, y: 60)
        let secondTap = CGPoint(x: 120, y: 140)

        tracker.setSubtitleFrame(CGRect(x: 0, y: 40, width: 360, height: 44), for: firstID)
        tracker.setSubtitleFrame(CGRect(x: 0, y: 120, width: 360, height: 44), for: secondID)
        try #require(!tracker.shouldHideSubtitles(at: firstTap, hasSubtitles: true, now: Self.baseTime))
        try #require(!tracker.shouldHideSubtitles(at: secondTap, hasSubtitles: true, now: Self.baseTime))

        tracker.removeSubtitleFrame(for: firstID)
        #expect(tracker.shouldHideSubtitles(at: firstTap, hasSubtitles: true, now: Self.baseTime))
        #expect(!tracker.shouldHideSubtitles(at: secondTap, hasSubtitles: true, now: Self.baseTime))

        tracker.recordScrollPhaseChange(from: .idle, to: .interacting, now: Self.baseTime)
        try #require(!tracker.shouldHideSubtitles(at: firstTap, hasSubtitles: true, now: Self.baseTime))

        tracker.resetForSourceChange()
        #expect(!tracker.isUserScrolling)
        #expect(tracker.shouldHideSubtitles(at: secondTap, hasSubtitles: true, now: Self.baseTime))

        tracker.setSubtitleFrame(CGRect(x: 0, y: 120, width: 360, height: 44), for: secondID)
        try #require(!tracker.shouldHideSubtitles(at: secondTap, hasSubtitles: true, now: Self.baseTime))
        tracker.clearSubtitleFrames()
        #expect(tracker.shouldHideSubtitles(at: secondTap, hasSubtitles: true, now: Self.baseTime))
    }

    @Test("Stale inactive subtitle IDs are ignored and pruned without shadowing overlapping active rows")
    func staleInactiveRowFramesAreIgnoredAndPruned() {
        let tracker = SubtitleListHitTestTracker()
        let staleID = UUID()
        let activeID = UUID()
        let sharedRect = CGRect(x: 0, y: 100, width: 360, height: 48)
        let tapPoint = CGPoint(x: 140, y: 124)

        tracker.setSubtitleFrame(sharedRect, for: staleID)
        #expect(
            tracker.shouldHideSubtitles(
                at: tapPoint,
                hasSubtitles: true,
                isActiveSubtitle: { $0 == activeID },
                now: Self.baseTime
            )
        )
        #expect(tracker.shouldHideSubtitles(at: tapPoint, hasSubtitles: true, now: Self.baseTime))

        tracker.setSubtitleFrame(sharedRect, for: staleID)
        tracker.setSubtitleFrame(sharedRect, for: activeID)
        #expect(
            !tracker.shouldHideSubtitles(
                at: tapPoint,
                hasSubtitles: true,
                isActiveSubtitle: { $0 == activeID },
                now: Self.baseTime
            )
        )
    }

    @Test("Empty-state action frame and subtitle row frames are mutually isolated by hasSubtitles")
    func emptyActionFrameAndSubtitleModeIsolation() {
        let tracker = SubtitleListHitTestTracker()
        let rowID = UUID()
        let rowPoint = CGPoint(x: 180, y: 60)
        let emptyActionPoint = CGPoint(x: 180, y: 300)

        tracker.setSubtitleFrame(CGRect(x: 0, y: 40, width: 360, height: 44), for: rowID)
        tracker.setEmptyActionFrame(CGRect(x: 40, y: 240, width: 300, height: 120))

        #expect(!tracker.shouldHideSubtitles(at: emptyActionPoint, hasSubtitles: false, now: Self.baseTime))
        #expect(tracker.shouldHideSubtitles(at: rowPoint, hasSubtitles: false, now: Self.baseTime))

        #expect(tracker.shouldHideSubtitles(at: emptyActionPoint, hasSubtitles: true, now: Self.baseTime))
        #expect(!tracker.shouldHideSubtitles(at: rowPoint, hasSubtitles: true, now: Self.baseTime))

        tracker.setEmptyActionFrame(.null)
        #expect(tracker.shouldHideSubtitles(at: emptyActionPoint, hasSubtitles: false, now: Self.baseTime))

        tracker.setEmptyActionFrame(CGRect(x: 40, y: 240, width: 300, height: 0))
        #expect(tracker.shouldHideSubtitles(at: emptyActionPoint, hasSubtitles: false, now: Self.baseTime))
    }

    @Test("Blank-area taps are suppressed while scrolling and during post-scroll cooldown")
    func scrollStateAndCooldownSuppression() {
        let tracker = SubtitleListHitTestTracker()
        let blankPoint = CGPoint(x: 180, y: 300)

        #expect(tracker.shouldHideSubtitles(at: blankPoint, hasSubtitles: true, now: Self.baseTime))

        tracker.recordScrollPhaseChange(from: .idle, to: .interacting, now: Self.baseTime)
        #expect(tracker.isUserScrolling)
        #expect(!tracker.shouldHideSubtitles(at: blankPoint, hasSubtitles: true, now: Self.baseTime))

        tracker.recordScrollPhaseChange(from: .interacting, to: .decelerating, now: Self.baseTime.addingTimeInterval(0.05))
        #expect(tracker.isUserScrolling)
        #expect(!tracker.shouldHideSubtitles(at: blankPoint, hasSubtitles: true, now: Self.baseTime.addingTimeInterval(0.05)))

        let scrollEnd = Self.baseTime.addingTimeInterval(0.20)
        tracker.recordScrollPhaseChange(from: .decelerating, to: .idle, now: scrollEnd)
        #expect(!tracker.isUserScrolling)
        #expect(!tracker.shouldHideSubtitles(at: blankPoint, hasSubtitles: true, now: scrollEnd.addingTimeInterval(0.10)))
        #expect(!tracker.shouldHideSubtitles(at: blankPoint, hasSubtitles: true, now: scrollEnd.addingTimeInterval(0.15)))
        #expect(tracker.shouldHideSubtitles(at: blankPoint, hasSubtitles: true, now: scrollEnd.addingTimeInterval(0.16)))
    }
}
