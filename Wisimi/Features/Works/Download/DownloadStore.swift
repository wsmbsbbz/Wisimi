import Foundation
import Observation
import WisimiCore

struct DownloadEntry: DownloadQueueItem, Codable, Identifiable {
    typealias State = DownloadEntryState

    let id: UUID
    let key: String
    let workID: Int
    let localWorkID: UUID
    let trackID: String
    let track: TrackNode
    let relativePath: String
    var state: State
    var received: Int64 = 0
    var expected: Int64 = 0
    var error: String?

    var progress: Double? {
        DownloadQueueCore.itemProgress(received: received, expected: expected)
    }
}

struct DownloadedWork: Identifiable {
    let localWorkID: UUID
    var importedAt: Date
    let work: WorkDetail
    var tracks: [TrackNode]
    var coverFilename: String?
    var id: Int { work.id }
}

@MainActor
@Observable
final class DownloadStore: NSObject, URLSessionDownloadDelegate {
    static let shared = DownloadStore()
    nonisolated static let sessionIdentifier = "com.wisimi.file-downloads"

    @ObservationIgnored private var storedEntries: [DownloadEntry] = []
    private var queueRevision = 0
    private var byteRevision = 0

    var entries: [DownloadEntry] {
        get {
            _ = queueRevision
            _ = byteRevision
            return storedEntries
        }
        _modify {
            defer { queueRevision &+= 1 }
            yield &storedEntries
        }
    }

    var works: [DownloadedWork] = []
    var isReady = false
    var catalogRevision = 0
    var message: String?

    @ObservationIgnored var backgroundCompletion: (() -> Void)?
    nonisolated let progressThrottle = DownloadProgressThrottle()
    @ObservationIgnored var tasks: [UUID: URLSessionDownloadTask] = [:]
    @ObservationIgnored var coverTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var session: URLSession!
    @ObservationIgnored var coverSession: URLSession?
    @ObservationIgnored let directory: URL
    @ObservationIgnored let library: LocalWorkLibrary?
    @ObservationIgnored let availableCapacityProvider: () -> Int64?

    init(
        directory: URL? = nil,
        library: LocalWorkLibrary? = nil,
        configuration: URLSessionConfiguration? = nil,
        availableCapacity: (() -> Int64?)? = nil
    ) {
        let resolvedDirectory = directory ?? LocalWorkLibrary.shared.directory
        self.directory = resolvedDirectory
        self.library = library ?? (directory == nil ? LocalWorkLibrary.shared : nil)
        self.availableCapacityProvider = availableCapacity ?? { LocalWorkLibrary.availableCapacity(at: resolvedDirectory) }
        super.init()
        do {
            try LocalWorkLibrary.prepareExcludedDirectory(at: self.directory)
            try loadPersistedManifests()
        } catch {
            message = "无法读取下载目录：\(error.localizedDescription)"
            return
        }
        let config: URLSessionConfiguration
        if let configuration {
            config = configuration
        } else {
            #if os(iOS)
            config = .background(withIdentifier: Self.sessionIdentifier)
            config.sessionSendsLaunchEvents = true
            config.isDiscretionary = false
            #else
            config = .default
            #endif
        }
        config.httpMaximumConnectionsPerHost = 2
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        let coverConfig = configuration ?? .default
        coverSession = URLSession(configuration: coverConfig)
        Task { await reconnect() }
    }

    static func key(for track: TrackNode, workID: Int) -> String {
        let identity = track.hash ?? track.downloadSourceURL?.absoluteString ?? track.title
        return DownloadQueueCore.entryKey(workID: workID, identity: identity)
    }

    func workDirectory(for localWorkID: UUID) -> URL {
        directory.appendingPathComponent(localWorkID.uuidString, isDirectory: true)
    }

    func filesDirectory(for localWorkID: UUID) -> URL {
        workDirectory(for: localWorkID).appendingPathComponent("files", isDirectory: true)
    }

