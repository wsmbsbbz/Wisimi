import Foundation
import OSLog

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

@MainActor
final class PlaybackSnapshotStore {
    private nonisolated static let logger = Logger(subsystem: "com.wsmbsbbz.wisimi", category: "PlaybackSnapshotStore")

    private let defaults: UserDefaults
    private let key: String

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
}
