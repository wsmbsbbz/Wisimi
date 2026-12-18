import Foundation
import OSLog
import WisimiCore

actor AISubtitleStorage {
    static let shared = AISubtitleStorage()

    private let baseDirectory: URL
    private let intermediateLock = NSLock()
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

    nonisolated func translationCheckpointFileURL(for localWorkID: UUID, trackKey: String) -> URL {
        subtitleDirectory(for: localWorkID).appendingPathComponent("\(trackKey).translation.json")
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
        to fileURL: URL
    ) throws {
        let dir = fileURL.deletingLastPathComponent()
        try files.createDirectory(at: dir, withIntermediateDirectories: true)
        let vttContent = VTTWriter.render(lines, header: header)
        try Data(vttContent.utf8).write(to: fileURL, options: .atomic)
    }

    func save(
        lines: [SubtitleLine],
        header: AISubtitleVTTHeader,
        record: AISubtitleTrackRecord,
        localWorkID: UUID
    ) throws {
        let dir = subtitleDirectory(for: localWorkID)
        let vttURL = dir.appendingPathComponent(record.fileName)
        try save(lines: lines, header: header, to: vttURL)

        var manifest = readManifest(for: localWorkID)
        manifest.records[record.trackKey] = record
        try writeManifest(manifest, for: localWorkID)
    }

    func loadSubtitles(at fileURL: URL) throws -> [SubtitleLine]? {
        guard files.fileExists(atPath: fileURL.path) else { return nil }
        let data = try Data(contentsOf: fileURL)
        guard data.count <= 10_000_000 else {
            throw AISubtitleError.existingSubtitleUnreadable
        }
        guard let text = String(bytes: data, encoding: .utf8) else {
            throw AISubtitleError.existingSubtitleUnreadable
        }
        return SubtitleParser.parse(text)
    }

    func loadSubtitles(for localWorkID: UUID, trackKey: String) throws -> [SubtitleLine]? {
        guard let record = record(for: localWorkID, trackKey: trackKey) else { return nil }
        let url = subtitleDirectory(for: localWorkID).appendingPathComponent(record.fileName)
        return try loadSubtitles(at: url)
    }

    func removeSubtitleFile(at fileURL: URL) throws {
        guard files.fileExists(atPath: fileURL.path) else { return }
        try files.removeItem(at: fileURL)
    }

    func removeAISubtitles(forAudioFileURL audioURL: URL) throws {
        let dir = audioURL.deletingLastPathComponent()
        guard files.fileExists(atPath: dir.path) else { return }
        let audioName = audioURL.lastPathComponent
        let siblings = try files.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        for url in siblings {
            guard let parsed = SubtitleFileNaming.parse(fileName: url.lastPathComponent),
                  parsed.origin == .ai,
                  SubtitleFileNaming.matches(subtitleFileName: url.lastPathComponent, audioFileName: audioName) else {
                continue
            }
            try files.removeItem(at: url)
        }
    }

    func saveIntermediate(lines: [SubtitleLine], for localWorkID: UUID, trackKey: String) throws {
        try saveJSON(lines, to: intermediateFileURL(for: localWorkID, trackKey: trackKey), localWorkID: localWorkID)
    }

    func loadIntermediate(for localWorkID: UUID, trackKey: String) -> [SubtitleLine]? {
        loadJSON([SubtitleLine].self, from: intermediateFileURL(for: localWorkID, trackKey: trackKey))
    }

    func clearIntermediate(for localWorkID: UUID, trackKey: String) {
        do {
            try clearIntermediateSynchronously(for: localWorkID, trackKey: trackKey)
        } catch {
            AISubtitleStore.logger.error("字幕断点清理失败：\(error.localizedDescription)")
        }
    }

    nonisolated func clearIntermediateSynchronously(for localWorkID: UUID, trackKey: String) throws {
        try intermediateLock.withLock {
            for url in [
                intermediateFileURL(for: localWorkID, trackKey: trackKey),
                chunkCheckpointFileURL(for: localWorkID, trackKey: trackKey),
                translationCheckpointFileURL(for: localWorkID, trackKey: trackKey)
            ] where FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
    }

    func saveChunkCheckpoint(_ checkpoint: AISubtitleChunkCheckpoint, for localWorkID: UUID, trackKey: String) throws {
        try saveJSON(checkpoint, to: chunkCheckpointFileURL(for: localWorkID, trackKey: trackKey), localWorkID: localWorkID)
    }

    func loadChunkCheckpoint(for localWorkID: UUID, trackKey: String) -> AISubtitleChunkCheckpoint? {
        loadJSON(AISubtitleChunkCheckpoint.self, from: chunkCheckpointFileURL(for: localWorkID, trackKey: trackKey))
    }

    func clearChunkCheckpoint(for localWorkID: UUID, trackKey: String) {
        try? files.removeItem(at: chunkCheckpointFileURL(for: localWorkID, trackKey: trackKey))
    }

    func saveTranslationCheckpoint(_ checkpoint: AITranslationCheckpoint, for localWorkID: UUID, trackKey: String) throws {
        try saveJSON(checkpoint, to: translationCheckpointFileURL(for: localWorkID, trackKey: trackKey), localWorkID: localWorkID)
    }

    func loadTranslationCheckpoint(for localWorkID: UUID, trackKey: String) -> AITranslationCheckpoint? {
        loadJSON(AITranslationCheckpoint.self, from: translationCheckpointFileURL(for: localWorkID, trackKey: trackKey))
    }

    func clearTranslationCheckpoint(for localWorkID: UUID, trackKey: String) {
        try? files.removeItem(at: translationCheckpointFileURL(for: localWorkID, trackKey: trackKey))
    }

    private func saveJSON<T: Encodable>(_ value: T, to url: URL, localWorkID: UUID) throws {
        let dir = subtitleDirectory(for: localWorkID)
        try files.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(value)
        try intermediateLock.withLock {
            try Task.checkCancellation()
            try data.write(to: url, options: .atomic)
        }
    }

    private func loadJSON<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard files.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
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