    func fileURL(for entry: DownloadEntry) -> URL {
        filesDirectory(for: entry.localWorkID).appendingPathComponent(entry.relativePath)
    }

    func entry(for track: TrackNode, workID: Int) -> DownloadEntry? {
        let key = Self.key(for: track, workID: workID)
        return entries.first { $0.key == key }
    }

    func entry(for track: TrackNode, localWorkID: UUID) -> DownloadEntry? {
        entries.first { $0.localWorkID == localWorkID && $0.trackID == track.id }
    }

    func entries(forLocalWork id: UUID) -> [DownloadEntry] {
        entries.filter { $0.localWorkID == id }
    }

    func localURL(for track: TrackNode, workID: Int) -> URL? {
        guard let entry = entry(for: track, workID: workID) else { return nil }
        return localURL(for: entry)
    }

    func localURL(for entry: DownloadEntry) -> URL? {
        guard entry.state == .completed else { return nil }
        let url = fileURL(for: entry)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func savedWork(id: Int) -> DownloadedWork? { works.first { $0.id == id } }

    func savedWork(localWorkID: UUID) -> DownloadedWork? { works.first { $0.localWorkID == localWorkID } }

    func notifyCatalogChanged() {
        library?.invalidateCatalog()
        catalogRevision += 1
    }

    @discardableResult
    func enqueue(_ files: [TrackNode], work: WorkDetail, tracks: [TrackNode]) -> Bool {
        guard isReady else { return false }
        let pendingFiles = files.filter { file in
            guard file.downloadSourceURL != nil else { return false }
            if let existing = entry(for: file, workID: work.id) {
                return existing.state == .failed || (existing.state == .completed && localURL(for: existing) == nil)
            }
            return true
        }
        let requiredBytes = pendingFiles.reduce(Int64(0)) { $0 + max(Int64($1.size ?? 0), 0) }
        if requiredBytes > 0, let available = availableCapacityProvider(), available < requiredBytes {
            message = "设备空间不足，无法下载所选文件。"
            return false
        }

        let oldEntries = entries
        let oldWorks = works
        let existingWork = savedWork(id: work.id)
        let localWorkID = existingWork?.localWorkID ?? UUID()
        var existingByKey: [String: DownloadEntry] = [:]
        for entry in entries where entry.workID == work.id {
            existingByKey[entry.key] = entry
        }

        var selectedByKey: [String: TrackNode] = [:]
        for track in files where track.downloadSourceURL != nil {
            selectedByKey[Self.key(for: track, workID: work.id)] = track
        }

        let managedKeys = Set(existingByKey.keys).union(selectedByKey.keys)
        guard !managedKeys.isEmpty else { return false }

        let built = Self.buildPrunedTree(
            from: tracks,
            workID: work.id,
            managedKeys: managedKeys,
            existingEntries: existingByKey
        )
        var prunedTracks = built.tracks
        var pathByKey = built.paths

        appendOrphanedRemoteEntries(workID: work.id, into: &prunedTracks, pathByKey: &pathByKey)
        guard let movedEntries = relocateMovedFiles(
            workID: work.id,
            localWorkID: localWorkID,
            pathByKey: pathByKey
        ) else {
            return false
        }

        let added = appendNewDownloadEntries(files, workID: work.id, localWorkID: localWorkID, pathByKey: pathByKey)
        let coverFilename = existingWork?.coverFilename ?? detectRootCover(localWorkID: localWorkID)
        let importedAt = added.isEmpty ? (existingWork?.importedAt ?? Date()) : Date()
        let saved = DownloadedWork(
            localWorkID: localWorkID,
            importedAt: importedAt,
            work: work,
            tracks: prunedTracks,
            coverFilename: coverFilename
        )
        works.removeAll { $0.id == work.id }
        works.append(saved)

        guard persist(localWorkIDs: [localWorkID]) else {
            Self.rollbackMovedFiles(movedEntries)
            entries = oldEntries
            works = oldWorks
            if existingWork == nil {
                try? FileManager.default.removeItem(at: workDirectory(for: localWorkID))
            }
            return false
        }
        message = nil
        notifyCatalogChanged()
        for entry in added { start(entry) }
        downloadCoverIfNeeded(for: saved)
        return true
    }

    func pause(_ id: UUID) {
        guard let index = DownloadQueueCore.pause(id: id, in: &entries) else { return }
        guard persist(localWorkIDs: [entries[index].localWorkID]) else {
            entries[index].state = .downloading
            return
        }
        tasks[id]?.suspend()
    }

    func pauseAll(localWorkID: UUID? = nil) {
        let snapshot = entries
        let targets = DownloadQueueCore.pauseAll(localWorkID: localWorkID, in: &entries)
        guard !targets.isEmpty else { return }
        let affectedWorkIDs = Set(targets.map { entries[$0].localWorkID })
        guard persist(localWorkIDs: affectedWorkIDs) else {
            entries = snapshot
            return
        }
        for idx in targets { tasks[entries[idx].id]?.suspend() }
    }

    func resume(_ id: UUID) {
        guard let index = DownloadQueueCore.resume(id: id, in: &entries) else { return }
        guard persist(localWorkIDs: [entries[index].localWorkID]) else {
            entries[index].state = .paused
            return
        }
        if let task = tasks[id] { task.resume() } else {
            entries[index].received = 0
            start(entries[index])
        }
    }

    func resumeAll(localWorkID: UUID? = nil) {
        let snapshot = entries
        let targets = DownloadQueueCore.resumeAll(localWorkID: localWorkID, in: &entries)
        guard !targets.isEmpty else { return }
        let affectedWorkIDs = Set(targets.map { entries[$0].localWorkID })
        guard persist(localWorkIDs: affectedWorkIDs) else {
            entries = snapshot
            return
        }
        for idx in targets {
            let entry = entries[idx]
            if let task = tasks[entry.id] { task.resume() } else {
                entries[idx].received = 0
                start(entries[idx])
            }
        }
    }

    func retry(_ id: UUID) {
        guard let entry = entries.first(where: { $0.id == id }),
              let snapshot = savedWork(id: entry.workID) else { return }
        enqueue([entry.track], work: snapshot.work, tracks: snapshot.tracks)
    }

    func retryFailed(localWorkID: UUID? = nil) {
        let failed = entries.filter {
            $0.state == .failed && (localWorkID == nil || $0.localWorkID == localWorkID)
        }
        guard !failed.isEmpty else { return }
        let grouped = Dictionary(grouping: failed, by: \.workID)
        for (workID, items) in grouped {
            guard let snapshot = savedWork(id: workID) else { continue }
            enqueue(items.map(\.track), work: snapshot.work, tracks: snapshot.tracks)
        }
    }

    @discardableResult
    func remove(_ ids: Set<UUID>) -> Set<UUID> {
        var removed: Set<UUID> = []
        var touchedWorkIDs: Set<Int> = []
        for entry in entries where ids.contains(entry.id) {
            let task = tasks[entry.id]
            let didSuspend = task?.state == .running
            if didSuspend {
                task?.suspend()
            }
            let url = fileURL(for: entry)
            do {
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                    pruneEmptyParentDirectories(startingAt: url.deletingLastPathComponent(), stopAt: filesDirectory(for: entry.localWorkID))
                }
                tasks.removeValue(forKey: entry.id)?.cancel()
                progressThrottle.reset(entry.id)
                removed.insert(entry.id)
                touchedWorkIDs.insert(entry.workID)
            } catch {
                if didSuspend {
                    task?.resume()
                }
                message = "删除失败：\(error.localizedDescription)"
            }
        }
        guard !removed.isEmpty else { return [] }
        entries.removeAll { removed.contains($0.id) }
        var updatedLocalWorkIDs: Set<UUID> = []
        for workID in touchedWorkIDs {
            let remaining = entries.filter { $0.workID == workID }
            if remaining.isEmpty {
                if let saved = savedWork(id: workID) {
                    let workDir = workDirectory(for: saved.localWorkID)
                    do {
                        if FileManager.default.fileExists(atPath: workDir.path) {
                            try FileManager.default.removeItem(at: workDir)
                        }
                        coverTasks.removeValue(forKey: saved.localWorkID)?.cancel()
                        works.removeAll { $0.id == workID }
                    } catch {
                        message = "删除失败：\(error.localizedDescription)"
                        if let idx = works.firstIndex(where: { $0.id == workID }) {
                            works[idx].tracks = []
                            let localWorkID = works[idx].localWorkID
                            if let cover = works[idx].coverFilename,
                               !FileManager.default.fileExists(atPath: filesDirectory(for: localWorkID).appendingPathComponent(cover).path) {
                                works[idx].coverFilename = detectRootCover(localWorkID: localWorkID)
                            }
                        }
                        updatedLocalWorkIDs.insert(saved.localWorkID)
                    }
                } else {
                    works.removeAll { $0.id == workID }
                }
            } else if let idx = works.firstIndex(where: { $0.id == workID }) {
                let remainingKeys = Set(remaining.map(\.key))
                works[idx].tracks = Self.pruneRemainingTracks(works[idx].tracks, workID: workID, keepingKeys: remainingKeys)
                let localWorkID = works[idx].localWorkID
                if let cover = works[idx].coverFilename,
                   !FileManager.default.fileExists(atPath: filesDirectory(for: localWorkID).appendingPathComponent(cover).path) {
                    works[idx].coverFilename = detectRootCover(localWorkID: localWorkID)
                }
                updatedLocalWorkIDs.insert(localWorkID)
            }
        }
        persist(localWorkIDs: updatedLocalWorkIDs)
        notifyCatalogChanged()
        return removed
    }

