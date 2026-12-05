import Foundation

nonisolated enum SubtitleCueSegmenter {
    static let maxCJKCharacters = 28
    static let maxCueDuration: TimeInterval = 6.5
    static let minCueDuration: TimeInterval = 0.3

    /// Snaps predicted `start` times lightly to nearby real acoustic speech onsets inside the chunk.
    static func snapTimestamps(
        _ lines: [SubtitleLine],
        to speechIntervals: [SpeechInterval],
        chunkOffset: TimeInterval,
        maxSnapDistance: TimeInterval = 0.8
    ) -> [SubtitleLine] {
        guard !lines.isEmpty, !speechIntervals.isEmpty else { return lines }
        var result: [SubtitleLine] = []
        result.reserveCapacity(lines.count)

        for (index, line) in lines.enumerated() {
            var newStart = line.start
            let minAllowedStart = index == 0 ? chunkOffset : result[index - 1].start + 0.15
            var bestDistance = maxSnapDistance + 0.001

            for interval in speechIntervals {
                let candidateStart = chunkOffset + interval.start
                let distance = abs(candidateStart - line.start)
                if distance < bestDistance,
                   candidateStart >= minAllowedStart,
                   candidateStart <= line.end - minCueDuration {
                    bestDistance = distance
                    newStart = candidateStart
                }
            }

            result.append(
                SubtitleLine(
                    id: line.id,
                    start: newStart,
                    end: max(newStart + minCueDuration, line.end),
                    originalText: line.originalText,
                    translatedText: line.translatedText
                )
            )
        }
        return result
    }

    /// Merges adjacent chunks when an overlap bridge was used, keeping interior (more complete) cues on duplicate matches.
    static func deduplicateOverlap(
        previous: [SubtitleLine],
        incoming: [SubtitleLine],
        boundaryTime: TimeInterval,
        overlapSeconds: TimeInterval
    ) -> [SubtitleLine] {
        guard overlapSeconds > 0, !previous.isEmpty, !incoming.isEmpty else {
            return previous + incoming
        }

        let bandStart = boundaryTime - overlapSeconds - 1.0
        let bandEnd = boundaryTime + overlapSeconds + 1.0

        var keptPrevious = previous
        var droppedIncomingIndices = Set<Int>()
        var droppedPreviousIndices = Set<Int>()

        for inIdx in incoming.indices {
            let inLine = incoming[inIdx]
            guard inLine.start <= bandEnd else { break }

            for prevIdx in stride(from: previous.count - 1, through: 0, by: -1) {
                if droppedPreviousIndices.contains(prevIdx) { continue }
                let prevLine = previous[prevIdx]
                if prevLine.end < bandStart { break }

                let timeOverlap = min(prevLine.end, inLine.end) - max(prevLine.start, inLine.start)
                let nearInTime = timeOverlap > -1.5
                guard nearInTime else { continue }

                let sim = textSimilarity(prevLine.originalText, inLine.originalText)
                if sim >= 0.55 {
                    let prevLen = normalizedKey(prevLine.originalText).count
                    let inLen = normalizedKey(inLine.originalText).count
                    if abs(prevLen - inLen) >= 3 {
                        if prevLen >= inLen {
                            droppedIncomingIndices.insert(inIdx)
                        } else {
                            droppedPreviousIndices.insert(prevIdx)
                        }
                    } else {
                        let prevDistFromEnd = abs((boundaryTime + overlapSeconds * 0.5) - ((prevLine.start + prevLine.end) * 0.5))
                        let inDistFromStart = abs(((inLine.start + inLine.end) * 0.5) - (boundaryTime - overlapSeconds * 0.5))
                        if prevDistFromEnd >= inDistFromStart {
                            droppedIncomingIndices.insert(inIdx)
                        } else {
                            droppedPreviousIndices.insert(prevIdx)
                        }
                    }
                    break
                }
            }
        }

        if !droppedPreviousIndices.isEmpty {
            keptPrevious = previous.enumerated().compactMap { droppedPreviousIndices.contains($0.offset) ? nil : $0.element }
        }
        let keptIncoming = incoming.enumerated().compactMap { droppedIncomingIndices.contains($0.offset) ? nil : $0.element }
        return keptPrevious + keptIncoming
    }

    /// Splits oversized cues (>28 chars or >6.5s) cleanly inside their own time range so subtitles stay 1-2 lines on mobile.
    static func splitLongCues(
        _ lines: [SubtitleLine],
        maxCJKCharacters: Int = maxCJKCharacters,
        maxDuration: TimeInterval = maxCueDuration
    ) -> [SubtitleLine] {
        var output: [SubtitleLine] = []
        output.reserveCapacity(lines.count)

        for line in lines {
            let trimmedOrig = line.originalText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedOrig.isEmpty else { continue }
            let dur = max(minCueDuration, line.end - line.start)

            let needsSplit = trimmedOrig.count > maxCJKCharacters || dur > maxDuration
            guard needsSplit else {
                output.append(line)
                continue
            }

            let origParts = splitTextIntoBalancedClauses(trimmedOrig, maxChars: maxCJKCharacters)
            guard origParts.count > 1 else {
                output.append(line)
                continue
            }

            let zhParts: [String?]?
            if let zh = line.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines), !zh.isEmpty {
                let rawZhParts = splitTextIntoBalancedClauses(zh, targetParts: origParts.count, maxChars: maxCJKCharacters + 6)
                if rawZhParts.count == origParts.count {
                    zhParts = rawZhParts.map { Optional($0) }
                } else if trimmedOrig.count > 44 {
                    let balancedZh = rebalanceParts(rawZhParts, targetCount: origParts.count)
                    zhParts = balancedZh.count == origParts.count ? balancedZh.map { Optional($0) } : nil
                } else {
                    zhParts = nil
                }
            } else {
                zhParts = Array(repeating: nil, count: origParts.count)
            }

            guard let resolvedZhParts = zhParts else {
                output.append(line)
                continue
            }

            let totalChars = max(1, origParts.reduce(0) { $0 + max(1, $1.count) })
            var cursor = line.start
            for (idx, part) in origParts.enumerated() {
                let isLast = idx == origParts.count - 1
                let share = dur * (Double(max(1, part.count)) / Double(totalChars))
                let nextEnd = isLast ? line.end : min(line.end - 0.1, cursor + max(minCueDuration, share))
                let effectiveEnd = max(cursor + minCueDuration, nextEnd)
                output.append(
                    SubtitleLine(
                        start: cursor,
                        end: effectiveEnd,
                        originalText: part,
                        translatedText: resolvedZhParts[idx]
                    )
                )
                cursor = effectiveEnd
            }
        }
        return output
    }

    static func textSimilarity(_ lhs: String, _ rhs: String) -> Double {
        let a = normalizedKey(lhs)
        let b = normalizedKey(rhs)
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        if a == b || a.contains(b) || b.contains(a) {
            return 1.0
        }
        let aChars = Array(a)
        let bChars = Array(b)
        if aChars.count < 2 || bChars.count < 2 {
            return a == b ? 1.0 : 0.0
        }
        var aBigrams: [String: Int] = [:]
        for i in 0..<(aChars.count - 1) {
            let g = String(aChars[i...i + 1])
            aBigrams[g, default: 0] += 1
        }
        var overlap = 0
        for i in 0..<(bChars.count - 1) {
            let g = String(bChars[i...i + 1])
            if let count = aBigrams[g], count > 0 {
                overlap += 1
                aBigrams[g] = count - 1
            }
        }
        return (2.0 * Double(overlap)) / Double((aChars.count - 1) + (bChars.count - 1))
    }

    private static func normalizedKey(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter {
            !CharacterSet.punctuationCharacters.contains($0) &&
            !CharacterSet.symbols.contains($0) &&
            !CharacterSet.whitespacesAndNewlines.contains($0)
        })
    }

    private static func splitTextIntoBalancedClauses(
        _ text: String,
        targetParts: Int? = nil,
        maxChars: Int
    ) -> [String] {
        let strongStops: Set<Character> = ["。", "！", "？", ".", "!", "?"]
        let weakStops: Set<Character> = ["、", "，", ",", "；", ";", "…", "—", "〜", "～"]

        let strongChunks = split(text, on: strongStops, minPieceChars: 4)
        var clauses: [String] = []
        for chunk in strongChunks {
            if chunk.count > maxChars || (targetParts != nil && strongChunks.count < (targetParts ?? 0)) {
                let sub = split(chunk, on: weakStops, minPieceChars: 4)
                clauses.append(contentsOf: sub)
            } else {
                clauses.append(chunk)
            }
        }

        // Merge tiny trailing/leading pieces back so we don't make 1-2 character cues unless forced.
        var compact: [String] = []
        for piece in clauses {
            if let last = compact.last,
               (last.count + piece.count <= maxChars && (last.count < 6 || piece.count < 6)) {
                compact[compact.count - 1] = joinClauses(last, piece)
            } else {
                compact.append(piece)
            }
        }

        // Hard split only if any single piece still greatly exceeds maxChars with no punctuation.
        var finalParts: [String] = []
        for piece in compact {
            if piece.count > maxChars + 8 {
                let chars = Array(piece)
                let mid = chars.count / 2
                finalParts.append(String(chars[..<mid]).trimmingCharacters(in: .whitespaces))
                finalParts.append(String(chars[mid...]).trimmingCharacters(in: .whitespaces))
            } else {
                finalParts.append(piece)
            }
        }
        return finalParts.filter { !$0.isEmpty }
    }

    private static func split(_ text: String, on stops: Set<Character>, minPieceChars: Int) -> [String] {
        var result: [String] = []
        var buffer = ""
        for ch in text {
            buffer.append(ch)
            if stops.contains(ch), buffer.trimmingCharacters(in: .whitespacesAndNewlines).count >= minPieceChars {
                let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { result.append(trimmed) }
                buffer = ""
            }
        }
        let remainder = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !remainder.isEmpty {
            result.append(remainder)
        }
        return result
    }

    private static func rebalanceParts(_ parts: [String], targetCount: Int) -> [String] {
        guard targetCount > 1, parts.count != targetCount else { return parts }
        var working = parts
        while working.count > targetCount {
            var bestIdx = 0
            var bestScore = Int.max
            for i in 0..<(working.count - 1) {
                let score = working[i].count + working[i + 1].count
                if score < bestScore {
                    bestScore = score
                    bestIdx = i
                }
            }
            working[bestIdx] = joinClauses(working[bestIdx], working[bestIdx + 1])
            working.remove(at: bestIdx + 1)
        }
        return working
    }

    private static func joinClauses(_ a: String, _ b: String) -> String {
        guard let last = a.unicodeScalars.last, let first = b.unicodeScalars.first else {
            return a + b
        }
        if last.isASCII && first.isASCII {
            return "\(a) \(b)"
        }
        return a + b
    }
}
