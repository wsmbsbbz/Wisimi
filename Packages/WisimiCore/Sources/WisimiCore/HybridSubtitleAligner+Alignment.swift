import Foundation

extension HybridSubtitleAligner {
    /// Hybrid alignment: aligns cloud cues to Apple word-level phonetic stream within ±`timeBandSeconds`,
    /// refines edges against Silero VAD, and falls back to bounded VAD DP alignment for missed whispers.
    public static func align(
        cues: [SubtitleLine],
        vadFallbackCues: [SubtitleLine],
        wordTokens: [WordLevelSpeechToken],
        vadSegments: [SpeechInterval],
        language: AISubtitleLanguage,
        timeBandSeconds: TimeInterval = 8.0
    ) -> [SubtitleLine] {
        guard !cues.isEmpty else { return [] }
        let stream = flattenWordCharStream(wordTokens)
        let query = buildQuery(cues: cues, language: language)
        guard !wordTokens.isEmpty, !stream.chars.isEmpty, !query.chars.isEmpty else {
            let fallback = vadFallbackCues.count == cues.count ? vadFallbackCues : cues
            return enforceMonotonic(fallback)
        }

        let rStarts = stream.times.map(\.start)
        let qBands = computeSearchBands(
            cues: cues,
            query: query,
            rStarts: rStarts,
            rCount: stream.chars.count,
            timeBandSeconds: timeBandSeconds
        )
        let backRows = runBandedDP(qChars: query.chars, rChars: stream.chars, qBands: qBands)
        let matchedRForQ = backtrackMatches(
            qChars: query.chars,
            rChars: stream.chars,
            backRows: backRows.rows,
            finalColumn: backRows.finalColumn
        )
        let scored = scoreAlignedCues(
            cues: cues,
            cueSpans: query.cueSpans,
            matchedRForQ: matchedRForQ,
            rTimes: stream.times
        )
        let refined = refineAlignedTimings(
            aligned: scored.aligned,
            isHighConfidence: scored.isHighConfidence,
            vadFallbackCues: vadFallbackCues,
            vadSegments: vadSegments
        )
        return enforceMonotonic(refined)
    }

    private struct HybridQuery {
        let chars: [Character]
        let cueIndex: [Int]
        let cueSpans: [(start: Int, end: Int)]
    }

    private static func buildQuery(cues: [SubtitleLine], language: AISubtitleLanguage) -> HybridQuery {
        var qChars: [Character] = []
        var qCueIndex: [Int] = []
        var cueSpans: [(start: Int, end: Int)] = []
        cueSpans.reserveCapacity(cues.count)

        for (ci, cue) in cues.enumerated() {
            let key = JapanesePhoneticTokenizer.normalizedPhoneticKey(for: cue.originalText, language: language)
            let qStart = qChars.count
            for ch in key {
                qChars.append(ch)
                qCueIndex.append(ci)
            }
            cueSpans.append((qStart, qChars.count))
        }
        return HybridQuery(chars: qChars, cueIndex: qCueIndex, cueSpans: cueSpans)
    }

    private static func computeSearchBands(
        cues: [SubtitleLine],
        query: HybridQuery,
        rStarts: [TimeInterval],
        rCount: Int,
        timeBandSeconds: TimeInterval
    ) -> [(lo: Int, hi: Int)] {
        let n = query.chars.count
        var qBands: [(lo: Int, hi: Int)] = []
        qBands.reserveCapacity(n)
        for i in 0..<n {
            let ci = query.cueIndex[i]
            let cue = cues[ci]
            let span = query.cueSpans[ci]
            let frac = Double(i - span.start) / Double(max(1, span.end - span.start))
            let estT = cue.start + frac * max(0.1, cue.end - cue.start)
            let lo = max(0, lowerBound(rStarts, target: estT - timeBandSeconds) - 5)
            let hi = min(rCount, upperBound(rStarts, target: estT + timeBandSeconds) + 5)
            qBands.append((lo, max(lo, hi)))
        }
        return qBands
    }

