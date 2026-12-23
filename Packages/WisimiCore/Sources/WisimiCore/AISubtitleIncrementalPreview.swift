import CryptoKit
import Foundation

public extension SubtitleLine {
    /// Deterministically derives a stable UUID for a split child cue so repeated incremental
    /// projections of the same parent cue never churn SwiftUI row identity or TTS prefetch keys.
    static func derivedID(from parentID: UUID, partIndex: Int) -> UUID {
        var input = Data()
        input.reserveCapacity(24)
        withUnsafeBytes(of: parentID.uuid) { input.append(contentsOf: $0) }
        var indexBE = Int64(partIndex).bigEndian
        withUnsafeBytes(of: &indexBE) { input.append(contentsOf: $0) }
        var bytes = Array(SHA256.hash(data: input).prefix(16))
        // RFC 4122 version 5 + variant bits
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let tuple: uuid_t = (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        )
        return UUID(uuid: tuple)
    }
}

public struct AISubtitlePreviewSnapshot: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// Audio transcription covering [0, generatedThrough]; later audio is not yet generated.
        case prefixTranscription
        /// Full timeline present: lines[0..<translatedCount] are bilingual, remaining lines show original text.
        case progressiveTranslation(translatedCount: Int, totalCount: Int)
    }

    public let jobID: UUID
    public let localWorkID: UUID
    public let trackKey: String
    public let trackID: String
    public let trackTitle: String
    public let mediaURLString: String?
    public let kind: Kind
    public let expectsChineseTranslation: Bool
    public let lines: [SubtitleLine]
    public let generatedThrough: TimeInterval
    public let completedUnits: Int
    public let totalUnits: Int
    public let sequence: UInt64

    public init(
        jobID: UUID,
        localWorkID: UUID,
        trackKey: String,
        trackID: String,
        trackTitle: String,
        mediaURLString: String? = nil,
        kind: Kind,
        expectsChineseTranslation: Bool,
        lines: [SubtitleLine],
        generatedThrough: TimeInterval,
        completedUnits: Int,
        totalUnits: Int,
        sequence: UInt64
    ) {
        self.jobID = jobID
        self.localWorkID = localWorkID
        self.trackKey = trackKey
        self.trackID = trackID
        self.trackTitle = trackTitle
        self.mediaURLString = mediaURLString
        self.kind = kind
        self.expectsChineseTranslation = expectsChineseTranslation
        self.lines = lines
        self.generatedThrough = generatedThrough
        self.completedUnits = completedUnits
        self.totalUnits = totalUnits
        self.sequence = sequence
    }

    public func isLineAwaitingTranslation(_ line: SubtitleLine) -> Bool {
        expectsChineseTranslation && !line.isBilingual
    }

    public func isPositionBeyondFrontier(_ position: TimeInterval, tolerance: TimeInterval = 1.0) -> Bool {
        guard case .prefixTranscription = kind, generatedThrough > 0 else { return false }
        return position > generatedThrough + tolerance
    }
}

public enum AISubtitleUpdateEvent: Equatable, Sendable {
    case incremental(AISubtitlePreviewSnapshot)
    case finalized(localWorkID: UUID, trackID: String, trackKey: String, trackTitle: String, mediaURLString: String? = nil)
    case reverted(localWorkID: UUID, trackID: String, trackKey: String, trackTitle: String, mediaURLString: String? = nil)
}

public enum AISubtitleTrackMatcher {
    /// Directory-aware subtitle-to-audio matcher preventing cross-directory hijacks
    /// (e.g. `SEあり/01.lrc` vs `SEなし/01.mp3`) and numeric prefix collisions (`1.lrc` vs `10.mp3`).
    public static func matches(
        subtitleTitle: String,
        subtitleURL: URL?,
        audioTitle: String,
        audioURL: URL?
    ) -> Bool {
        if let subtitleURL, let audioURL, subtitleURL.isFileURL, audioURL.isFileURL {
            let subDir = subtitleURL.deletingLastPathComponent().standardizedFileURL
            let audioDir = audioURL.deletingLastPathComponent().standardizedFileURL
            guard subDir == audioDir else { return false }
        }
        guard SubtitleFileNaming.matches(subtitleFileName: subtitleTitle, audioFileName: audioTitle) else {
            return false
        }
        guard let parsed = SubtitleFileNaming.parse(fileName: subtitleTitle) else { return false }
        if parsed.origin == .ai { return true }

        let audioStem = URL(fileURLWithPath: audioTitle).deletingPathExtension().lastPathComponent
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let subStem = parsed.stem
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if audioStem == subStem { return true }
        guard audioStem.hasPrefix(subStem), subStem.count < audioStem.count else { return false }
        let nextChar = audioStem[audioStem.index(audioStem.startIndex, offsetBy: subStem.count)]
        // Reject numeric stem prefix bleed such as "1" matching "10".."19".
        if subStem.last?.isASCII == true, subStem.last?.isNumber == true,
           nextChar.isASCII, nextChar.isNumber {
            return false
        }
        return true
    }
}

