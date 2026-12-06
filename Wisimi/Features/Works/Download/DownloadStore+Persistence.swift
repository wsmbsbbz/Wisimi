import Foundation
import WisimiCore

extension DownloadStore {
    @discardableResult
    func persist(localWorkIDs: Set<UUID> = []) -> Bool {
        do {
            let data = try JSONEncoder().encode(DownloadManifest(entries: entries, works: works))
            try data.write(to: directory.appendingPathComponent(".downloads.json"), options: .atomic)
            for saved in works where localWorkIDs.contains(saved.localWorkID) {
                try persistLocalManifest(for: saved)
            }
            return true
        } catch {
            message = "保存下载记录失败：\(error.localizedDescription)"
            return false
        }
    }

    func persistLocalManifest(for saved: DownloadedWork) throws {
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
        let entry = LocalWorkEntry(
            id: saved.localWorkID,
            importedAt: saved.importedAt,
            folderName: saved.work.title,
            metadata: metadata,
            hasSubtitle: Self.containsSubtitle(in: saved.tracks)
                || saved.work.hasSubtitle
                || AISubtitleStorage.hasStoredSubtitles(in: workDir),
            metadataWarning: nil,
            needsDLsiteSync: false,
            onlineWorkID: saved.work.id,
            byteCount: bytes
        )
        let manifest = LocalWorkManifest(entry: entry, tracks: Self.localManifestTracks(from: saved.tracks))
        try JSONEncoder().encode(manifest).write(to: workDir.appendingPathComponent("index.json"), options: .atomic)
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
        var changed = false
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
                changed = true
            } else if entry.state == .completed && !FileManager.default.fileExists(atPath: file.path) {
                entries[index].state = .failed
                entries[index].error = "文件缺失，请重新下载"
                changed = true
            } else if entry.state == .downloading && tasks[entry.id] == nil {
                entries[index].state = .failed
                entries[index].error = "下载已中断，请重试"
                changed = true
            }
        }
        let orphanedWorks = works.filter { work in !entries.contains { $0.localWorkID == work.localWorkID } }
        for orphan in orphanedWorks {
            try? FileManager.default.removeItem(at: workDirectory(for: orphan.localWorkID))
            changed = true
        }
        works.removeAll { work in !entries.contains { $0.localWorkID == work.localWorkID } }
        if changed || !works.isEmpty {
            persist(localWorkIDs: Set(works.map(\.localWorkID)))
        }
        if changed {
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

    static func defaultAvailableCapacity(at directory: URL) -> Int64? {
        let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? values?.volumeAvailableCapacity.map(Int64.init)
    }

    static func containsSubtitle(in tracks: [TrackNode]) -> Bool {
        tracks.contains { node in
            node.isFolder ? containsSubtitle(in: node.children ?? []) : node.isSubtitle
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
}