    private static func runBandedDP(
        qChars: [Character],
        rChars: [Character],
        qBands: [(lo: Int, hi: Int)]
    ) -> (rows: [[Int: UInt8]], finalColumn: Int) {
        let skipR = -0.05
        let skipQ = -0.60
        let matchScore = 2.0
        let mismatchScore = -1.0

        var prevScores = [Int: Double]()
        for j in qBands[0].lo...qBands[0].hi {
            prevScores[j] = 0
        }

        var backRows: [[Int: UInt8]] = []
        backRows.reserveCapacity(qChars.count)

        for i in qChars.indices {
            let qCh = qChars[i]
            let band = qBands[i]
            var curScores: [Int: Double] = [:]
            curScores.reserveCapacity(band.hi - band.lo + 1)
            var curBack: [Int: UInt8] = [:]
            curBack.reserveCapacity(band.hi - band.lo + 1)

            if prevScores.isEmpty {
                for j in band.lo...band.hi {
                    prevScores[j] = 0
                }
            }

            var bestPrevJ = band.lo
            var bestPrevVal = -Double.greatestFiniteMagnitude
            for (col, val) in prevScores where val > bestPrevVal {
                bestPrevVal = val
                bestPrevJ = col
            }

            for j in band.lo...band.hi {
                let skipQBase = prevScores[j] ?? (bestPrevVal + skipR * Double(abs(j - bestPrevJ)))
                var bestS = skipQBase + skipQ
                var op: UInt8 = 1

                if j > 0, let diagPrev = prevScores[j - 1] {
                    let sDiag = diagPrev + (qCh == rChars[j - 1] ? matchScore : mismatchScore)
                    if sDiag > bestS {
                        bestS = sDiag
                        op = 0
                    }
                }

                if j > band.lo, let left = curScores[j - 1] {
                    let sSkipR = left + skipR
                    if sSkipR > bestS {
                        bestS = sSkipR
                        op = 2
                    }
                }

                curScores[j] = bestS
                curBack[j] = op
            }

            backRows.append(curBack)
            prevScores = curScores
        }

        let finalColumn = prevScores.max(by: { $0.value < $1.value })?.key ?? 0
        return (backRows, finalColumn)
    }

    private static func backtrackMatches(
        qChars: [Character],
        rChars: [Character],
        backRows: [[Int: UInt8]],
        finalColumn: Int
    ) -> [Int?] {
        var j = finalColumn
        var matchedRForQ = [Int?](repeating: nil, count: qChars.count)

        for i in stride(from: qChars.count - 1, through: 0, by: -1) {
            let row = backRows[i]
            var op = row[j]
            if op == nil {
                if let nearestCol = row.keys.min(by: { abs($0 - j) < abs($1 - j) }) {
                    j = nearestCol
                    op = row[j]
                } else {
                    continue
                }
            }
            while op == 2, j > 0 {
                j -= 1
                op = row[j] ?? 1
            }
            if op == 0, j > 0 {
                if qChars[i] == rChars[j - 1] {
                    matchedRForQ[i] = j - 1
                }
                j -= 1
            }
        }
        return matchedRForQ
    }

    private static func scoreAlignedCues(
        cues: [SubtitleLine],
        cueSpans: [(start: Int, end: Int)],
        matchedRForQ: [Int?],
        rTimes: [(start: TimeInterval, end: TimeInterval)]
    ) -> (aligned: [SubtitleLine], isHighConfidence: [Bool]) {
        var aligned = cues
        var isHighConfidence = Array(repeating: false, count: cues.count)

        for (ci, cue) in cues.enumerated() {
            let span = cueSpans[ci]
            let qLen = span.end - span.start
            guard qLen > 0 else { continue }

            let rawMatchedQ = (span.start..<span.end).filter { matchedRForQ[$0] != nil }
            let clusteredQ = clusterMatchedQueryIndices(rawMatchedQ, matchedRForQ: matchedRForQ, rTimes: rTimes)

            let conf = Double(clusteredQ.count) / Double(qLen)
            let minMatchedChars = qLen >= 4 ? 3 : 2
            let highConf = clusteredQ.count >= minMatchedChars && conf >= highConfidenceThreshold
            isHighConfidence[ci] = highConf

            if highConf,
               let firstQ = clusteredQ.first, let lastQ = clusteredQ.last,
               let firstR = matchedRForQ[firstQ], let lastR = matchedRForQ[lastQ] {
                let firstOffset = firstQ - span.start
                let lastOffset = (span.end - 1) - lastQ
                let ns = max(0, rTimes[firstR].start - Double(firstOffset) * 0.06)
                let ne = max(ns + minCueDuration, rTimes[lastR].end + Double(lastOffset) * 0.06)
                aligned[ci] = SubtitleLine(
                    id: cue.id,
                    start: ns,
                    end: ne,
                    originalText: cue.originalText,
                    translatedText: cue.translatedText
                )
            }
        }
        return (aligned, isHighConfidence)
    }