    @discardableResult
    func removeWork(localWorkID: UUID) -> Bool {
        let matching = entries.filter { $0.localWorkID == localWorkID }
        guard !matching.isEmpty || works.contains(where: { $0.localWorkID == localWorkID }) else { return true }
        var suspendedTasks: [URLSessionDownloadTask] = []
        for entry in matching {
            if let task = tasks[entry.id], task.state == .running {
                task.suspend()
                suspendedTasks.append(task)
            }
        }
        let workDir = workDirectory(for: localWorkID)
        do {
            if FileManager.default.fileExists(atPath: workDir.path) {
                try FileManager.default.removeItem(at: workDir)
            }
        } catch {
            for task in suspendedTasks {
                task.resume()
            }
            message = "删除失败：\(error.localizedDescription)"
            return false
        }
        for entry in matching {
            tasks.removeValue(forKey: entry.id)?.cancel()
            progressThrottle.reset(entry.id)
        }
        coverTasks.removeValue(forKey: localWorkID)?.cancel()
        entries.removeAll { $0.localWorkID == localWorkID }
        works.removeAll { $0.localWorkID == localWorkID }
        notifyCatalogChanged()
        return true
    }

    private func appendOrphanedRemoteEntries(
        workID: Int,
        into prunedTracks: inout [TrackNode],
        pathByKey: inout [String: (relativePath: String, trackID: String)]
    ) {
        for existing in entries where existing.workID == workID && pathByKey[existing.key] == nil {
            let key = existing.key
            let track = existing.track
            let components = existing.relativePath.split(separator: "/").map(String.init)
            guard let leafName = components.last else { continue }
            let leafNode = TrackNode(
                type: track.type,
                title: leafName,
                hash: track.hash,
                duration: track.duration,
                children: nil,
                mediaStreamUrl: track.mediaStreamUrl,
                mediaDownloadUrl: track.mediaDownloadUrl,
                size: track.size
            )
            Self.insertNode(leafNode, folderComponents: Array(components.dropLast()), into: &prunedTracks)
            pathByKey[key] = (relativePath: existing.relativePath, trackID: existing.trackID)
        }
    }

