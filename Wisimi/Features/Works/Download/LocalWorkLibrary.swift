import AVFoundation
import Foundation
import OSLog
import WisimiCore

actor LocalWorkLibrary: WorkCatalog {
    static let shared = LocalWorkLibrary()
    private nonisolated static let logger = Logger(subsystem: "com.wsmbsbbz.wisimi", category: "LocalWorkLibrary")

    private struct ManifestHeader: Decodable {
        let entry: LocalWorkEntry
    }

    private struct Scan {
        var playable = false
        var hasSubtitle = false
        var images: Set<String> = []
        var bytes: Int64 = 0
    }

    nonisolated let directory: URL
    private let requiresSecurityScope: Bool
    private let dlsiteClient: any DLsiteMetadataFetching
    private let files = FileManager.default
    private var isPrepared = false
    private var catalog: [LocalWorkEntry]?
    private var unreadableCount = 0

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "LocalWorks", directoryHint: .isDirectory),
         requiresSecurityScope: Bool = true,
         dlsiteClient: any DLsiteMetadataFetching = DLsiteMetadataClient()) {
        self.directory = directory
        self.requiresSecurityScope = requiresSecurityScope
        self.dlsiteClient = dlsiteClient
    }

    func page(_ number: Int, pageSize: Int, refresh: Bool) throws -> WorkCatalogPage {
        precondition(pageSize > 0)
        if refresh || catalog == nil { try loadCatalog() }
        let entries = catalog ?? []
        let pageCount = entries.isEmpty ? 1 : (entries.count - 1) / pageSize + 1
        let currentPage = min(max(number, 1), pageCount)
        let start = (currentPage - 1) * pageSize
        let works = entries.dropFirst(start).prefix(pageSize).map { entry in
            entry.presentation(in: contentDirectory(for: entry.id)).card
        }
        let totalBytes = entries.reduce(Int64(0)) { $0 + max($1.byteCount, 0) }
        return WorkCatalogPage(works: works,
                               pagination: WorksPagination(currentPage: currentPage, pageSize: pageSize, totalCount: entries.count),
                               unreadableCount: unreadableCount,
                               totalBytes: totalBytes)
    }

    func invalidateCatalog() {
        catalog = nil
    }

    private func loadCatalog() throws {
        try prepareDirectory()
        let folders = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        var entries: [LocalWorkEntry] = []
        var failed = 0
        for folder in folders {
            try Task.checkCancellation()
            guard let id = UUID(uuidString: folder.lastPathComponent) else { continue }
            do {
                let index = folder.appendingPathComponent("index.json")
                let header = try JSONDecoder().decode(ManifestHeader.self, from: Data(contentsOf: index))
                guard header.entry.id == id else { throw CocoaError(.fileReadCorruptFile) }
                entries.append(header.entry)
            } catch {
                failed += 1
            }
        }
        catalog = entries.sorted(by: Self.newestFirst)
        unreadableCount = failed
    }

    private nonisolated static func newestFirst(_ first: LocalWorkEntry, _ second: LocalWorkEntry) -> Bool {
        (first.importedAt, first.id.uuidString) > (second.importedAt, second.id.uuidString)
    }

    func loadWork(_ id: UUID) throws -> SourceWork {
        let manifest = try read(id)
        let root = contentDirectory(for: id)
        return SourceWork(work: manifest.entry.presentation(in: root), tracks: resolve(manifest.tracks, in: root),
                          metadataWarning: manifest.entry.metadataWarning, onlineWorkID: manifest.entry.onlineWorkID)
    }

    nonisolated func contentDirectory(for id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString).appendingPathComponent("files", isDirectory: true)
    }

    func inspect(_ source: URL) throws -> LocalImportPlan {
        try coordinatedRead(source) { url in
            let manifest = try scan(url, id: UUID())
            return LocalImportPlan(source: source, title: manifest.entry.title, bytes: manifest.bytes)
        }
    }

    func importWork(_ plan: LocalImportPlan) async throws -> LocalWorkEntry {
        try prepareDirectory()
        let id = UUID()
        let staging = directory.appendingPathComponent(".import-\(id.uuidString)", isDirectory: true)
        let destination = staging.appendingPathComponent("files", isDirectory: true)
        defer { removeItemBestEffort(staging, context: "import-staging") }

        let copiedManifest = try coordinatedRead(plan.source) { source in
            let scan = try scan(source, id: id)
            do {
                let volume = try directory.resourceValues(forKeys: [.volumeAvailableCapacityKey])
                if let available = volume.volumeAvailableCapacity, Int64(available) < scan.bytes {
                    throw LocalLibraryError.insufficientSpace
                }
            } catch let error as LocalLibraryError {
                throw error
            } catch {
                Self.logger.warning("读取磁盘可用空间失败，跳过容量预检：\(error.localizedDescription, privacy: .public)")
            }
            try files.createDirectory(at: destination, withIntermediateDirectories: true)
            try copy(scan.tracks, from: source, to: destination)
            return LocalWorkManifest(entry: scan.entry, tracks: scan.tracks)
        }
        let enriched = await enrichMissingDurations(in: copiedManifest, root: destination)
        try Task.checkCancellation()
        try JSONEncoder().encode(enriched.manifest).write(to: staging.appendingPathComponent("index.json"), options: .atomic)
        try Task.checkCancellation()
        try files.moveItem(at: staging, to: workDirectory(id))
        catalog?.append(enriched.manifest.entry)
        catalog?.sort(by: Self.newestFirst)
        return enriched.manifest.entry
    }

    func remove(_ id: UUID) throws {
        try prepareDirectory()
        let workDir = workDirectory(id)
        if files.fileExists(atPath: workDir.path) {
            let staging = directory.appendingPathComponent(".remove-\(id.uuidString)", isDirectory: true)
            try files.moveItem(at: workDir, to: staging)
            removeItemBestEffort(staging, context: "remove-staging")
        }
        catalog?.removeAll { $0.id == id }
    }

    func refreshSubtitleAvailability(for id: UUID, storage: AISubtitleStorage = .shared) async {
        let manifest: LocalWorkManifest
        do {
            manifest = try read(id)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return
        } catch {
            Self.logger.error("刷新字幕可用状态时读取清单失败（\(id.uuidString, privacy: .public)）：\(error.localizedDescription, privacy: .public)")
            return
        }
        let root = contentDirectory(for: id)
        var updatedTracks = manifest.tracks
        var didSyncTracks = false
        if files.fileExists(atPath: root.path) {
            do {
                updatedTracks = try syncAISubtitleNodes(in: manifest.tracks, folder: root, prefix: "")
                didSyncTracks = true
            } catch {
                Self.logger.error("刷新字幕可用状态时同步目录失败（\(id.uuidString, privacy: .public)）：\(error.localizedDescription, privacy: .public)")
            }
        }
        let hasOriginal = Self.containsSubtitleFile(in: updatedTracks)
        let hasAI = await storage.hasAnySubtitle(for: id)
        let updatedHasSubtitle = hasOriginal || hasAI
        guard didSyncTracks || updatedHasSubtitle != manifest.entry.hasSubtitle else { return }
        let updatedEntry = manifest.entry.updating(
            metadata: manifest.entry.metadata,
            hasSubtitle: updatedHasSubtitle,
            needsDLsiteSync: manifest.entry.needsDLsiteSync,
            warning: manifest.entry.metadataWarning
        )
        do {
            let updatedManifest = LocalWorkManifest(entry: updatedEntry, tracks: updatedTracks)
            try persistUpdatedEntry(updatedEntry, manifest: updatedManifest)
        } catch {
            Self.logger.error("保存字幕可用状态失败（\(id.uuidString, privacy: .public)）：\(error.localizedDescription, privacy: .public)")
        }
    }

    private func syncAISubtitleNodes(in tracks: [TrackNode], folder: URL, prefix: String) throws -> [TrackNode] {
        guard files.fileExists(atPath: folder.path) else { return tracks }
        var result: [TrackNode] = []
        for track in tracks {
            if let children = track.children {
                let childFolder = folder.appendingPathComponent(track.title, isDirectory: true)
                let syncedChildren = try syncAISubtitleNodes(
                    in: children,
                    folder: childFolder,
                    prefix: prefix + track.title + "/"
                )
                result.append(TrackNode(
                    type: track.type,
                    title: track.title,
                    hash: track.hash,
                    duration: track.duration,
                    children: syncedChildren,
                    mediaStreamUrl: track.mediaStreamUrl,
                    mediaDownloadUrl: track.mediaDownloadUrl,
                    size: track.size
                ))
            } else if let parsed = SubtitleFileNaming.parse(fileName: track.title), parsed.origin == .ai {
                continue
            } else {
                result.append(track)
            }
        }

        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        let diskItems = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: .skipsHiddenFiles)
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        for url in diskItems {
            let values = try url.resourceValues(forKeys: Set(keys))
            guard values.isRegularFile == true, values.isSymbolicLink == false else { continue }
            let name = url.lastPathComponent
            guard let parsed = SubtitleFileNaming.parse(fileName: name), parsed.origin == .ai else { continue }
            if result.contains(where: { $0.title == name }) { continue }
            result.append(TrackNode(
                type: "text",
                title: name,
                hash: prefix + name,
                duration: nil,
                children: nil,
                mediaStreamUrl: nil,
                mediaDownloadUrl: nil,
                size: values.fileSize
            ))
        }
        return result
    }

    private nonisolated static func containsSubtitleFile(in tracks: [TrackNode]) -> Bool {
        tracks.contains { track in
            if track.isSubtitle { return true }
            return track.children.map(containsSubtitleFile(in:)) ?? false
        }
    }

    func syncPendingDLsiteMetadataIfNeeded() async -> Bool {
        if catalog == nil {
            do {
                try loadCatalog()
            } catch {
                Self.logger.error("同步 DLsite 元数据前加载目录失败：\(error.localizedDescription, privacy: .public)")
                return false
            }
        }
        var didUpdate = false
        var attemptedIDs: Set<UUID> = []
        while !Task.isCancelled {
            guard let entry = (catalog ?? []).first(where: { $0.needsDLsiteSync && !attemptedIDs.contains($0.id) }) else {
                break
            }
            attemptedIDs.insert(entry.id)
            if await performDLsiteSync(for: entry) {
                didUpdate = true
            }
        }
        return didUpdate
    }

    private func performDLsiteSync(for entry: LocalWorkEntry) async -> Bool {
        guard entry.onlineWorkID == nil, let rjCode = RJCodeExtractor.extract(from: entry.folderName) else {
            clearPendingDLsiteSync(for: entry, context: "missing-rj-code")
            return false
        }
        let root = contentDirectory(for: entry.id)
        let jsonURL = root.appendingPathComponent("wisimi.json")
        if files.fileExists(atPath: jsonURL.path) {
            clearPendingDLsiteSync(for: entry, context: "existing-wisimi-json")
            return false
        }

        do {
            let result = try await dlsiteClient.fetchMetadata(for: rjCode)
            try Task.checkCancellation()
            guard files.fileExists(atPath: workDirectory(entry.id).path) else { return false }

            var merged = result.metadata
            merged.duration = merged.duration ?? entry.metadata.duration
            merged.cover = entry.metadata.cover
            if merged.cover == nil, let coverURL = result.coverURL {
                do {
                    let coverData = try await dlsiteClient.downloadCover(from: coverURL)
                    try Task.checkCancellation()
                    guard files.fileExists(atPath: workDirectory(entry.id).path) else { return false }
                    let ext = coverURL.pathExtension.isEmpty ? "jpg" : coverURL.pathExtension.lowercased()
                    let coverName = "cover.\(ext)"
                    try coverData.write(to: root.appendingPathComponent(coverName), options: .atomic)
                    merged.cover = coverName
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    if let urlError = error as? URLError, urlError.code == .cancelled {
                        throw CancellationError()
                    }
                    Self.logger.warning("下载或写入 DLsite 封面失败（\(rjCode, privacy: .public)）：\(error.localizedDescription, privacy: .public)")
                }
                try Task.checkCancellation()
            }

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(merged).write(to: jsonURL, options: .atomic)
            try persistUpdatedEntry(entry.updating(metadata: merged, needsDLsiteSync: false, warning: nil))
            return true
        } catch DLsiteMetadataError.notFound {
            guard files.fileExists(atPath: workDirectory(entry.id).path) else { return false }
            clearPendingDLsiteSync(for: entry, context: "dlsite-not-found")
            return false
        } catch is CancellationError {
            return false
        } catch {
            Self.logger.warning("同步 DLsite 元数据失败（\(rjCode, privacy: .public)）：\(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func clearPendingDLsiteSync(for entry: LocalWorkEntry, context: String) {
        do {
            try persistUpdatedEntry(entry.updating(metadata: entry.metadata, needsDLsiteSync: false, warning: entry.metadataWarning))
        } catch {
            Self.logger.error("清除 DLsite 同步标记失败（\(context, privacy: .public)）：\(error.localizedDescription, privacy: .public)")
        }
    }

    private func persistUpdatedEntry(_ updated: LocalWorkEntry, manifest: LocalWorkManifest? = nil) throws {
        let currentManifest = try manifest ?? read(updated.id)
        let updatedManifest = LocalWorkManifest(entry: updated, tracks: currentManifest.tracks)
        let indexURL = workDirectory(updated.id).appendingPathComponent("index.json")
        try JSONEncoder().encode(updatedManifest).write(to: indexURL, options: .atomic)
        if let index = catalog?.firstIndex(where: { $0.id == updated.id }) {
            catalog?[index] = updated
        }
    }

    private func prepareDirectory() throws {
        guard !isPrepared else { return }
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        var root = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
        for url in try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        where url.lastPathComponent.hasPrefix(".import-") || url.lastPathComponent.hasPrefix(".remove-") {
            removeItemBestEffort(url, context: "stale-staging")
        }
        isPrepared = true
    }

    private func removeItemBestEffort(_ url: URL, context: String) {
        do {
            try files.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return
        } catch {
            Self.logger.warning("清理临时目录失败（\(context, privacy: .public)）：\(error.localizedDescription, privacy: .public)")
        }
    }

    private func workDirectory(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString, isDirectory: true) }

    private func read(_ id: UUID) throws -> LocalWorkManifest {
        let index = workDirectory(id).appendingPathComponent("index.json")
        let manifest = try JSONDecoder().decode(LocalWorkManifest.self, from: Data(contentsOf: index))
        guard manifest.entry.id == id else { throw CocoaError(.fileReadCorruptFile) }
        return manifest
    }

    private func coordinatedRead<T>(_ source: URL, _ operation: (URL) throws -> T) throws -> T {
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

    private func scan(_ root: URL, id: UUID) throws -> (entry: LocalWorkEntry, tracks: [TrackNode], bytes: Int64) {
        var scan = Scan()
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
        metadata.cover = metadata.cover ?? ["cover.jpg", "cover.png"].first(where: scan.images.contains)
        let folderName = root.lastPathComponent
        let needsSync = !hasLocalJSON && RJCodeExtractor.extract(from: folderName) != nil
        let entry = LocalWorkEntry(id: id, importedAt: Date(), folderName: folderName, metadata: metadata,
                                   hasSubtitle: scan.hasSubtitle, metadataWarning: warning, needsDLsiteSync: needsSync,
                                   onlineWorkID: nil, byteCount: scan.bytes)
        return (entry, tracks, scan.bytes)
    }

    private func scanDirectory(_ folder: URL, prefix: String, scan: inout Scan) throws -> [TrackNode] {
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

    private func copy(_ tracks: [TrackNode], from source: URL, to destination: URL) throws {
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

    private func resolve(_ tracks: [TrackNode], in root: URL) -> [TrackNode] {
        tracks.map { track in
            let url = root.appendingPathComponent(track.title)
            let exists = !track.isFolder && files.fileExists(atPath: url.path)
            return TrackNode(type: track.type, title: track.title, hash: track.hash, duration: track.duration,
                             children: track.children.map { resolve($0, in: url) },
                             mediaStreamUrl: exists ? url.absoluteString : nil,
                             mediaDownloadUrl: nil, size: track.size)
        }
    }

    private func enrichMissingDurations(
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
            logger.warning("读取音轨时长失败（\(url.lastPathComponent, privacy: .public)）：\(error.localizedDescription, privacy: .public)")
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
