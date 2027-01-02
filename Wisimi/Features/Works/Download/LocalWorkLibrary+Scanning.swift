import AVFoundation
import Foundation
import OSLog
import WisimiCore

private struct DirectoryScanSummary {
    var playable = false
    var hasSubtitle = false
    var images: Set<String> = []
    var bytes: Int64 = 0
}

extension LocalWorkLibrary {
    func coordinatedRead<T>(_ source: URL, _ operation: (URL) throws -> T) throws -> T {
        try Task.checkCancellation()
        let accessing = source.startAccessingSecurityScopedResource()
        guard accessing || !requiresSecurityScope else { throw LocalLibraryError.accessDenied }
        defer { if accessing { source.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(readingItemAt: source, options: .withoutChanges, error: &coordinationError) { url in
            result = Result { try operation(url) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw LocalLibraryError.accessDenied }
        return try result.get()
    }

    func scan(_ root: URL, id: UUID) throws -> (entry: LocalWorkEntry, tracks: [TrackNode], bytes: Int64) {
        var scan = DirectoryScanSummary()
        let tracks = try scanDirectory(root, prefix: "", scan: &scan)
        guard scan.playable else { throw LocalLibraryError.noMedia }
        var metadata = LocalWorkMetadata()
        var warning: String?
        let json = root.appendingPathComponent("wisimi.json")
        let hasLocalJSON = files.fileExists(atPath: json.path)
        if hasLocalJSON {
            do {
                let values = try json.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                if values.isRegularFile == true, values.isSymbolicLink == false, let size = values.fileSize, size <= 256 * 1024 {
                    metadata = try JSONDecoder().decode(LocalWorkMetadata.self, from: Data(contentsOf: json))
                } else {
                    warning = "无法读取 wisimi.json，已使用文件夹信息。"
                }
            } catch {
                warning = "无法读取 wisimi.json，已使用文件夹信息。"
            }
        }
        if let cover = metadata.cover, !scan.images.contains(cover) {
            warning = "wisimi.json 的封面未找到，已使用默认封面。"
            metadata.cover = nil
        }
        metadata.cover = metadata.cover ?? DownloadQueueCore.rootCoverFilenames.first(where: scan.images.contains)
        let folderName = root.lastPathComponent
        let needsSync = !hasLocalJSON && RJCodeExtractor.extract(from: folderName) != nil
        let entry = LocalWorkEntry(id: id, importedAt: Date(), folderName: folderName, metadata: metadata,
                                   hasSubtitle: scan.hasSubtitle, metadataWarning: warning, needsDLsiteSync: needsSync,
                                   onlineWorkID: nil, byteCount: scan.bytes)
        return (entry, tracks, scan.bytes)
    }

    private func scanDirectory(_ folder: URL, prefix: String, scan: inout DirectoryScanSummary) throws -> [TrackNode] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isPackageKey, .fileSizeKey]
        let children = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        return try children.compactMap { url in
            try Task.checkCancellation()
            let values = try url.resourceValues(forKeys: keys)
            guard values.isSymbolicLink == false, values.isPackage != true else { return nil }
            let name = url.lastPathComponent
            let path = prefix + name
            if values.isDirectory == true {
                let tracks = try scanDirectory(url, prefix: path + "/", scan: &scan)
                guard !tracks.isEmpty else { return nil }
                return TrackNode(type: "folder", title: name, hash: path, duration: nil, children: tracks,
                                 mediaStreamUrl: nil, mediaDownloadUrl: nil, size: nil)
            }
            guard values.isRegularFile == true else { return nil }
            let type: String
            switch url.pathExtension.lowercased() {
            case "mp3", "m4a", "aac", "wav", "flac", "aif", "aiff", "caf":
                type = "audio"
                scan.playable = true
            case "mp4":
                type = "video"
                scan.playable = true
            case "lrc", "vtt", "srt":
                type = "text"
                scan.hasSubtitle = true
            case "txt", "md", "log":
                type = "text"
            case "jpg", "jpeg", "png", "webp", "gif":
                type = "image"
                scan.images.insert(path)
            default:
                return nil
            }
            scan.bytes += Int64(values.fileSize ?? 0)
            return TrackNode(type: type, title: name, hash: path, duration: nil, children: nil,
                             mediaStreamUrl: nil, mediaDownloadUrl: nil, size: values.fileSize)
        }
    }

    func copy(_ tracks: [TrackNode], from source: URL, to destination: URL) throws {
        for track in tracks {
            try Task.checkCancellation()
            let input = source.appendingPathComponent(track.title)
            let output = destination.appendingPathComponent(track.title)
            if let children = track.children {
                try files.createDirectory(at: output, withIntermediateDirectories: false)
                try copy(children, from: input, to: output)
            } else {
                try files.copyItem(at: input, to: output)
                let values = try output.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink == false else { throw LocalLibraryError.accessDenied }
            }
        }
    }

    func resolve(_ tracks: [TrackNode], in root: URL) -> [TrackNode] {
        tracks.map { track in
            let url = root.appendingPathComponent(track.title)
            let exists = !track.isFolder && files.fileExists(atPath: url.path)
            return TrackNode(type: track.type, title: track.title, hash: track.hash, duration: track.duration,
                             children: track.children.map { resolve($0, in: url) },
                             mediaStreamUrl: exists ? url.absoluteString : nil,
                             mediaDownloadUrl: nil, size: track.size)
        }
    }

    /// Computes total logical byte size of regular non-symlink files inside `root` (recursively).
    nonisolated static func directoryByteCount(at root: URL, fileManager: FileManager = .default) throws -> Int64 {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return 0
        }
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles],
            errorHandler: { url, error in
                logger.warning("计算目录大小时访问失败（\(url.lastPathComponent, privacy: .public)）：\(error.localizedDescription, privacy: .public)")
                return true
            }
        ) else {
            return 0
        }
        var total: Int64 = 0
        while let item = enumerator.nextObject() {
            try Task.checkCancellation()
            guard let url = item as? URL else { continue }
            let values: URLResourceValues
            do {
                values = try url.resourceValues(forKeys: Set(keys))
            } catch {
                logger.warning("读取文件大小属性失败（\(url.lastPathComponent, privacy: .public)）：\(error.localizedDescription, privacy: .public)")
                continue
            }
            if values.isSymbolicLink == true {
                if values.isDirectory == true {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard values.isRegularFile == true else { continue }
            total += Int64(max(values.fileSize ?? 0, 0))
        }
        return total
    }

    /// Computes total disk bytes occupied by a local work's media files and AI subtitle storage.
    nonisolated static func workDiskUsageBytes(
        for id: UUID,
        in directory: URL,
        fileManager: FileManager = .default
    ) throws -> Int64 {
        let workDir = directory.appendingPathComponent(id.uuidString, isDirectory: true)
        let filesDir = workDir.appendingPathComponent("files", isDirectory: true)
        let aiSubtitlesDir = workDir.appendingPathComponent("ai-subtitles", isDirectory: true)
        return try directoryByteCount(at: filesDir, fileManager: fileManager)
            + directoryByteCount(at: aiSubtitlesDir, fileManager: fileManager)
    }

    func refreshCachedByteCount(for id: UUID) throws {
        guard let index = catalog?.firstIndex(where: { $0.id == id }) else { return }
        catalog?[index].byteCount = try Self.workDiskUsageBytes(for: id, in: directory, fileManager: files)
    }

    func decodeCatalogEntry(in folder: URL, id: UUID) throws -> LocalWorkEntry {
        let index = folder.appendingPathComponent("index.json")
        let header = try JSONDecoder().decode(ManifestHeader.self, from: Data(contentsOf: index))
        guard header.entry.id == id else { throw CocoaError(.fileReadCorruptFile) }
        var entry = header.entry
        entry.byteCount = try Self.workDiskUsageBytes(for: id, in: directory, fileManager: files)
        return entry
    }

    func enrichMissingDurations(
        in manifest: LocalWorkManifest,
        root: URL
    ) async -> (manifest: LocalWorkManifest, changed: Bool) {
        let targets = collectMissingDurationTargets(in: manifest.tracks, root: root)
        guard !targets.isEmpty else { return (manifest, false) }

        let loaded = await loadDurations(for: targets)
        guard !loaded.isEmpty else { return (manifest, false) }

        let updatedTracks = applyDurations(loaded, to: manifest.tracks)
        var metadata = manifest.entry.metadata
        if metadata.duration == nil {
            let total = totalPlayableDuration(in: updatedTracks)
            if total > 0 { metadata.duration = total }
        }
        let updatedEntry = manifest.entry.updating(
            metadata: metadata,
            needsDLsiteSync: manifest.entry.needsDLsiteSync,
            warning: manifest.entry.metadataWarning
        )
        return (LocalWorkManifest(entry: updatedEntry, tracks: updatedTracks), true)
    }

    private func collectMissingDurationTargets(in tracks: [TrackNode], root: URL) -> [(id: String, url: URL)] {
        var targets: [(id: String, url: URL)] = []
        for track in tracks {
            let url = root.appendingPathComponent(track.title)
            if let children = track.children {
                targets.append(contentsOf: collectMissingDurationTargets(in: children, root: url))
            } else if track.isPlayable, track.duration == nil, files.fileExists(atPath: url.path) {
                targets.append((track.id, url))
            }
        }
        return targets
    }

    private func loadDurations(for targets: [(id: String, url: URL)]) async -> [String: Double] {
        let maxConcurrency = 4
        return await withTaskGroup(of: (String, Double?).self) { group in
            var index = 0
            for _ in 0..<min(maxConcurrency, targets.count) {
                let target = targets[index]
                index += 1
                group.addTask { (target.id, await Self.readDuration(at: target.url)) }
            }
            var result: [String: Double] = [:]
            while let (id, duration) = await group.next() {
                if let duration { result[id] = duration }
                if index < targets.count {
                    let target = targets[index]
                    index += 1
                    group.addTask { (target.id, await Self.readDuration(at: target.url)) }
                }
            }
            return result
        }
    }

    nonisolated private static func readDuration(at url: URL) async -> Double? {
        let asset = AVURLAsset(url: url)
        do {
            let seconds = try await asset.load(.duration).seconds
            guard seconds.isFinite, seconds > 0 else { return nil }
            return seconds
        } catch is CancellationError {
            return nil
        } catch {
            logger.warning("读取音轨时长失败（\(DiagnosticRedactor.shortHash(url.lastPathComponent), privacy: .public)）：\(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func applyDurations(_ durations: [String: Double], to tracks: [TrackNode]) -> [TrackNode] {
        tracks.map { track in
            let updatedDuration = track.duration ?? durations[track.id]
            return TrackNode(
                type: track.type,
                title: track.title,
                hash: track.hash,
                duration: updatedDuration,
                children: track.children.map { applyDurations(durations, to: $0) },
                mediaStreamUrl: track.mediaStreamUrl,
                mediaDownloadUrl: track.mediaDownloadUrl,
                size: track.size
            )
        }
    }

    private func totalPlayableDuration(in tracks: [TrackNode]) -> Double {
        tracks.reduce(0) { sum, track in
            if let children = track.children {
                return sum + totalPlayableDuration(in: children)
            }
            return sum + (track.isPlayable ? (track.duration ?? 0) : 0)
        }
    }
}