    private func relocateMovedFiles(
        workID: Int,
        localWorkID: UUID,
        pathByKey: [String: (relativePath: String, trackID: String)]
    ) -> [FileMove]? {
        var updatedEntries = entries
        var moves: [FileMove] = []
        for index in entries.indices where entries[index].workID == workID {
            let entry = entries[index]
            guard let mapped = pathByKey[entry.key],
                  mapped.relativePath != entry.relativePath else { continue }
            let destination = filesDirectory(for: localWorkID).appendingPathComponent(mapped.relativePath)
            moves.append((fileURL(for: entry), destination))
            updatedEntries[index] = DownloadEntry(
                id: entry.id,
                key: entry.key,
                workID: entry.workID,
                localWorkID: localWorkID,
                trackID: mapped.trackID,
                track: entry.track,
                relativePath: mapped.relativePath,
                state: entry.state,
                received: entry.received,
                expected: entry.expected,
                error: entry.error
            )
        }
        do {
            let completed = try Self.moveFiles(moves)
            entries = updatedEntries
            return completed
        } catch {
            message = "保存下载目录失败：\(error.localizedDescription)"
            return nil
        }
    }

    private func appendNewDownloadEntries(
        _ files: [TrackNode],
        workID: Int,
        localWorkID: UUID,
        pathByKey: [String: (relativePath: String, trackID: String)]
    ) -> [DownloadEntry] {
        var added: [DownloadEntry] = []
        for track in files where track.downloadSourceURL != nil {
            let key = Self.key(for: track, workID: workID)
            guard let mapped = pathByKey[key] else { continue }
            if let existing = entries.first(where: { $0.key == key }) {
                if existing.state != .failed && (existing.state != .completed || localURL(for: existing) != nil) { continue }
                entries.removeAll { $0.id == existing.id }
            }
            let entry = DownloadEntry(
                id: UUID(),
                key: key,
                workID: workID,
                localWorkID: localWorkID,
                trackID: mapped.trackID,
                track: track,
                relativePath: mapped.relativePath,
                state: .downloading,
                expected: Int64(track.size ?? 0)
            )
            entries.append(entry)
            added.append(entry)
        }
        return added
    }
}

