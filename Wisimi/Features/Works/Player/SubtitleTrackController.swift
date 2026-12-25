import Foundation
import WisimiCore

@MainActor
final class SubtitleTrackController {
    typealias PreviewLoader = @MainActor (UUID, TrackNode) async -> AISubtitlePreviewSnapshot?

    private static let displayModeStorageKey = "Wisimi.subtitleDisplayMode"

    private let source: WorkSource
    private let storage: AISubtitleStorage
    private let defaults: UserDefaults
    private let previewLoader: PreviewLoader?

    private(set) var originalLines: [SubtitleLine] = []
    private(set) var originalHeader: AISubtitleVTTHeader?
    private(set) var completedAILines: [SubtitleLine] = []
    private(set) var completedAIHeader: AISubtitleVTTHeader?
    private(set) var previewSnapshot: AISubtitlePreviewSnapshot?
    private(set) var availableSources: [SubtitleSourceKind] = []
    private(set) var activeSource: SubtitleSourceKind = .original
    private(set) var userSelectedSource: SubtitleSourceKind?
    private(set) var displayMode: SubtitleDisplayMode

    var activeHeader: AISubtitleVTTHeader? {
        switch activeSource {
        case .original: originalHeader
        case .aiGenerated:
            previewSnapshot.map { !$0.lines.isEmpty } == true ? nil : completedAIHeader
        }
    }

    var aiLines: [SubtitleLine] {
        if let previewSnapshot, !previewSnapshot.lines.isEmpty {
            return previewSnapshot.lines
        }
        return completedAILines
    }

    var activeLines: [SubtitleLine] {
        switch activeSource {
        case .original: originalLines
        case .aiGenerated: aiLines
        }
    }

    init(
        source: WorkSource,
        storage: AISubtitleStorage = .shared,
        defaults: UserDefaults = .standard,
        previewLoader: PreviewLoader? = nil
    ) {
        self.source = source
        self.storage = storage
        self.defaults = defaults
        self.previewLoader = previewLoader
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
        userSelectedSource = kind
        activeSource = kind
        return activeLines
    }

    func reset() {
        originalLines = []
        originalHeader = nil
        completedAILines = []
        completedAIHeader = nil
        previewSnapshot = nil
        availableSources = []
        activeSource = .original
        userSelectedSource = nil
    }

    func load(
        track: TrackNode,
        siblings: [TrackNode],
        localWorkID: UUID?
    ) async -> [SubtitleLine] {
        let (loadedOriginal, loadedAI) = await fetchDiskSubtitles(
            track: track,
            siblings: siblings,
            localWorkID: localWorkID
        )
        let hydratedPreview: AISubtitlePreviewSnapshot?
        if let localWorkID, let previewLoader {
            hydratedPreview = await previewLoader(localWorkID, track)
        } else {
            hydratedPreview = nil
        }
        guard !Task.isCancelled else { return [] }

        originalLines = loadedOriginal.lines
        originalHeader = loadedOriginal.header
        completedAILines = loadedAI.lines
        completedAIHeader = loadedAI.header
        if let hydratedPreview {
            if let currentPreview = previewSnapshot, currentPreview.sequence > hydratedPreview.sequence {
                // Keep newer live preview received while disk load was in flight.
            } else {
                previewSnapshot = hydratedPreview
            }
        }
        recomputeSources(preferAIOnFreshLoad: true)
        return activeLines
    }

    func applyIncrementalPreview(
        _ snapshot: AISubtitlePreviewSnapshot
    ) -> (lines: [SubtitleLine], sourceChanged: Bool, applied: Bool) {
        if let current = previewSnapshot, current.jobID == snapshot.jobID, current.sequence > snapshot.sequence {
            return (activeLines, false, false)
        }
        let previousSource = activeSource
        let previousAI = aiLines
        let reconciledSnapshot: AISubtitlePreviewSnapshot
        if !previousAI.isEmpty, !snapshot.lines.isEmpty {
            let reconciled = SubtitleLineReconciler.reconcileIDs(
                previous: previousAI,
                incoming: snapshot.lines
            )
            reconciledSnapshot = AISubtitlePreviewSnapshot(
                jobID: snapshot.jobID,
                localWorkID: snapshot.localWorkID,
                trackKey: snapshot.trackKey,
                trackID: snapshot.trackID,
                trackTitle: snapshot.trackTitle,
                mediaURLString: snapshot.mediaURLString,
                kind: snapshot.kind,
                expectsChineseTranslation: snapshot.expectsChineseTranslation,
                lines: reconciled,
                generatedThrough: snapshot.generatedThrough,
                completedUnits: snapshot.completedUnits,
                totalUnits: snapshot.totalUnits,
                sequence: snapshot.sequence
            )
        } else {
            reconciledSnapshot = snapshot
        }

        previewSnapshot = reconciledSnapshot
        recomputeSources(preferAIOnFreshLoad: false)
        return (activeLines, activeSource != previousSource, true)
    }

    func clearIncrementalPreview() -> (lines: [SubtitleLine], sourceChanged: Bool) {
        let previousSource = activeSource
        previewSnapshot = nil
        recomputeSources(preferAIOnFreshLoad: false)
        return (activeLines, activeSource != previousSource)
    }

