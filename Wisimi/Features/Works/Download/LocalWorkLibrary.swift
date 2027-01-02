import Foundation
import os
import OSLog
import WisimiCore

actor LocalWorkLibrary {
    static let shared = LocalWorkLibrary()
    nonisolated static let logger = Logger(subsystem: "com.wsmbsbbz.wisimi", category: "LocalWorkLibrary")
    nonisolated static let manifestLock = OSAllocatedUnfairLock()

    struct ManifestHeader: Decodable {
        let entry: LocalWorkEntry
    }

    nonisolated let directory: URL
    let requiresSecurityScope: Bool
    let dlsiteClient: any DLsiteMetadataFetching
    let files = FileManager.default
    private var isPrepared = false
    private nonisolated let diskRevision = OSAllocatedUnfairLock(initialState: 0)
    private var loadedRevision = 0
    var catalog: [LocalWorkEntry]?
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
        try loadCatalogIfNeeded(refresh: refresh)
        let entries = catalog ?? []
        let pageCount = entries.isEmpty ? 1 : (entries.count - 1) / pageSize + 1
        let currentPage = min(max(number, 1), pageCount)
        let start = (currentPage - 1) * pageSize
        let works = entries.dropFirst(start).prefix(pageSize).map { entry in
            entry.presentation(in: contentDirectory(for: entry.id))
        }
        let totalBytes = entries.reduce(Int64(0)) { $0 + max($1.byteCount, 0) }
        return WorkCatalogPage(works: works,
                               pagination: WorksPagination(currentPage: currentPage, pageSize: pageSize, totalCount: entries.count),
                               unreadableCount: unreadableCount,
                               totalBytes: totalBytes)
    }

    func workTitles(for ids: Set<UUID>) throws -> [UUID: String] {
        try loadCatalogIfNeeded()
        var titles: [UUID: String] = [:]
        for entry in catalog ?? [] where ids.contains(entry.id) {
            titles[entry.id] = entry.title
        }
        return titles
    }

    nonisolated func invalidateCatalog() {
        diskRevision.withLock { $0 &+= 1 }
    }

    func loadCatalogIfNeeded(refresh: Bool = false) throws {
        let revision = diskRevision.withLock { $0 }
        guard refresh || catalog == nil || revision != loadedRevision else { return }
        try prepareDirectory()
        let folders = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        var entries: [LocalWorkEntry] = []
        var failed = 0
        for folder in folders {
            try Task.checkCancellation()
            guard let id = UUID(uuidString: folder.lastPathComponent) else { continue }
            do {
                entries.append(try decodeCatalogEntry(in: folder, id: id))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failed += 1
            }
        }
        catalog = entries.sorted(by: Self.newestFirst)
        unreadableCount = failed
        loadedRevision = revision
    }

    private nonisolated static func newestFirst(_ first: LocalWorkEntry, _ second: LocalWorkEntry) -> Bool {
        (first.importedAt, first.id.uuidString) > (second.importedAt, second.id.uuidString)
    }

    func loadWork(_ id: UUID) throws -> SourceWork {
        let manifest = try Self.readManifest(id, in: directory)
        let root = contentDirectory(for: id)
        var entry = manifest.entry
        entry.byteCount = try Self.workDiskUsageBytes(for: id, in: directory, fileManager: files)
        return SourceWork(work: entry.presentation(in: root), tracks: resolve(manifest.tracks, in: root),
                          metadataWarning: entry.metadataWarning, onlineWorkID: entry.onlineWorkID)
    }

    func subtitleWorkContext(for id: UUID, workTitle: String, trackTitle: String) -> AISubtitleWorkContext {
        let manifest: LocalWorkManifest
        do {
            manifest = try Self.readManifest(id, in: directory)
        } catch {
            Self.logWarning("读取 AI 字幕上下文清单失败（\(id.uuidString)）：\(error.localizedDescription)")
            return AISubtitleWorkContext(workTitle: workTitle, trackTitle: trackTitle)
        }
        let metadata = manifest.entry.metadata
        let excerpt = readLightweightReferenceExcerpt(in: contentDirectory(for: id))
        return AISubtitleWorkContext(
            workTitle: workTitle,
            trackTitle: trackTitle,
            circle: metadata.circle,
            voiceActors: metadata.voiceActors ?? [],
            tags: metadata.tags ?? [],
            referenceExcerpt: excerpt
        )
    }

    private static let referencePriorityKeywords = ["readme", "read me", "script", "台本", "台詞", "脚本", "说明", "説明", "notes"]
    private static let maxReferenceScanDepth = 3
    private static let maxReferenceScanEntries = 200
    private static let maxReferenceReadBytes = 16_384

    private func readLightweightReferenceExcerpt(in root: URL) -> String? {
        guard files.fileExists(atPath: root.path) else { return nil }
        var candidates: [URL] = []
        var visited = 0
        collectReferenceTextFiles(in: root, depth: 0, visited: &visited, results: &candidates)
        let ranked = candidates.sorted { lhs, rhs in
            let lName = lhs.lastPathComponent
            let rName = rhs.lastPathComponent
            let lPriority = Self.referenceFilePriority(lName)
            let rPriority = Self.referenceFilePriority(rName)
            if lPriority != rPriority { return lPriority < rPriority }
            if lName.count != rName.count { return lName.count < rName.count }
            return lName.localizedStandardCompare(rName) == .orderedAscending
        }
        for url in ranked.prefix(2) {
            if let text = readBoundedUTF8Text(from: url, maxBytes: Self.maxReferenceReadBytes),
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return text
            }
        }
        return nil
    }

    private func collectReferenceTextFiles(in folder: URL, depth: Int, visited: inout Int, results: inout [URL]) {
        guard depth <= Self.maxReferenceScanDepth, visited < Self.maxReferenceScanEntries else { return }
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        let items: [URL]
        do {
            items = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: .skipsHiddenFiles)
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        } catch {
            Self.logWarning("扫描 AI 字幕参考文本目录失败（\(folder.lastPathComponent)）：\(error.localizedDescription)")
            return
        }
        for url in items {
            guard visited < Self.maxReferenceScanEntries else { return }
            visited += 1
            let values: URLResourceValues
            do { values = try url.resourceValues(forKeys: Set(keys)) } catch {
                Self.logWarning("读取参考文件属性失败（\(url.lastPathComponent)）：\(error.localizedDescription)")
                continue
            }
            guard values.isSymbolicLink == false else { continue }
            if values.isDirectory == true, depth < Self.maxReferenceScanDepth {
                collectReferenceTextFiles(in: url, depth: depth + 1, visited: &visited, results: &results)
            } else if values.isRegularFile == true, url.pathExtension.lowercased() == "txt" {
                results.append(url)
            }
        }
    }

    private nonisolated static func referenceFilePriority(_ fileName: String) -> Int {
        let lowercased = fileName.lowercased()
        return referencePriorityKeywords.contains { lowercased.contains($0) } ? 0 : 1
    }

    private func readBoundedUTF8Text(from url: URL, maxBytes: Int) -> String? {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) } catch {
            Self.logWarning("打开参考文本失败（\(url.lastPathComponent)）：\(error.localizedDescription)")
            return nil
        }
        defer {
            do { try handle.close() } catch {
                Self.logWarning("关闭参考文本句柄失败（\(url.lastPathComponent)）：\(error.localizedDescription)")
            }
        }
        do {
            guard var data = try handle.read(upToCount: maxBytes), !data.isEmpty else { return nil }
            for _ in 0..<4 {
                if let text = String(bytes: data, encoding: .utf8) { return text }
                guard !data.isEmpty else { break }
                data.removeLast()
            }
            return nil
        } catch {
            Self.logWarning("读取参考文本失败（\(url.lastPathComponent)）：\(error.localizedDescription)")
            return nil
        }
    }

    private nonisolated static func logWarning(_ message: String) {
        logger.warning("\(message, privacy: .public)")
        DiagnosticLogService.shared.record(level: .warning, category: "LocalWorkLibrary", message: message)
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
            if let available = Self.availableCapacity(at: directory), available < scan.bytes {
                throw LocalLibraryError.insufficientSpace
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
        let hasAI = await storage.hasAnySubtitle(for: id)
        let manifest: LocalWorkManifest
        do {
            let rootDir = directory
            manifest = try Self.manifestLock.withLock { try Self.readManifest(id, in: rootDir) }
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return
        } catch {
            let msg = "刷新字幕可用状态时读取清单失败（\(id.uuidString)）：\(error.localizedDescription)"
            Self.logger.error("\(msg, privacy: .public)")
            DiagnosticLogService.shared.record(level: .error, category: "LocalWorkLibrary", message: msg)
            return
        }
        let root = contentDirectory(for: id)
        var scannedAI: [String: [TrackNode]] = [:]
        var didSyncTracks = false
        if files.fileExists(atPath: root.path) {
            do {
                try scanAISubtitleNodes(in: manifest.tracks, folder: root, prefix: "", into: &scannedAI)
                didSyncTracks = true
            } catch {
                let msg = "刷新字幕可用状态时同步目录失败（\(id.uuidString)）：\(error.localizedDescription)"
                Self.logger.error("\(msg, privacy: .public)")
                DiagnosticLogService.shared.record(level: .error, category: "LocalWorkLibrary", message: msg)
            }
        }
        do {
            let rootDir = directory
            let updatedEntry = try Self.manifestLock.withLock { () -> LocalWorkEntry? in
                let fresh = try Self.readManifest(id, in: rootDir)
                var tracksChanged = false
                let mergedTracks = didSyncTracks
                    ? Self.mergeScannedAINodes(scannedAI, into: fresh.tracks, prefix: "", changed: &tracksChanged)
                    : fresh.tracks
                let updatedHasSubtitle = mergedTracks.containsSubtitle || hasAI
                guard tracksChanged || updatedHasSubtitle != fresh.entry.hasSubtitle else { return nil }
                let entry = fresh.entry.updating(
                    metadata: fresh.entry.metadata,
                    hasSubtitle: updatedHasSubtitle,
                    needsDLsiteSync: fresh.entry.needsDLsiteSync,
                    warning: fresh.entry.metadataWarning
                )
                let updatedManifest = LocalWorkManifest(
                    entry: entry,
                    tracks: mergedTracks,
                    downloadRecord: fresh.downloadRecord
                )
                try Self.writeManifest(updatedManifest, in: rootDir)
                return entry
            }
            if let updatedEntry, let index = catalog?.firstIndex(where: { $0.id == updatedEntry.id }) {
                catalog?[index] = updatedEntry
            }
            try refreshCachedByteCount(for: id)
        } catch is CancellationError {
            return
        } catch {
            let msg = "保存字幕可用状态失败（\(id.uuidString)）：\(error.localizedDescription)"
            Self.logger.error("\(msg, privacy: .public)")
            DiagnosticLogService.shared.record(level: .error, category: "LocalWorkLibrary", message: msg)
        }
    }

    private func scanAISubtitleNodes(
        in tracks: [TrackNode],
        folder: URL,
        prefix: String,
        into map: inout [String: [TrackNode]]
    ) throws {
        guard files.fileExists(atPath: folder.path) else { return }
        for track in tracks where track.children != nil {
            let childFolder = folder.appendingPathComponent(track.title, isDirectory: true)
            try scanAISubtitleNodes(
                in: track.children ?? [],
                folder: childFolder,
                prefix: prefix + track.title + "/",
                into: &map
            )
        }

        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        let diskItems = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: .skipsHiddenFiles)
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        var aiNodes: [TrackNode] = []
        for url in diskItems {
            let values = try url.resourceValues(forKeys: Set(keys))
            guard values.isRegularFile == true, values.isSymbolicLink == false else { continue }
            let name = url.lastPathComponent
            guard let parsed = SubtitleFileNaming.parse(fileName: name), parsed.origin == .ai else { continue }
            if aiNodes.contains(where: { $0.title == name }) { continue }
            aiNodes.append(TrackNode(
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
        map[prefix] = aiNodes
    }

    nonisolated static func mergeScannedAINodes(
        _ scanned: [String: [TrackNode]],
        into tracks: [TrackNode],
        prefix: String,
        changed: inout Bool
    ) -> [TrackNode] {
        let diskAINodes = scanned[prefix]
        var result: [TrackNode] = []
        var existingAITitles: [String] = []
        for track in tracks {
            if let children = track.children {
                let mergedChildren = mergeScannedAINodes(
                    scanned,
                    into: children,
                    prefix: prefix + track.title + "/",
                    changed: &changed
                )
                result.append(TrackNode(
                    type: track.type,
                    title: track.title,
                    hash: track.hash,
                    duration: track.duration,
                    children: mergedChildren,
                    mediaStreamUrl: track.mediaStreamUrl,
                    mediaDownloadUrl: track.mediaDownloadUrl,
                    size: track.size
                ))
            } else if diskAINodes != nil,
                      let parsed = SubtitleFileNaming.parse(fileName: track.title),
                      parsed.origin == .ai {
                existingAITitles.append(track.title)
            } else {
                result.append(track)
            }
        }
        if let diskAINodes {
            let newAITitles = diskAINodes.map(\.title)
            if existingAITitles != newAITitles {
                changed = true
            }
            for node in diskAINodes where !result.contains(where: { $0.title == node.title }) {
                result.append(node)
            }
        }
        return result
    }

    func mutateEntry(id: UUID, _ transform: (LocalWorkEntry) -> LocalWorkEntry) throws {
        let rootDir = directory
        let updated = try Self.manifestLock.withLock {
            let currentManifest = try Self.readManifest(id, in: rootDir)
            let nextEntry = transform(currentManifest.entry)
            let updatedManifest = LocalWorkManifest(
                entry: nextEntry,
                tracks: currentManifest.tracks,
                downloadRecord: currentManifest.downloadRecord
            )
            try Self.writeManifest(updatedManifest, in: rootDir)
            return nextEntry
        }
        if let index = catalog?.firstIndex(where: { $0.id == updated.id }) {
            catalog?[index] = updated
        }
    }

    nonisolated static func readManifest(_ id: UUID, in directory: URL) throws -> LocalWorkManifest {
        let index = directory.appendingPathComponent(id.uuidString, isDirectory: true).appendingPathComponent("index.json")
        let manifest = try JSONDecoder().decode(LocalWorkManifest.self, from: Data(contentsOf: index))
        guard manifest.entry.id == id else { throw CocoaError(.fileReadCorruptFile) }
        return manifest
    }

    nonisolated static func writeManifest(_ manifest: LocalWorkManifest, in directory: URL) throws {
        let indexURL = directory.appendingPathComponent(manifest.entry.id.uuidString, isDirectory: true)
            .appendingPathComponent("index.json")
        try JSONEncoder().encode(manifest).write(to: indexURL, options: .atomic)
    }

    nonisolated static func prepareExcludedDirectory(at directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var root = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
    }

    nonisolated static func availableCapacity(at directory: URL) -> Int64? {
        do {
            let values = try directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
            return values.volumeAvailableCapacityForImportantUsage ?? values.volumeAvailableCapacity.map(Int64.init)
        } catch {
            let msg = "读取磁盘可用空间失败，跳过容量预检：\(error.localizedDescription)"
            logger.warning("\(msg, privacy: .public)")
            DiagnosticLogService.shared.record(level: .warning, category: "LocalWorkLibrary", message: msg)
            return nil
        }
    }

    private func prepareDirectory() throws {
        guard !isPrepared else { return }
        try Self.prepareExcludedDirectory(at: directory)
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
            let msg = "清理临时目录失败（\(context)）：\(error.localizedDescription)"
            Self.logger.warning("\(msg, privacy: .public)")
            DiagnosticLogService.shared.record(level: .warning, category: "LocalWorkLibrary", message: msg)
        }
    }

    func workDirectory(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString, isDirectory: true) }
}
