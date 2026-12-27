import Foundation

public enum PlaybackRepeatMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case sequential
    case singleTrack

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .sequential: "顺序播放"
        case .singleTrack: "单曲循环"
        }
    }

    public var systemImageName: String {
        switch self {
        case .sequential: "repeat"
        case .singleTrack: "repeat.1"
        }
    }

    public var next: PlaybackRepeatMode {
        switch self {
        case .sequential: .singleTrack
        case .singleTrack: .sequential
        }
    }
}

public enum TrackEndAction: Equatable, Sendable {
    case stopAtEndOfTrack
    case repeatCurrentTrack
    case advanceToNextTrack
}

public struct PlaybackProgressState: Equatable, Sendable {
    public let position: TimeInterval
    public let duration: TimeInterval
    public let currentSubtitleIndex: Int?

    public init(
        position: TimeInterval = 0,
        duration: TimeInterval = 0,
        currentSubtitleIndex: Int? = nil
    ) {
        self.position = position
        self.duration = duration
        self.currentSubtitleIndex = currentSubtitleIndex
    }

    public var progressFraction: Double {
        guard duration.isFinite, duration > 0, position.isFinite else { return 0 }
        return min(max(position / duration, 0), 1)
    }

    public func updating(
        position: TimeInterval,
        itemDuration: TimeInterval?,
        subtitles: [SubtitleLine]
    ) -> PlaybackProgressState {
        let resolvedPosition = position.isFinite ? max(0, position) : self.position
        let resolvedDuration: TimeInterval
        if let itemDuration, itemDuration.isFinite, itemDuration > 0 {
            resolvedDuration = itemDuration
        } else {
            resolvedDuration = duration
        }
        let subtitleIndex = PlayerTimelineIndex.currentSubtitleIndex(at: resolvedPosition, in: subtitles)
        return PlaybackProgressState(
            position: resolvedPosition,
            duration: resolvedDuration,
            currentSubtitleIndex: subtitleIndex
        )
    }
}

public enum PlayerTimelineIndex {
    static let subtitleEndGraceSeconds: TimeInterval = 0.35

    public static func currentSubtitleIndex(
        at position: TimeInterval,
        in subtitles: [SubtitleLine],
        graceSeconds: TimeInterval = 0.35
    ) -> Int? {
        guard position.isFinite, let index = subtitles.lastIndex(where: { position >= $0.start }) else {
            return nil
        }
        let line = subtitles[index]
        let nextStart = (index + 1 < subtitles.count) ? subtitles[index + 1].start : .infinity
        let effectiveEnd = min(nextStart, line.end + max(0, graceSeconds))
        return position <= effectiveEnd ? index : nil
    }

    public static func prefetchIndices(
        after index: Int,
        subtitleCount: Int,
        lookaheadCount: Int = 5
    ) -> [Int] {
        guard subtitleCount > 0, lookaheadCount > 0 else { return [] }
        let start = max(0, index + 1)
        guard start < subtitleCount else { return [] }
        let end = min(start + lookaheadCount - 1, subtitleCount - 1)
        return Array(start...end)
    }

    public static func clampedSeekTarget(_ seconds: TimeInterval, duration: TimeInterval) -> TimeInterval {
        guard seconds.isFinite else { return 0 }
        let upperBound = (duration.isFinite && duration > 0) ? duration : 0
        return max(0, min(seconds, upperBound))
    }

    public static func skipTarget(
        from position: TimeInterval,
        delta: TimeInterval,
        duration: TimeInterval
    ) -> TimeInterval {
        let base = position.isFinite ? position : 0
        let step = delta.isFinite ? delta : 0
        return clampedSeekTarget(base + step, duration: duration)
    }

    public static func trackEndAction(
        isEndOfTrackSleepTimer: Bool,
        repeatMode: PlaybackRepeatMode
    ) -> TrackEndAction {
        if isEndOfTrackSleepTimer {
            return .stopAtEndOfTrack
        }
        switch repeatMode {
        case .singleTrack:
            return .repeatCurrentTrack
        case .sequential:
            return .advanceToNextTrack
        }
    }

    public static func clampedResumePosition(_ resumePosition: TimeInterval, trackDuration: TimeInterval?) -> TimeInterval {
        guard resumePosition.isFinite else { return 0 }
        let maxBound: TimeInterval
        if let trackDuration, trackDuration.isFinite, trackDuration >= 0 {
            maxBound = trackDuration
        } else {
            maxBound = resumePosition
        }
        return max(0, min(resumePosition, maxBound))
    }

    public static func narrationCutoff(
        forSubtitleAt index: Int,
        in subtitles: [SubtitleLine],
        trackDuration: TimeInterval
    ) -> TimeInterval {
        guard subtitles.indices.contains(index) else { return max(0, trackDuration) }
        let nextIndex = subtitles.index(after: index)
        if subtitles.indices.contains(nextIndex) {
            return subtitles[nextIndex].start
        }
        return (trackDuration.isFinite && trackDuration > 0) ? trackDuration : subtitles[index].end
    }

    public static func formatPlaybackTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "00:00" }
        let floored = seconds.rounded(.down)
        let totalSeconds = floored >= Double(Int.max) ? Int.max : Int(floored)
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let secs = totalSeconds % 60
        if hours > 0 {
            return String(format: "%lld:%02lld:%02lld", Int64(hours), Int64(minutes), Int64(secs))
        }
        return String(format: "%02lld:%02lld", Int64(minutes), Int64(secs))
    }
}

public enum SubtitleScrollPhaseKind: Equatable, Sendable {
    case idle
    case interacting
    case decelerating
    case animating
}

public enum SubtitleScrollPolicy {
    public static func nextIsUserScrolling(
        wasUserScrolling: Bool,
        newPhase: SubtitleScrollPhaseKind
    ) -> Bool {
        switch newPhase {
        case .interacting:
            return true
        case .decelerating:
            return wasUserScrolling
        case .idle, .animating:
            return false
        }
    }

    public static func nextIsFollowing(
        isFollowing: Bool,
        newPhase: SubtitleScrollPhaseKind
    ) -> Bool {
        newPhase == .interacting ? false : isFollowing
    }

    static func returnIndex(at position: TimeInterval, in subtitles: [SubtitleLine]) -> Int? {
        guard !subtitles.isEmpty else { return nil }
        return subtitles.lastIndex(where: { position >= $0.start }) ?? 0
    }

    public static func returnID(at position: TimeInterval, in subtitles: [SubtitleLine]) -> SubtitleLine.ID? {
        returnIndex(at: position, in: subtitles).map { subtitles[$0].id }
    }

    public static func shouldShowReturnToCurrentButton(
        isFollowing: Bool,
        isSubtitleListEmpty: Bool
    ) -> Bool {
        !isFollowing && !isSubtitleListEmpty
    }
}