public struct AISubtitleSplitCache: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public let source: SubtitleLine
        public let rendered: [SubtitleLine]

        public init(source: SubtitleLine, rendered: [SubtitleLine]) {
            self.source = source
            self.rendered = rendered
        }
    }

    public private(set) var entriesByID: [SubtitleLine.ID: Entry]

    public init(entriesByID: [SubtitleLine.ID: Entry] = [:]) {
        self.entriesByID = entriesByID
    }

    /// Incrementally splits and filters raw cues in O(changed) time while pruning removed IDs.
    public mutating func project(_ rawLines: [SubtitleLine]) -> [SubtitleLine] {
        var nextEntries: [SubtitleLine.ID: Entry] = [:]
        nextEntries.reserveCapacity(rawLines.count)
        var output: [SubtitleLine] = []
        output.reserveCapacity(rawLines.count)

        for raw in rawLines {
            if let existing = entriesByID[raw.id], existing.source == raw {
                nextEntries[raw.id] = existing
                output.append(contentsOf: existing.rendered)
            } else {
                let split = SubtitleCueSegmenter.splitLongCues([raw])
                    .filter { SubtitlePostProcessor.isMeaningfulText($0.originalText) }
                let entry = Entry(source: raw, rendered: split)
                nextEntries[raw.id] = entry
                output.append(contentsOf: split)
            }
        }
        entriesByID = nextEntries
        return output
    }
}

public enum AISubtitlePreviewBuilder {
    public static func fromCloudChunkCheckpoint(
        _ checkpoint: AISubtitleChunkCheckpoint,
        job: AISubtitleJob,
        sequence: UInt64,
        splitCache: AISubtitleSplitCache = AISubtitleSplitCache()
    ) -> (snapshot: AISubtitlePreviewSnapshot, splitCache: AISubtitleSplitCache) {
        var cache = splitCache
        let displayLines = cache.project(checkpoint.accumulatedLines)
        let frontier = max(checkpoint.coveredUntil ?? 0, displayLines.last?.end ?? 0)
        let snapshot = AISubtitlePreviewSnapshot(
            jobID: job.id,
            localWorkID: job.localWorkID,
            trackKey: job.trackKey,
            trackID: job.trackID,
            trackTitle: job.trackTitle,
            mediaURLString: job.existingSubtitleURLString ?? job.audioURLString,
            kind: .prefixTranscription,
            expectsChineseTranslation: job.translateToChinese && !job.sourceLanguage.isChinese,
            lines: displayLines,
            generatedThrough: frontier,
            completedUnits: checkpoint.completedChunkCount,
            totalUnits: checkpoint.totalChunkCount,
            sequence: sequence
        )
        return (snapshot, cache)
    }

    public static func fromOfflineASRCheckpoint(
        _ checkpoint: AISubtitleChunkCheckpoint,
        job: AISubtitleJob,
        sequence: UInt64,
        previousLines: [SubtitleLine] = []
    ) -> AISubtitlePreviewSnapshot {
        let processed = SubtitlePostProcessor.process(checkpoint.accumulatedLines)
        let reconciled = previousLines.isEmpty
            ? processed
            : SubtitleLineReconciler.reconcileIDs(previous: previousLines, incoming: processed)
        let frontier = max(checkpoint.coveredUntil ?? 0, reconciled.last?.end ?? 0)
        return AISubtitlePreviewSnapshot(
            jobID: job.id,
            localWorkID: job.localWorkID,
            trackKey: job.trackKey,
            trackID: job.trackID,
            trackTitle: job.trackTitle,
            mediaURLString: job.existingSubtitleURLString ?? job.audioURLString,
            kind: .prefixTranscription,
            expectsChineseTranslation: job.translateToChinese && !job.sourceLanguage.isChinese,
            lines: reconciled,
            generatedThrough: frontier,
            completedUnits: checkpoint.completedChunkCount,
            totalUnits: checkpoint.totalChunkCount,
            sequence: sequence
        )
    }

    public static func fromIntermediateTranscript(
        _ sourceLines: [SubtitleLine],
        job: AISubtitleJob,
        sequence: UInt64,
        previousLines: [SubtitleLine] = []
    ) -> AISubtitlePreviewSnapshot {
        let reconciled = previousLines.isEmpty
            ? sourceLines
            : SubtitleLineReconciler.reconcileIDs(previous: previousLines, incoming: sourceLines)
        return AISubtitlePreviewSnapshot(
            jobID: job.id,
            localWorkID: job.localWorkID,
            trackKey: job.trackKey,
            trackID: job.trackID,
            trackTitle: job.trackTitle,
            mediaURLString: job.existingSubtitleURLString ?? job.audioURLString,
            kind: .progressiveTranslation(translatedCount: 0, totalCount: reconciled.count),
            expectsChineseTranslation: job.translateToChinese && !job.sourceLanguage.isChinese,
            lines: reconciled,
            generatedThrough: reconciled.last?.end ?? 0,
            completedUnits: 0,
            totalUnits: reconciled.count,
            sequence: sequence
        )
    }

