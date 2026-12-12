import Foundation
import Observation
import OSLog
import WisimiCore

nonisolated struct PlaybackSnapshot: Codable, Sendable {
    static let storageKey = "WorkAudioPlayer.playbackSnapshot"

    let workID: Int?
    let localWorkID: UUID?
    let trackID: String
    let position: TimeInterval
    let workTitle: String
    let circleName: String
    let coverURL: String?

    var reference: WorkReference? {
        if let localWorkID { return .local(localWorkID) }
        return workID.map(WorkReference.asmrOne)
    }
}

@Observable
@MainActor
final class PlaybackSnapshotStore {
    nonisolated static let logger = Logger(subsystem: "com.wsmbsbbz.wisimi", category: "PlaybackSnapshotStore")

    let defaults: UserDefaults
    let key: String
    private let repeatModeKey = "Wisimi.playbackRepeatMode"
    var workProgressRevision = 0
    @ObservationIgnored var cachedWorkProgressIndex: WorkPlaybackProgressIndex?

    init(
        defaults: UserDefaults = .standard,
        key: String = PlaybackSnapshot.storageKey
    ) {
        self.defaults = defaults
        self.key = key
    }

    func load() -> (snapshot: PlaybackSnapshot, rawData: Data)? {
        guard let data = defaults.data(forKey: key) else { return nil }
        do {
            let snapshot = try JSONDecoder().decode(PlaybackSnapshot.self, from: data)
            return (snapshot, data)
        } catch {
            Self.logger.warning("解析播放进度快照失败，已忽略：\(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func hasUnchangedData(_ expectedData: Data) -> Bool {
        defaults.data(forKey: key) == expectedData
    }

    func save(_ snapshot: PlaybackSnapshot) {
        do {
            let data = try JSONEncoder().encode(snapshot)
            defaults.set(data, forKey: key)
        } catch {
            Self.logger.error("编码播放进度快照失败：\(error.localizedDescription, privacy: .public)")
        }
    }

    func clear() {
        defaults.removeObject(forKey: key)
    }

    func clearIfMatchesLocalWork(_ localWorkID: UUID, trackID: String?) {
        guard let (snapshot, _) = load(),
              snapshot.localWorkID == localWorkID,
              trackID == nil || snapshot.trackID == trackID else {
            return
        }
        clear()
    }

    func loadRepeatMode() -> PlaybackRepeatMode {
        guard let raw = defaults.string(forKey: repeatModeKey),
              let mode = PlaybackRepeatMode(rawValue: raw) else {
            return .sequential
        }
        return mode
    }

    func saveRepeatMode(_ mode: PlaybackRepeatMode) {
        defaults.set(mode.rawValue, forKey: repeatModeKey)
    }
}