extension DownloadStore {
    func cardBadge(forLocalWork id: UUID) -> (text: String, symbol: String)? {
        _ = queueRevision
        let summary = DownloadSummary(entries: storedEntries.filter { $0.localWorkID == id })
        guard let text = summary.cardBadgeText else { return nil }
        return (text, summary.cardBadgeSymbol)
    }

    func applyProgress(_ id: UUID, received: Int64, expected: Int64) {
        guard let index = storedEntries.firstIndex(where: { $0.id == id }),
              storedEntries[index].state == .downloading || storedEntries[index].state == .paused else { return }
        storedEntries[index].received = received
        if expected > 0 { storedEntries[index].expected = expected }
        byteRevision &+= 1
    }
}

/// Selection and playback share the same subtitle matching rule.
@MainActor
enum DownloadSelection {
    static func includingSubtitles(_ selected: [TrackNode], in nodes: [TrackNode], workID: Int) -> [TrackNode] {
        var files = selected
        let selectedKeys = Set(selected.map { DownloadStore.key(for: $0, workID: workID) })
        func visit(_ siblings: [TrackNode]) {
            for node in siblings {
                if node.isFolder {
                    visit(node.children ?? [])
                } else if node.isPlayable, selectedKeys.contains(DownloadStore.key(for: node, workID: workID)),
                          let subtitle = siblings.matchingSubtitle(for: node), subtitle.downloadSourceURL != nil {
                    files.append(subtitle)
                }
            }
        }
        visit(nodes)
        var seen: Set<String> = []
        return files.filter { seen.insert(DownloadStore.key(for: $0, workID: workID)).inserted }
    }
}