    public static func fromTranslationCheckpoint(
        _ checkpoint: AITranslationCheckpoint,
        sourceLines: [SubtitleLine],
        job: AISubtitleJob,
        sequence: UInt64
    ) -> AISubtitlePreviewSnapshot {
        let prefixCount = min(checkpoint.completedCount, checkpoint.translatedLines.count)
        let translatedPrefix = Array(checkpoint.translatedLines.prefix(prefixCount))
        let suffix: [SubtitleLine] = prefixCount < sourceLines.count
            ? Array(sourceLines.dropFirst(prefixCount))
            : []
        let combined = translatedPrefix + suffix
        let total = max(checkpoint.totalCount, combined.count)
        let frontier = translatedPrefix.last?.end ?? 0
        return AISubtitlePreviewSnapshot(
            jobID: job.id,
            localWorkID: job.localWorkID,
            trackKey: job.trackKey,
            trackID: job.trackID,
            trackTitle: job.trackTitle,
            mediaURLString: job.existingSubtitleURLString ?? job.audioURLString,
            kind: .progressiveTranslation(translatedCount: prefixCount, totalCount: total),
            expectsChineseTranslation: true,
            lines: combined,
            generatedThrough: frontier,
            completedUnits: prefixCount,
            totalUnits: total,
            sequence: sequence
        )
    }
}

public enum SubtitleLineReconciler {
    /// Transfers previous UUIDs onto matching incoming lines in O(N) monotonic order so
    /// finalize() alignment shifts and VTT millisecond rounding preserve row & narration identity.
    public static func reconcileIDs(
        previous: [SubtitleLine],
        incoming: [SubtitleLine],
        timeTolerance: TimeInterval = 1.5
    ) -> [SubtitleLine] {
        guard !previous.isEmpty, !incoming.isEmpty else { return incoming }

        var result: [SubtitleLine] = []
        result.reserveCapacity(incoming.count)
        let incomingIDs = Set(incoming.map(\.id))
        var prevCursor = 0
        var usedPrevIndices = Set<Int>()
        var usedResultIDs = Set<UUID>()

        for line in incoming {
            while prevCursor < previous.count, previous[prevCursor].start < line.start - timeTolerance {
                prevCursor += 1
            }

            let targetKey = normalizedMatchKey(line.originalText)
            var matchedIndex: Int?
            var bestDelta = Double.greatestFiniteMagnitude
            var probe = prevCursor
            while probe < previous.count, previous[probe].start <= line.start + timeTolerance {
                if !usedPrevIndices.contains(probe) {
                    let prev = previous[probe]
                    let delta = abs(prev.start - line.start)
                    if prev.id == line.id, !usedResultIDs.contains(prev.id) {
                        matchedIndex = probe
                        break
                    }
                    if !incomingIDs.contains(prev.id),
                       !usedResultIDs.contains(prev.id),
                       normalizedMatchKey(prev.originalText) == targetKey,
                       delta < bestDelta {
                        bestDelta = delta
                        matchedIndex = probe
                    }
                }
                probe += 1
            }

            let resolvedID: UUID
            if let idx = matchedIndex {
                usedPrevIndices.insert(idx)
                resolvedID = previous[idx].id
            } else if !usedResultIDs.contains(line.id) {
                resolvedID = line.id
            } else {
                resolvedID = UUID()
            }
            usedResultIDs.insert(resolvedID)

            if line.id == resolvedID {
                result.append(line)
            } else {
                result.append(
                    SubtitleLine(
                        id: resolvedID,
                        start: line.start,
                        end: line.end,
                        originalText: line.originalText,
                        translatedText: line.translatedText
                    )
                )
            }
        }
        return result
    }

    private static func normalizedMatchKey(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

public enum NarrationContinuityDecision: Equatable, Sendable {
    case preserve(updatedCutoff: TimeInterval)
    case deferUntranslated
    case resync
}

public enum NarrationContinuityPolicy {
    public static func evaluate(
        previousNarrationID: String?,
        previousWindow: Range<TimeInterval>?,
        position: TimeInterval,
        newNarrationID: String?,
        newCutoff: TimeInterval?,
        isAwaitingTranslation: Bool
    ) -> NarrationContinuityDecision {
        if isAwaitingTranslation {
            return .deferUntranslated
        }
        if let previousNarrationID,
           let newNarrationID,
           previousNarrationID == newNarrationID,
           let newCutoff {
            return .preserve(updatedCutoff: newCutoff)
        }
        if previousNarrationID != nil,
           newNarrationID == nil,
           let previousWindow,
           previousWindow.contains(position) {
            return .preserve(updatedCutoff: previousWindow.upperBound)
        }
        return .resync
    }
}

public enum SubtitleFrontierFormatter {
    public static func formatTimestamp(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds.rounded(.down)))
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }
}