    private static func clusterMatchedQueryIndices(
        _ rawMatchedQ: [Int],
        matchedRForQ: [Int?],
        rTimes: [(start: TimeInterval, end: TimeInterval)]
    ) -> [Int] {
        guard rawMatchedQ.count >= 2 else { return rawMatchedQ }
        let rawR = rawMatchedQ.compactMap { matchedRForQ[$0] }
        let clusteredR = denseCluster(rawR, rTimes: rTimes, maxGap: 1.2)
        guard let rMin = clusteredR.first, let rMax = clusteredR.last else { return rawMatchedQ }
        return rawMatchedQ.filter {
            guard let rIdx = matchedRForQ[$0] else { return false }
            return rIdx >= rMin && rIdx <= rMax
        }
    }

    private static func refineAlignedTimings(
        aligned initialAligned: [SubtitleLine],
        isHighConfidence: [Bool],
        vadFallbackCues: [SubtitleLine],
        vadSegments: [SpeechInterval]
    ) -> [SubtitleLine] {
        var aligned = initialAligned
        let highIndices = isHighConfidence.indices.filter { isHighConfidence[$0] }
        for i in aligned.indices {
            if !isHighConfidence[i] {
                var candStart = aligned[i].start
                var candEnd = aligned[i].end
                if i < vadFallbackCues.count, vadFallbackCues[i].originalText == aligned[i].originalText {
                    candStart = vadFallbackCues[i].start
                    candEnd = vadFallbackCues[i].end
                }
                let prevH = highIndices.last(where: { $0 < i })
                let nextH = highIndices.first(where: { $0 > i })
                let loBound = prevH.map { aligned[$0].end + 0.03 } ?? 0
                let hiBound = nextH.map { aligned[$0].start - 0.03 } ?? Double.greatestFiniteMagnitude
                candStart = max(loBound, candStart)
                candEnd = min(hiBound, max(candStart + minCueDuration, candEnd))
                aligned[i] = SubtitleLine(
                    id: aligned[i].id,
                    start: candStart,
                    end: max(candStart + minCueDuration, candEnd),
                    originalText: aligned[i].originalText,
                    translatedText: aligned[i].translatedText
                )
            } else {
                var s = aligned[i].start
                var e = aligned[i].end
                for seg in vadSegments {
                    if abs(seg.start - s) <= 0.25, seg.start < e - minCueDuration {
                        if i == 0 || seg.start >= aligned[i - 1].end + 0.02 {
                            s = seg.start
                        }
                        break
                    }
                }
                let overlappingEnds = vadSegments
                    .filter { $0.end >= s && $0.start <= e }
                    .map(\.end)
                if let maxVADEnd = overlappingEnds.max() {
                    let nextStart = (i + 1 < aligned.count) ? aligned[i + 1].start : Double.greatestFiniteMagnitude
                    if e > maxVADEnd + 0.45 {
                        e = max(s + minCueDuration, maxVADEnd + 0.15)
                    } else if maxVADEnd > e, maxVADEnd - e <= 1.5, maxVADEnd <= nextStart - 0.05 {
                        e = maxVADEnd
                    }
                }
                aligned[i] = SubtitleLine(
                    id: aligned[i].id,
                    start: s,
                    end: max(s + minCueDuration, e),
                    originalText: aligned[i].originalText,
                    translatedText: aligned[i].translatedText
                )
            }
        }
        return aligned
    }
}
