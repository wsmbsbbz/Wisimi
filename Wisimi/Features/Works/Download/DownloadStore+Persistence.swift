import Foundation
import OSLog
import WisimiCore

extension DownloadStore {
    func loadPersistedManifests() throws {
        let folders = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: .skipsHiddenFiles
        )
        var loadedEntries: [DownloadEntry] = []
        var loadedWorks: [DownloadedWork] = []
        var corruptCount = 0
        for folder in folders {
            guard let id = UUID(uuidString: folder.lastPathComponent) else { continue }
            let indexURL = folder.appendingPathComponent("index.json")
            guard FileManager.default.fileExists(atPath: indexURL.path) else {
                corruptCount += 1
                LocalWorkLibrary.logger.warning("下载目录缺少 index.json（\(id.uuidString, privacy: .public)）")
                continue
            }
            do {
                let manifest = try LocalWorkLibrary.manifestLock.withLock {
                    let data = try Data(contentsOf: indexURL)
                    return try JSONDecoder().decode(LocalWorkManifest.self, from: data)
                }
                guard manifest.entry.id == id else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                guard let record = manifest.downloadRecord else { continue }
                guard record.entries.allSatisfy({ $0.localWorkID == id }) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                loadedWorks.append(DownloadedWork(
                    localWorkID: id,
                    importedAt: manifest.entry.importedAt,
                    work: record.work,
                    tracks: record.tracks,
                    coverFilename: record.coverFilename
                ))
                loadedEntries.append(contentsOf: record.entries)
            } catch {
                corruptCount += 1
                LocalWorkLibrary.logger.error(
                    "跳过无法解析的下载清单（\(id.uuidString, privacy: .public)）：\(error.localizedDescription, privacy: .public)"
                )
            }
        }
        works = loadedWorks
        entries = loadedEntries
        if corruptCount > 0 {
            message = "有 \(corruptCount) 个作品清单损坏，已跳过加载。"
        }
    }

    @discardableResult
    func persist(localWorkIDs: Set<UUID>) -> Bool {
        guard !localWorkIDs.isEmpty else { return true }
        let targets = works.filter { localWorkIDs.contains($0.localWorkID) }
        guard !targets.isEmpty else { return true }
        LocalWorkLibrary.manifestLock.lock()
        defer { LocalWorkLibrary.manifestLock.unlock() }
        var backups: [(url: URL, previousData: Data?)] = []
        do {
            for saved in targets {
                let indexURL = workDirectory(for: saved.localWorkID).appendingPathComponent("index.json")
                let previousData: Data?
                if FileManager.default.fileExists(atPath: indexURL.path) {
                    previousData = try Data(contentsOf: indexURL)
                } else {
                    previousData = nil
                }
                try persistLocalManifestLocked(for: saved)
                backups.append((indexURL, previousData))
            }
            return true
        } catch {
            for backup in backups.reversed() {
                do {
                    if let previousData = backup.previousData {
                        try previousData.write(to: backup.url, options: .atomic)
                    } else {
                        try FileManager.default.removeItem(at: backup.url)
                    }
                } catch {
                    LocalWorkLibrary.logger.error(
                        "回滚下载清单失败（\(backup.url.path, privacy: .public)）：\(error.localizedDescription, privacy: .public)"
                    )
                }
            }
            message = "保存下载记录失败：\(error.localizedDescription)"
            return false
        }
    }

    private func persistLocalManifestLocked(for saved: DownloadedWork) throws {
        let workDir = workDirectory(for: saved.localWorkID)
        let filesDir = filesDirectory(for: saved.localWorkID)
        try FileManager.default.createDirectory(at: filesDir, withIntermediateDirectories: true)
        let workEntries = entries.filter { $0.localWorkID == saved.localWorkID }
        let bytes = workEntries.reduce(Int64(0)) { total, entry in
            guard localURL(for: entry) != nil else { return total }
            return total + entry.received
        }
        let metadata = LocalWorkMetadata(
            title: saved.work.title,
            circle: saved.work.name,
            duration: saved.work.duration,
            rating: saved.work.rateAverage,
            sales: saved.work.dlCount,
            catalogCode: saved.work.rjCode,
            tags: saved.work.tags.map(\.name),
            voiceActors: saved.work.vas.map(\.name),
            cover: saved.coverFilename
        )
        let indexURL = workDir.appendingPathComponent("index.json")
        var mergedTracks = Self.localManifestTracks(from: saved.tracks)
        if FileManager.default.fileExists(atPath: indexURL.path) {
            do {
                let existingData = try Data(contentsOf: indexURL)
                let existing = try JSONDecoder().decode(LocalWorkManifest.self, from: existingData)
                let existingAITracks = Self.extractAISubtitleNodes(from: existing.tracks)
                mergedTracks = Self.mergeAISubtitleNodes(existingAITracks, into: mergedTracks)
            } catch {
                LocalWorkLibrary.logger.warning(
                    "读取旧清单以保留 AI 字幕节点失败（\(saved.localWorkID.uuidString, privacy: .public)）：\(error.localizedDescription, privacy: .public)"
                )
            }
        }
        let entry = LocalWorkEntry(
            id: saved.localWorkID,
            importedAt: saved.importedAt,
            folderName: saved.work.title,
            metadata: metadata,
            hasSubtitle: mergedTracks.containsSubtitle
                || saved.work.hasSubtitle
                || AISubtitleStorage.hasStoredSubtitles(in: workDir),
            metadataWarning: nil,
            needsDLsiteSync: false,
            onlineWorkID: saved.work.id,
            byteCount: bytes
        )
        let record = DownloadWorkRecord(
            work: saved.work,
            tracks: saved.tracks,
            coverFilename: saved.coverFilename,
            entries: workEntries
        )
        let manifest = LocalWorkManifest(
            entry: entry,
            tracks: mergedTracks,
            downloadRecord: record
        )
        try JSONEncoder().encode(manifest).write(to: indexURL, options: .atomic)
    }

    private static func extractAISubtitleNodes(from nodes: [TrackNode], prefix: String = "") -> [String: [TrackNode]] {
        var collected: [String: [TrackNode]] = [:]
        for node in nodes {
            if let children = node.children {
                let nextPrefix = prefix.isEmpty ? node.title : "\(prefix)/\(node.title)"
                let nested = extractAISubtitleNodes(from: children, prefix: nextPrefix)
                collected.merge(nested) { $0 + $1 }
            } else if let parsed = SubtitleFileNaming.parse(fileName: node.title), parsed.origin == .ai {
                collected[prefix, default: []].append(node)
            }
        }
        return collected
    }

    private static func mergeAISubtitleNodes(
        _ aiNodesByPrefix: [String: [TrackNode]],
        into nodes: [TrackNode],
        prefix: String = ""
    ) -> [TrackNode] {
        guard !aiNodesByPrefix.isEmpty else { return nodes }
        var result = nodes.map { node -> TrackNode in
            guard let children = node.children else { return node }
            let nextPrefix = prefix.isEmpty ? node.title : "\(prefix)/\(node.title)"
            let mergedChildren = mergeAISubtitleNodes(aiNodesByPrefix, into: children, prefix: nextPrefix)
            return TrackNode(
                type: node.type,
                title: node.title,
                hash: node.hash,
                duration: node.duration,
                children: mergedChildren,
                mediaStreamUrl: node.mediaStreamUrl,
                mediaDownloadUrl: node.mediaDownloadUrl,
                size: node.size
            )
        }
        if let aiNodes = aiNodesByPrefix[prefix] {
            for aiNode in aiNodes where !result.contains(where: { $0.title == aiNode.title }) {
                result.append(aiNode)
            }
        }
        return result
    }

    func reconnect() async {
        let existing = await session.allTasks
        for task in existing {
            guard let task = task as? URLSessionDownloadTask,
                  let id = task.taskDescription.flatMap(UUID.init(uuidString:)),
                  let entry = entries.first(where: { $0.id == id }),
                  entry.state == .downloading || entry.state == .paused else {
                task.cancel()
                continue
            }
            tasks[id] = task
            if entry.state == .paused { task.suspend() } else { task.resume() }
        }
        var changedWorkIDs: Set<UUID> = []
        for index in entries.indices {
            let entry = entries[index]
            let file = fileURL(for: entry)
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if entry.state != .completed, size > 0,
               (entry.track.size ?? 0) <= 0 || entry.track.size == size {
                tasks.removeValue(forKey: entry.id)?.cancel()
                entries[index].state = .completed
                entries[index].received = Int64(size)
                entries[index].expected = Int64(size)
                entries[index].error = nil
                changedWorkIDs.insert(entry.localWorkID)
            } else if entry.state == .completed && !FileManager.default.fileExists(atPath: file.path) {
                entries[index].state = .failed
                entries[index].error = "文件缺失，请重新下载"
                changedWorkIDs.insert(entry.localWorkID)
            } else if entry.state == .downloading && tasks[entry.id] == nil {
                entries[index].state = .failed
                entries[index].error = "下载已中断，请重试"
                changedWorkIDs.insert(entry.localWorkID)
            }
        }
        let orphanedWorks = works.filter { work in !entries.contains { $0.localWorkID == work.localWorkID } }
        var removedOrphanIDs: Set<UUID> = []
        for orphan in orphanedWorks {
            let orphanDir = workDirectory(for: orphan.localWorkID)
            do {
                if FileManager.default.fileExists(atPath: orphanDir.path) {
                    try FileManager.default.removeItem(at: orphanDir)
                }
                removedOrphanIDs.insert(orphan.localWorkID)
            } catch {
                LocalWorkLibrary.logger.error(
                    "清理孤立下载目录失败（\(orphan.localWorkID.uuidString, privacy: .public)）：\(error.localizedDescription, privacy: .public)"
                )
            }
        }
        if !removedOrphanIDs.isEmpty {
            works.removeAll { removedOrphanIDs.contains($0.localWorkID) }
        }
        if !changedWorkIDs.isEmpty {
            persist(localWorkIDs: changedWorkIDs)
        }
        if !changedWorkIDs.isEmpty || !removedOrphanIDs.isEmpty {
            notifyCatalogChanged()
        }
        isReady = true
    }

    func detectRootCover(localWorkID: UUID) -> String? {
        let rootFiles = filesDirectory(for: localWorkID)
        for name in DownloadQueueCore.rootCoverFilenames
            where FileManager.default.fileExists(atPath: rootFiles.appendingPathComponent(name).path) {
            return name
        }
        return nil
    }

    func pruneEmptyParentDirectories(startingAt folder: URL, stopAt root: URL) {
        let rootPath = root.standardizedFileURL.path
        var current = folder.standardizedFileURL
        while current.path.hasPrefix(rootPath), current.path != rootPath {
            guard let contents = try? FileManager.default.contentsOfDirectory(atPath: current.path),
                  contents.isEmpty else { break }
            try? FileManager.default.removeItem(at: current)
            current = current.deletingLastPathComponent()
        }
    }

    static func buildPrunedTree(
        from nodes: [TrackNode],
        workID: Int,
        managedKeys: Set<String>,
        existingEntries: [String: DownloadEntry]
    ) -> (tracks: [TrackNode], paths: [String: (relativePath: String, trackID: String)]) {
        var paths: [String: (relativePath: String, trackID: String)] = [:]

        func walk(_ siblings: [TrackNode], prefix: String) -> [TrackNode] {
            var usedNames: Set<String> = []
            var result: [TrackNode] = []
            for node in siblings {
                if node.isFolder {
                    let folderName = DownloadQueueCore.sanitizedPathComponent(node.title, used: &usedNames)
                    let nextPrefix = prefix.isEmpty ? folderName : "\(prefix)/\(folderName)"
                    let children = walk(node.children ?? [], prefix: nextPrefix)
                    guard !children.isEmpty else { continue }
                    result.append(TrackNode(
                        type: node.type,
                        title: folderName,
                        hash: node.hash ?? nextPrefix,
                        duration: node.duration,
                        children: children,
                        mediaStreamUrl: nil,
                        mediaDownloadUrl: nil,
                        size: nil
                    ))
                } else {
                    let key = Self.key(for: node, workID: workID)
                    guard managedKeys.contains(key) else { continue }
                    let preferredName = (existingEntries[key]?.relativePath as NSString?)?.lastPathComponent
                    let fileName = DownloadQueueCore.sanitizedPathComponent(preferredName ?? node.title, used: &usedNames)
                    let relativePath = prefix.isEmpty ? fileName : "\(prefix)/\(fileName)"
                    let trackID = node.hash ?? relativePath
                    paths[key] = (relativePath, trackID)
                    result.append(TrackNode(
                        type: node.type,
                        title: fileName,
                        hash: node.hash,
                        duration: node.duration,
                        children: nil,
                        mediaStreamUrl: node.mediaStreamUrl,
                        mediaDownloadUrl: node.mediaDownloadUrl,
                        size: node.size
                    ))
                }
            }
            return result
        }

        return (walk(nodes, prefix: ""), paths)
    }

    static func insertNode(_ leaf: TrackNode, folderComponents: [String], into nodes: inout [TrackNode]) {
        guard let first = folderComponents.first else {
            nodes.append(leaf)
            return
        }
        if let index = nodes.firstIndex(where: { $0.isFolder && $0.title == first }) {
            var children = nodes[index].children ?? []
            insertNode(leaf, folderComponents: Array(folderComponents.dropFirst()), into: &children)
            nodes[index] = TrackNode(
                type: nodes[index].type,
                title: nodes[index].title,
                hash: nodes[index].hash,
                duration: nodes[index].duration,
                children: children,
                mediaStreamUrl: nil,
                mediaDownloadUrl: nil,
                size: nil
            )
        } else {
            var children: [TrackNode] = []
            insertNode(leaf, folderComponents: Array(folderComponents.dropFirst()), into: &children)
            nodes.append(TrackNode(
                type: "folder",
                title: first,
                hash: nil,
                duration: nil,
                children: children,
                mediaStreamUrl: nil,
                mediaDownloadUrl: nil,
                size: nil
            ))
        }
    }

    static func localManifestTracks(from nodes: [TrackNode], prefix: String = "") -> [TrackNode] {
        nodes.map { node in
            let nextPrefix = prefix.isEmpty ? node.title : "\(prefix)/\(node.title)"
            return TrackNode(
                type: node.type,
                title: node.title,
                hash: node.hash ?? nextPrefix,
                duration: node.duration,
                children: node.isFolder ? localManifestTracks(from: node.children ?? [], prefix: nextPrefix) : nil,
                mediaStreamUrl: nil,
                mediaDownloadUrl: nil,
                size: node.isFolder ? nil : node.size
            )
        }
    }

    static func pruneRemainingTracks(_ nodes: [TrackNode], workID: Int, keepingKeys: Set<String>) -> [TrackNode] {
        nodes.compactMap { node in
            if node.isFolder {
                let children = pruneRemainingTracks(node.children ?? [], workID: workID, keepingKeys: keepingKeys)
                guard !children.isEmpty else { return nil }
                return TrackNode(
                    type: node.type,
                    title: node.title,
                    hash: node.hash,
                    duration: node.duration,
                    children: children,
                    mediaStreamUrl: nil,
                    mediaDownloadUrl: nil,
                    size: nil
                )
            }
            return keepingKeys.contains(Self.key(for: node, workID: workID)) ? node : nil
        }
    }

    struct MovedFileRecord {
        let oldURL: URL
        let newURL: URL
        let backupURL: URL?
    }

    static func rollbackMovedFiles(_ movedEntries: [MovedFileRecord]) {
        let files = FileManager.default
        for moved in movedEntries.reversed() {
            if files.fileExists(atPath: moved.newURL.path) {
                do {
                    try files.moveItem(at: moved.newURL, to: moved.oldURL)
                } catch {
                    LocalWorkLibrary.logger.error("回滚下载文件移动失败（\(moved.newURL.lastPathComponent, privacy: .public)）：\(error.localizedDescription, privacy: .public)")
                }
            }
            if let backupURL = moved.backupURL, files.fileExists(atPath: backupURL.path) {
                do {
                    try files.moveItem(at: backupURL, to: moved.newURL)
                } catch {
                    LocalWorkLibrary.logger.error("回滚下载文件备份失败（\(backupURL.lastPathComponent, privacy: .public)）：\(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    static func cleanupBackupFiles(_ movedEntries: [MovedFileRecord]) {
        let files = FileManager.default
        for moved in movedEntries {
            if let backupURL = moved.backupURL, files.fileExists(atPath: backupURL.path) {
                do {
                    try files.removeItem(at: backupURL)
                } catch {
                    LocalWorkLibrary.logger.warning("清理下载备份文件失败（\(backupURL.lastPathComponent, privacy: .public)）：\(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    static func isSameFile(_ lhs: URL, _ rhs: URL) -> Bool {
        if lhs.standardizedFileURL == rhs.standardizedFileURL { return true }
        do {
            let lhsID = try lhs.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
            let rhsID = try rhs.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
            if let lhsID, let rhsID {
                return lhsID.isEqual(rhsID)
            }
        } catch {
            LocalWorkLibrary.logger.debug("比较文件标识失败：\(error.localizedDescription, privacy: .public)")
        }
        return false
    }
}
