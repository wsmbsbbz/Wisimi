import Foundation
import WisimiCore

nonisolated struct WorkDetailPlayTarget: Sendable {
    let queue: [TrackNode]
    let start: TrackNode
    let siblings: [TrackNode]

    static func resolve(currentItems: [TrackNode], tracks: [TrackNode]) -> WorkDetailPlayTarget? {
        firstPlayable(in: currentItems) ?? firstPlayable(in: tracks)
    }

    private static func firstPlayable(in nodes: [TrackNode]) -> WorkDetailPlayTarget? {
        let queue = nodes.playableTracks
        if let first = queue.first {
            return WorkDetailPlayTarget(queue: queue, start: first, siblings: nodes)
        }
        for node in nodes {
            if let children = node.children,
               let nested = firstPlayable(in: children) {
                return nested
            }
        }
        return nil
    }
}

nonisolated enum WorkDetailPrimaryPlayState: Equatable, Sendable {
    case active(isPlaying: Bool, positionText: String?)
    case resume(WorkPlaybackProgress)
    case playFromStart(hasPlayableTracks: Bool)

    static func resolve(
        isActiveWork: Bool,
        isPlaying: Bool,
        activePosition: TimeInterval,
        resumeProgress: WorkPlaybackProgress?,
        hasPlayableTracks: Bool
    ) -> WorkDetailPrimaryPlayState {
        if isActiveWork {
            let positionText: String? = if activePosition.isFinite, activePosition > 0 {
                PlayerTimelineIndex.formatPlaybackTime(activePosition)
            } else {
                nil
            }
            return .active(isPlaying: isPlaying, positionText: positionText)
        }
        if let resumeProgress {
            return .resume(resumeProgress)
        }
        return .playFromStart(hasPlayableTracks: hasPlayableTracks)
    }

    var title: String {
        switch self {
        case .active(let isPlaying, _):
            isPlaying ? "暂停播放" : "继续播放"
        case .resume:
            "继续播放"
        case .playFromStart:
            "播放"
        }
    }

    var symbolName: String {
        switch self {
        case .active(let isPlaying, _):
            isPlaying ? "pause.fill" : "play.fill"
        case .resume, .playFromStart:
            "play.fill"
        }
    }

    var timestampText: String? {
        switch self {
        case .active(_, let positionText):
            positionText
        case .resume(let progress):
            progress.formattedPosition
        case .playFromStart:
            nil
        }
    }

    var isEnabled: Bool {
        switch self {
        case .active, .resume:
            true
        case .playFromStart(let hasPlayableTracks):
            hasPlayableTracks
        }
    }

    var canClearResume: Bool {
        if case .resume = self {
            return true
        }
        return false
    }

    var accessibilityLabel: String {
        switch self {
        case .active(_, let positionText):
            if let positionText {
                return "\(title)，\(positionText)"
            }
            return title
        case .resume(let progress):
            return "继续播放 \(progress.trackTitle)，\(progress.formattedSummary)"
        case .playFromStart:
            return title
        }
    }
}