    func reloadCompletedDiskSubtitles(
        track: TrackNode,
        siblings: [TrackNode],
        localWorkID: UUID?
    ) async -> (lines: [SubtitleLine], sourceChanged: Bool)? {
        let preLoadPreviewToken = previewSnapshot.map { ($0.jobID, $0.sequence) }
        let (loadedOriginal, loadedAI) = await fetchDiskSubtitles(
            track: track,
            siblings: siblings,
            localWorkID: localWorkID
        )
        guard !Task.isCancelled else { return nil }

        let previousSource = activeSource
        let previousAI = aiLines
        originalLines = loadedOriginal.lines
        originalHeader = loadedOriginal.header
        completedAILines = previousAI.isEmpty
            ? loadedAI.lines
            : SubtitleLineReconciler.reconcileIDs(previous: previousAI, incoming: loadedAI.lines)
        completedAIHeader = loadedAI.header
        let currentPreviewToken = previewSnapshot.map { ($0.jobID, $0.sequence) }
        if currentPreviewToken?.0 == preLoadPreviewToken?.0 && currentPreviewToken?.1 == preLoadPreviewToken?.1 {
            previewSnapshot = nil
        }
        recomputeSources(preferAIOnFreshLoad: true)
        return (activeLines, activeSource != previousSource)
    }

    private func fetchDiskSubtitles(
        track: TrackNode,
        siblings: [TrackNode],
        localWorkID: UUID?
    ) async -> (original: ParsedSubtitleDocument, ai: ParsedSubtitleDocument) {
        let matched = siblings.matchingSubtitles(for: track)
        let empty = ParsedSubtitleDocument(lines: [], header: nil)

        async let originalTask: ParsedSubtitleDocument = {
            guard let subtitle = matched.bundled,
                  let url = subtitle.downloadSourceURL else {
                return empty
            }
            do {
                let content = try await source.subtitleText(at: url)
                return SubtitleParser.parseDocument(content)
            } catch {
                DiagnosticLogService.shared.record(
                    level: .debug,
                    category: "SubtitleTrackController",
                    message: "Load bundled subtitle failed: \(error.localizedDescription)"
                )
                return empty
            }
        }()

        async let aiTask: ParsedSubtitleDocument = {
            if let aiNode = matched.preferredAI, let url = aiNode.downloadSourceURL {
                do {
                    if let loaded = try await storage.loadSubtitleDocument(at: url) { return loaded }
                } catch {
                    DiagnosticLogService.shared.record(
                        level: .debug,
                        category: "SubtitleTrackController",
                        message: "Load AI sibling node failed: \(error.localizedDescription)"
                    )
                }
            }
            if let audioURL = track.playbackURL,
               audioURL.isFileURL,
               let diskURL = Self.findSiblingAISubtitleURL(forAudioFileURL: audioURL) {
                do {
                    if let loaded = try await storage.loadSubtitleDocument(at: diskURL) { return loaded }
                } catch {
                    DiagnosticLogService.shared.record(
                        level: .debug,
                        category: "SubtitleTrackController",
                        message: "Load sibling AI file failed: \(error.localizedDescription)"
                    )
                }
            }
            guard let localWorkID else { return empty }
            let key = AISubtitleKey.trackKey(for: track)
            do {
                return try await storage.loadSubtitleDocument(for: localWorkID, trackKey: key) ?? empty
            } catch {
                DiagnosticLogService.shared.record(
                    level: .debug,
                    category: "SubtitleTrackController",
                    message: "Load stored AI subtitle failed: \(error.localizedDescription)"
                )
                return empty
            }
        }()

        return await (originalTask, aiTask)
    }

    private func recomputeSources(preferAIOnFreshLoad: Bool) {
        var sources: [SubtitleSourceKind] = []
        if !originalLines.isEmpty { sources.append(.original) }
        if !aiLines.isEmpty { sources.append(.aiGenerated) }
        availableSources = sources

        if let pinned = userSelectedSource {
            if sources.contains(pinned) {
                activeSource = pinned
                return
            }
            userSelectedSource = nil
        }

        if aiLines.isEmpty {
            activeSource = .original
            return
        }

        if originalLines.isEmpty {
            activeSource = .aiGenerated
            return
        }

        if preferAIOnFreshLoad, !completedAILines.isEmpty {
            activeSource = .aiGenerated
            return
        }

        if let previewSnapshot, !previewSnapshot.lines.isEmpty {
            if case .progressiveTranslation(let translatedCount, _) = previewSnapshot.kind, translatedCount > 0 {
                activeSource = .aiGenerated
            } else if !completedAILines.isEmpty {
                activeSource = .aiGenerated
            } else if activeSource != .aiGenerated {
                activeSource = .original
            }
            return
        }

        activeSource = !completedAILines.isEmpty ? .aiGenerated : .original
    }

    #if DEBUG
    func configureDebugSubtitles(
        original: [SubtitleLine],
        ai: [SubtitleLine],
        preferredSource: SubtitleSourceKind,
        originalHeader: AISubtitleVTTHeader? = nil,
        aiHeader: AISubtitleVTTHeader? = nil
    ) -> [SubtitleLine] {
        originalLines = original
        self.originalHeader = originalHeader
        completedAILines = ai
        completedAIHeader = aiHeader
        previewSnapshot = nil
        userSelectedSource = nil
        var sources: [SubtitleSourceKind] = []
        if !original.isEmpty { sources.append(.original) }
        if !ai.isEmpty { sources.append(.aiGenerated) }
        availableSources = sources
        activeSource = sources.contains(preferredSource) ? preferredSource : (sources.first ?? .original)
        return activeLines
    }
    #endif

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
