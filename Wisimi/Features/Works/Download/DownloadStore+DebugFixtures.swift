#if DEBUG
import Foundation
import WisimiCore

extension DownloadStore {
    func closeForCheck() {
        for task in coverTasks.values { task.cancel() }
        coverTasks.removeAll()
        coverSession?.invalidateAndCancel()
        session.invalidateAndCancel()
    }

    #if os(iOS)
    func seedDebugEntries(
        work: WorkDetail,
        tracks: [TrackNode],
        files: [URL],
        states: [DownloadEntry.State]? = nil,
        importedAt: Date = Date()
    ) throws {
        if let existing = savedWork(id: work.id) {
            removeWork(localWorkID: existing.localWorkID)
        }
        let localWorkID = UUID()
        let fixtureStates = states ?? [.completed, .completed, .downloading, .paused, .failed]
        let downloadable = Array(tracks.downloadableFiles.prefix(fixtureStates.count))
        var keys = Set(downloadable.map { Self.key(for: $0, workID: work.id) })
        let built = Self.buildPrunedTree(from: tracks, workID: work.id, managedKeys: keys, existingEntries: [:])
        var savedCover: String?
        let filesDir = filesDirectory(for: localWorkID)
        try FileManager.default.createDirectory(at: filesDir, withIntermediateDirectories: true)

        for (index, track) in downloadable.enumerated() {
            let key = Self.key(for: track, workID: work.id)
            guard let mapped = built.paths[key] else { continue }
            var entry = DownloadEntry(
                id: UUID(),
                key: key,
                workID: work.id,
                localWorkID: localWorkID,
                trackID: mapped.trackID,
                track: track,
                relativePath: mapped.relativePath,
                state: fixtureStates[index],
                received: states == nil ? 8_000_000 : 0,
                expected: states == nil ? 20_000_000 : Int64(track.size ?? 0)
            )
            if index < files.count {
                let dest = fileURL(for: entry)
                try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                if FileManager.default.fileExists(atPath: dest.path) {
                    try FileManager.default.removeItem(at: dest)
                }
                try FileManager.default.copyItem(at: files[index], to: dest)
                entry.received = Int64(try files[index].resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
                entry.expected = entry.received
                if savedCover == nil, DownloadQueueCore.isRootCoverFilename(entry.relativePath) {
                    savedCover = entry.relativePath
                }
            }
            if entry.state == .failed { entry.error = "网络连接已断开，请重试" }
            entries.append(entry)
        }
        keys = Set(entries.filter { $0.localWorkID == localWorkID }.map(\.key))
        let finalTree = Self.buildPrunedTree(from: tracks, workID: work.id, managedKeys: keys, existingEntries: [:]).tracks
        let saved = DownloadedWork(localWorkID: localWorkID, importedAt: importedAt, work: work, tracks: finalTree, coverFilename: savedCover)
        works.append(saved)
        persist(localWorkIDs: [localWorkID])
        notifyCatalogChanged()
    }
    #endif
}
#endif
