import Foundation
import WisimiCore

@MainActor
final class SubtitleTrackController {
    private static let displayModeStorageKey = "Wisimi.subtitleDisplayMode"

    private let source: WorkSource
    private let storage: AISubtitleStorage
    private let defaults: UserDefaults

    private(set) var originalLines: [SubtitleLine] = []
    private(set) var aiLines: [SubtitleLine] = []
    private(set) var availableSources: [SubtitleSourceKind] = []
    private(set) var activeSource: SubtitleSourceKind = .original
    private(set) var displayMode: SubtitleDisplayMode

    var activeLines: [SubtitleLine] {
        switch activeSource {
        case .original: originalLines
        case .aiGenerated: aiLines
        }
    }

    var hasBilingualSubtitles: Bool {
        activeLines.contains(where: \.isBilingual)
    }

    init(
        source: WorkSource,
        storage: AISubtitleStorage = .shared,
        defaults: UserDefaults = .standard
    ) {
        self.source = source
        self.storage = storage
        self.defaults = defaults
        if let raw = defaults.string(forKey: Self.displayModeStorageKey),
           let saved = SubtitleDisplayMode(rawValue: raw) {
            self.displayMode = saved
        } else {
            self.displayMode = .bilingual
        }
    }

    func setDisplayMode(_ mode: SubtitleDisplayMode) {
        displayMode = mode
        defaults.set(mode.rawValue, forKey: Self.displayModeStorageKey)
    }

    func selectSource(_ kind: SubtitleSourceKind) -> [SubtitleLine] {
        guard availableSources.contains(kind) else { return activeLines }
        activeSource = kind
        return activeLines
    }

    func reset() {
        originalLines = []
        aiLines = []
        availableSources = []
        activeSource = .original
    }

    func load(
        track: TrackNode,
        siblings: [TrackNode],
        localWorkID: UUID?
    ) async -> [SubtitleLine] {
        let matched = siblings.matchingSubtitles(for: track)

        async let originalTask: [SubtitleLine] = {
            guard let subtitle = matched.bundled,
                  let url = subtitle.downloadSourceURL,
                  let content = try? await source.subtitleText(at: url) else {
                return []
            }
            return SubtitleParser.parse(content)
        }()

        async let aiTask: [SubtitleLine] = {
            if let aiNode = matched.preferredAI,
               let url = aiNode.downloadSourceURL,
               let loaded = try? await storage.loadSubtitles(at: url) {
                return loaded
            }
            if let audioURL = track.playbackURL,
               audioURL.isFileURL,
               let diskURL = Self.findSiblingAISubtitleURL(forAudioFileURL: audioURL),
               let loaded = try? await storage.loadSubtitles(at: diskURL) {
                return loaded
            }
            guard let localWorkID else { return [] }
            let key = AISubtitleKey.trackKey(for: track)
            return (try? await storage.loadSubtitles(for: localWorkID, trackKey: key)) ?? []
        }()

        let loadedOriginal = await originalTask
        let loadedAI = await aiTask
        guard !Task.isCancelled else { return [] }

        originalLines = loadedOriginal
        aiLines = loadedAI

        var sources: [SubtitleSourceKind] = []
        if !loadedOriginal.isEmpty { sources.append(.original) }
        if !loadedAI.isEmpty { sources.append(.aiGenerated) }
        availableSources = sources

        if !loadedAI.isEmpty {
            activeSource = .aiGenerated
        } else {
            activeSource = .original
        }
        return activeLines
    }

    func configureDebugSubtitles(
        original: [SubtitleLine],
        ai: [SubtitleLine],
        preferredSource: SubtitleSourceKind
    ) -> [SubtitleLine] {
        originalLines = original
        aiLines = ai
        var sources: [SubtitleSourceKind] = []
        if !original.isEmpty { sources.append(.original) }
        if !ai.isEmpty { sources.append(.aiGenerated) }
        availableSources = sources
        activeSource = sources.contains(preferredSource) ? preferredSource : (sources.first ?? .original)
        return activeLines
    }

    private nonisolated static func findSiblingAISubtitleURL(forAudioFileURL audioURL: URL) -> URL? {
        let dir = audioURL.deletingLastPathComponent()
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: .skipsHiddenFiles
        ) else {
            return nil
        }
        let audioName = audioURL.lastPathComponent
        var fallbackOriginal: URL?
        for url in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let parsed = SubtitleFileNaming.parse(fileName: url.lastPathComponent),
                  parsed.origin == .ai,
                  SubtitleFileNaming.matches(subtitleFileName: url.lastPathComponent, audioFileName: audioName) else {
                continue
            }
            if parsed.isChinese {
                return url
            }
            fallbackOriginal = fallbackOriginal ?? url
        }
        return fallbackOriginal
    }
}
