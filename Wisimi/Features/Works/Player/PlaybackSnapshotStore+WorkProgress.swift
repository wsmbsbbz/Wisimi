import Foundation
import OSLog
import WisimiCore

extension PlaybackSnapshotStore {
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
