import Foundation

public enum SubtitlePostProcessor {
    public static let maxMergeGap: TimeInterval = 0.45
    public static let maxCueDuration: TimeInterval = 6.0
    public static let maxCueCharacters = 28
    public static let minCueDuration: TimeInterval = 0.3

    public static func process(_ rawLines: [SubtitleLine]) -> [SubtitleLine] {
        let cleaned = rawLines.compactMap { line -> SubtitleLine? in
            let text = normalizeWhitespace(line.originalText)
            guard isMeaningfulText(text) else { return nil }
            let start = max(0, line.start)
            let end = max(start + minCueDuration, line.end)
            return SubtitleLine(id: line.id, start: start, end: end, originalText: text, translatedText: line.translatedText)
        }
        .sorted { ($0.start, $0.end) < ($1.start, $1.end) }

        let deduplicated = filterRepetitionHallucinations(cleaned)
        let merged = mergeShortFragments(deduplicated)
        return SubtitleCueSegmenter.splitLongCues(
            merged,
            maxCJKCharacters: maxCueCharacters,
            maxDuration: maxCueDuration
        )
    }

    public static func normalizeWhitespace(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func isMeaningfulText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let stripped = trimmed.unicodeScalars.filter {
            !CharacterSet.punctuationCharacters.contains($0) &&
            !CharacterSet.symbols.contains($0) &&
            !CharacterSet.whitespacesAndNewlines.contains($0)
        }
        return !stripped.isEmpty
    }

    public static func filterRepetitionHallucinations(_ lines: [SubtitleLine]) -> [SubtitleLine] {
        guard !lines.isEmpty else { return [] }
        var result: [SubtitleLine] = []
        var run: [SubtitleLine] = []
        var runKey = ""

        func flushRun() {
            if run.count < 4 {
                result.append(contentsOf: run)
            }
            run.removeAll(keepingCapacity: true)
        }

        for line in lines {
            if hasExcessiveInternalRepetition(line.originalText) {
                continue
            }
            let key = comparisonKey(line.originalText)
            if key == runKey, !key.isEmpty {
                run.append(line)
            } else {
                flushRun()
                runKey = key
                run = [line]
            }
        }
        flushRun()
        return result
    }

    public static func mergeShortFragments(_ lines: [SubtitleLine]) -> [SubtitleLine] {
        guard !lines.isEmpty else { return [] }
        var merged: [SubtitleLine] = []
        var current = lines[0]

        for next in lines.dropFirst() {
            let gap = next.start - current.end
            let combinedDuration = max(next.end, current.end) - current.start
            let joined = joinFragments(current.originalText, next.originalText)
            let endsWithSentenceStop = current.originalText.last.map { "。！？.!?".contains($0) } ?? false

            if !endsWithSentenceStop,
               gap <= maxMergeGap,
               combinedDuration <= maxCueDuration,
               joined.count <= maxCueCharacters {
                current = SubtitleLine(
                    id: current.id,
                    start: current.start,
                    end: max(current.end, next.end),
                    text: joined
                )
            } else {
                merged.append(current)
                current = next
            }
        }
        merged.append(current)
        return merged
    }

    static func joinFragments(_ first: String, _ second: String) -> String {
        guard let firstLast = first.unicodeScalars.last, let secondFirst = second.unicodeScalars.first else {
            return first + second
        }
        if firstLast.isASCII && secondFirst.isASCII {
            return "\(first) \(second)"
        }
        return first + second
    }

    static func comparisonKey(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter {
            !CharacterSet.punctuationCharacters.contains($0) &&
            !CharacterSet.symbols.contains($0) &&
            !CharacterSet.whitespacesAndNewlines.contains($0)
        })
    }

    private static func hasExcessiveInternalRepetition(_ text: String) -> Bool {
        let chars = Array(text.replacingOccurrences(of: " ", with: ""))
        guard chars.count >= 12 else { return false }
        var consecutive = 1
        for index in 1..<chars.count {
            if chars[index] == chars[index - 1] {
                consecutive += 1
                if consecutive >= 8 { return true }
            } else {
                consecutive = 1
            }
        }
        return false
    }
}
