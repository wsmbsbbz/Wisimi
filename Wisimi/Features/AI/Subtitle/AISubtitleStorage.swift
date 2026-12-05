import Foundation

actor AISubtitleStorage {
    static let shared = AISubtitleStorage()

    private let baseDirectory: URL
    private let files = FileManager.default

    init(directory: URL = URL.applicationSupportDirectory.appendingPathComponent("LocalWorks", isDirectory: true)) {
        self.baseDirectory = directory
    }

    nonisolated func subtitleDirectory(for localWorkID: UUID) -> URL {
        baseDirectory
            .appendingPathComponent(localWorkID.uuidString, isDirectory: true)
            .appendingPathComponent("ai-subtitles", isDirectory: true)
    }

    nonisolated func subtitleFileURL(for localWorkID: UUID, trackKey: String) -> URL {
        subtitleDirectory(for: localWorkID).appendingPathComponent("\(trackKey).vtt")
    }

    nonisolated func intermediateFileURL(for localWorkID: UUID, trackKey: String) -> URL {
        subtitleDirectory(for: localWorkID).appendingPathComponent("\(trackKey).intermediate.json")
    }

    nonisolated func chunkCheckpointFileURL(for localWorkID: UUID, trackKey: String) -> URL {
        subtitleDirectory(for: localWorkID).appendingPathComponent("\(trackKey).chunks.json")
    }

    private func manifestURL(for localWorkID: UUID) -> URL {
        subtitleDirectory(for: localWorkID).appendingPathComponent("manifest.json")
    }

    func allRecords(for localWorkID: UUID) -> [String: AISubtitleTrackRecord] {
        readManifest(for: localWorkID).records
    }

    func record(for localWorkID: UUID, trackKey: String) -> AISubtitleTrackRecord? {
        readManifest(for: localWorkID).records[trackKey]
    }

    func hasAnySubtitle(for localWorkID: UUID) -> Bool {
        let records = readManifest(for: localWorkID).records
        guard !records.isEmpty else { return false }
        let dir = subtitleDirectory(for: localWorkID)
        return records.values.contains { files.fileExists(atPath: dir.appendingPathComponent($0.fileName).path) }
    }

    nonisolated static func hasStoredSubtitles(in workDirectory: URL) -> Bool {
        let dir = workDirectory.appendingPathComponent("ai-subtitles", isDirectory: true)
        let manifestURL = dir.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(AISubtitleWorkManifest.self, from: data) else {
            return false
        }
        return manifest.records.values.contains {
            FileManager.default.fileExists(atPath: dir.appendingPathComponent($0.fileName).path)
        }
    }

    func save(
        lines: [SubtitleLine],
        header: AISubtitleVTTHeader,
        record: AISubtitleTrackRecord,
        localWorkID: UUID
    ) throws {
        let dir = subtitleDirectory(for: localWorkID)
        try files.createDirectory(at: dir, withIntermediateDirectories: true)
        let vttContent = VTTWriter.render(lines, header: header)
        let vttURL = dir.appendingPathComponent(record.fileName)
        try Data(vttContent.utf8).write(to: vttURL, options: .atomic)

        var manifest = readManifest(for: localWorkID)
        manifest.records[record.trackKey] = record
        try writeManifest(manifest, for: localWorkID)
    }

    func loadSubtitles(for localWorkID: UUID, trackKey: String) throws -> [SubtitleLine]? {
        guard let record = record(for: localWorkID, trackKey: trackKey) else { return nil }
        let url = subtitleDirectory(for: localWorkID).appendingPathComponent(record.fileName)
        guard files.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        guard data.count <= 10_000_000 else {
            throw AISubtitleError.existingSubtitleUnreadable
        }
        let text = String(decoding: data, as: UTF8.self)
        return SubtitleParser.parse(text)
    }

    func saveIntermediate(lines: [SubtitleLine], for localWorkID: UUID, trackKey: String) throws {
        let dir = subtitleDirectory(for: localWorkID)
        try files.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(lines)
        try data.write(to: intermediateFileURL(for: localWorkID, trackKey: trackKey), options: .atomic)
    }

    func loadIntermediate(for localWorkID: UUID, trackKey: String) -> [SubtitleLine]? {
        let url = intermediateFileURL(for: localWorkID, trackKey: trackKey)
        guard files.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode([SubtitleLine].self, from: data)
    }

    func clearIntermediate(for localWorkID: UUID, trackKey: String) {
        let url = intermediateFileURL(for: localWorkID, trackKey: trackKey)
        try? files.removeItem(at: url)
        clearChunkCheckpoint(for: localWorkID, trackKey: trackKey)
    }

    func saveChunkCheckpoint(_ checkpoint: AISubtitleChunkCheckpoint, for localWorkID: UUID, trackKey: String) throws {
        let dir = subtitleDirectory(for: localWorkID)
        try files.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(checkpoint)
        try data.write(to: chunkCheckpointFileURL(for: localWorkID, trackKey: trackKey), options: .atomic)
    }

    func loadChunkCheckpoint(for localWorkID: UUID, trackKey: String) -> AISubtitleChunkCheckpoint? {
        let url = chunkCheckpointFileURL(for: localWorkID, trackKey: trackKey)
        guard files.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(AISubtitleChunkCheckpoint.self, from: data)
    }

    func clearChunkCheckpoint(for localWorkID: UUID, trackKey: String) {
        let url = chunkCheckpointFileURL(for: localWorkID, trackKey: trackKey)
        try? files.removeItem(at: url)
    }

    func remove(localWorkID: UUID, trackKey: String) throws {
        var manifest = readManifest(for: localWorkID)
        if let record = manifest.records.removeValue(forKey: trackKey) {
            let fileURL = subtitleDirectory(for: localWorkID).appendingPathComponent(record.fileName)
            try? files.removeItem(at: fileURL)
        }
        clearIntermediate(for: localWorkID, trackKey: trackKey)
        if manifest.records.isEmpty {
            let dir = subtitleDirectory(for: localWorkID)
            let remaining = (try? files.contentsOfDirectory(atPath: dir.path)) ?? []
            if remaining.isEmpty || remaining == ["manifest.json"] {
                try? files.removeItem(at: dir)
                return
            }
        }
        try writeManifest(manifest, for: localWorkID)
    }

    func removeAll(for localWorkID: UUID) throws {
        let dir = subtitleDirectory(for: localWorkID)
        if files.fileExists(atPath: dir.path) {
            try files.removeItem(at: dir)
        }
    }

    private func readManifest(for localWorkID: UUID) -> AISubtitleWorkManifest {
        let url = manifestURL(for: localWorkID)
        guard files.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let manifest = try? JSONDecoder().decode(AISubtitleWorkManifest.self, from: data) else {
            return AISubtitleWorkManifest()
        }
        return manifest
    }

    private func writeManifest(_ manifest: AISubtitleWorkManifest, for localWorkID: UUID) throws {
        let dir = subtitleDirectory(for: localWorkID)
        try files.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: manifestURL(for: localWorkID), options: .atomic)
    }
}
