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

    public var shortLabel: String {
        switch self {
        case .sequential: "顺序"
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
