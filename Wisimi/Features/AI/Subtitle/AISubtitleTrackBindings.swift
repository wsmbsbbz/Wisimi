import Foundation
import WisimiCore

nonisolated struct AISubtitleRequestItem: Sendable {
    let localWorkID: UUID
    let workTitle: String
    let track: TrackNode
    let existingSubtitleURL: URL?
    let mode: AISubtitleTaskMode

    init(
        localWorkID: UUID,
        workTitle: String = "",
        track: TrackNode,
        existingSubtitleURL: URL?,
        mode: AISubtitleTaskMode
    ) {
        self.localWorkID = localWorkID
        self.workTitle = workTitle
        self.track = track
        self.existingSubtitleURL = existingSubtitleURL
        self.mode = mode
    }
}

nonisolated extension AISubtitleKey {
    static func trackKey(for track: TrackNode) -> String {
        trackKey(raw: track.hash ?? track.playbackURL?.lastPathComponent ?? track.title)
    }
}
