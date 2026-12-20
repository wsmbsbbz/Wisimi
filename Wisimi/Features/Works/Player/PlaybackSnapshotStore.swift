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
            let msg = "解析播放进度快照失败，已忽略：\(error.localizedDescription)"
            Self.logger.warning("\(msg, privacy: .public)")
            DiagnosticLogService.shared.record(level: .warning, category: "PlaybackSnapshotStore", message: msg)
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
            let msg = "编码播放进度快照失败：\(error.localizedDescription)"
            Self.logger.error("\(msg, privacy: .public)")
            DiagnosticLogService.shared.record(level: .error, category: "PlaybackSnapshotStore", message: msg)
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

    private var workProgressKey: String {
        "\(key).workProgress"
    }

    func workProgress(onlineWorkID: Int?, localWorkID: UUID?) -> WorkPlaybackProgress? {
        _ = workProgressRevision
        return loadWorkProgressIndex().progress(onlineWorkID: onlineWorkID, localWorkID: localWorkID)
    }

    func saveWorkProgress(
        onlineWorkID: Int?,
        localWorkID: UUID?,
        trackID: String,
        trackTitle: String,
        position: TimeInterval,
        duration: TimeInterval?
    ) {
        var index = loadWorkProgressIndex()
        guard index.upsert(
            onlineWorkID: onlineWorkID,
            localWorkID: localWorkID,
            trackID: trackID,
            trackTitle: trackTitle,
            position: position,
            duration: duration
        ) != nil else {
            return
        }
        persistWorkProgressIndex(index)
    }

    func clearWorkProgress(onlineWorkID: Int?, localWorkID: UUID?) {
        var index = loadWorkProgressIndex()
        guard index.remove(onlineWorkID: onlineWorkID, localWorkID: localWorkID) else { return }
        persistWorkProgressIndex(index)
    }

    func clearWorkProgressIfMatches(
        localWorkID: UUID,
        onlineWorkID: Int?,
        trackID: String?,
        trackTitle: String? = nil
    ) {
        var index = loadWorkProgressIndex()
        guard index.removeIfMatches(
            localWorkID: localWorkID,
            onlineWorkID: onlineWorkID,
            trackID: trackID,
            trackTitle: trackTitle
        ) else {
            return
        }
        persistWorkProgressIndex(index)
    }

    private func loadWorkProgressIndex() -> WorkPlaybackProgressIndex {
        if let cachedWorkProgressIndex {
            return cachedWorkProgressIndex
        }
        guard let data = defaults.data(forKey: workProgressKey) else {
            let empty = WorkPlaybackProgressIndex()
            cachedWorkProgressIndex = empty
            return empty
        }
        do {
            let decoded = try JSONDecoder().decode(WorkPlaybackProgressIndex.self, from: data)
            cachedWorkProgressIndex = decoded
            return decoded
        } catch {
            Self.logger.error("Failed to decode per-work playback progress: \(error.localizedDescription, privacy: .public)")
            defaults.removeObject(forKey: workProgressKey)
            let empty = WorkPlaybackProgressIndex()
            cachedWorkProgressIndex = empty
            return empty
        }
    }

    private func persistWorkProgressIndex(_ index: WorkPlaybackProgressIndex) {
        cachedWorkProgressIndex = index
        workProgressRevision += 1
        do {
            let encoded = try JSONEncoder().encode(index)
            defaults.set(encoded, forKey: workProgressKey)
        } catch {
            Self.logger.error("Failed to encode per-work playback progress: \(error.localizedDescription, privacy: .public)")
        }
    }
}
