import Foundation

public enum HybridSubtitleAligner {
    private static let minCueDuration = SubtitleCueSegmenter.minCueDuration
    private static let highConfidenceThreshold = 0.42

    /// Monotonic block DP aligning one chunk's cues to Silero VAD speech intervals without collapsing cue durations.
    public static func dpVADAlignChunk(
        _ cues: [SubtitleLine],
        vadIntervals: [SpeechInterval],
        chunkOffset: TimeInterval
    ) -> [SubtitleLine] {
        guard !cues.isEmpty, !vadIntervals.isEmpty else { return cues }

        let rawVADs = vadIntervals.map {
            SpeechInterval(start: chunkOffset + $0.start, end: chunkOffset + $0.end)
        }
        var vadBlocks: [SpeechInterval] = []
        for seg in rawVADs {
            if let last = vadBlocks.last, seg.start - last.end < 0.30 {
                vadBlocks[vadBlocks.count - 1] = SpeechInterval(start: last.start, end: max(last.end, seg.end))
            } else {
                vadBlocks.append(seg)
            }
        }

        var cueBlocks: [[Int]] = []
        for idx in cues.indices {
            if let lastBlock = cueBlocks.last,
               let lastIdx = lastBlock.last,
               cues[idx].start - cues[lastIdx].end < 0.35 {
                cueBlocks[cueBlocks.count - 1].append(idx)
            } else {
                cueBlocks.append([idx])
            }
        }

        let n = cueBlocks.count
        let m = vadBlocks.count
        let inf = 1e9
        var dp = Array(repeating: Array(repeating: inf, count: m + 1), count: n + 1)
        var back: [[(pi: Int, pj: Int, span: (Int, Int)?)?]] = Array(
            repeating: Array(repeating: nil, count: m + 1),
            count: n + 1
        )
        dp[0][0] = 0

        for i in 0...n {
            for j in 0...m {
                let cur = dp[i][j]
                if cur >= inf { continue }
                if j < m, cur + 0.4 < dp[i][j + 1] {
                    dp[i][j + 1] = cur + 0.4
                    back[i][j + 1] = (i, j, nil)
                }
                if i < n {
                    let cb = cueBlocks[i]
                    let cbDur = cues[cb[cb.count - 1]].end - cues[cb[0]].start
                    let penalty = 3.5 + 0.3 * max(0, cbDur)
                    if cur + penalty < dp[i + 1][j] {
                        dp[i + 1][j] = cur + penalty
                        back[i + 1][j] = (i, j, nil)
                    }
                }
                if i < n, j < m {
                    let cb = cueBlocks[i]
                    let ls = cues[cb[0]].start
                    let le = cues[cb[cb.count - 1]].end
                    let ldur = max(0.2, le - ls)
                    let maxK = min(6, m - j)
                    for k in 0..<maxK {
                        let vs = vadBlocks[j].start
                        let ve = vadBlocks[j + k].end
                        if abs(vs - ls) > 5.0, abs(ve - le) > 5.0 { continue }
                        let vdur = max(0.2, ve - vs)
                        let shift = abs(vs - ls) + abs(ve - le)
                        let durDiff = abs(vdur - ldur)
                        let cost = 0.7 * shift + 0.8 * durDiff + 0.15 * Double(k)
                        if cur + cost < dp[i + 1][j + k + 1] {
                            dp[i + 1][j + k + 1] = cur + cost
                            back[i + 1][j + k + 1] = (i, j, (j, j + k))
                        }
                    }
                }
            }
        }

        var matches: [Int: SpeechInterval] = [:]
        var ci = n
        var cj = m
        while ci > 0 || cj > 0 {
            guard let step = back[ci][cj] else { break }
            if let span = step.span {
                matches[step.pi] = SpeechInterval(
                    start: vadBlocks[span.0].start,
                    end: vadBlocks[span.1].end
                )
            }
            ci = step.pi
            cj = step.pj
        }

        var warped = cues
        for (blockIdx, cb) in cueBlocks.enumerated() {
            guard let target = matches[blockIdx] else { continue }
            let ls = cues[cb[0]].start
            let le = cues[cb[cb.count - 1]].end
            let lspan = max(0.1, le - ls)
            let vspan = max(minCueDuration, target.end - target.start)
            for idx in cb {
                let orig = cues[idx]
                let origDur = max(minCueDuration, orig.end - orig.start)
                let relS = (orig.start - ls) / lspan
                let relE = (orig.end - ls) / lspan
                var ns = target.start + relS * vspan
                var ne = target.start + relE * vspan

                for r in rawVADs {
                    if abs(r.start - ns) <= 0.35, (ne - r.start) >= max(minCueDuration, 0.55 * origDur) {
                        ns = r.start
                        break
                    }
                }
                for r in rawVADs {
                    if abs(r.end - ne) <= 0.35, (r.end - ns) >= max(minCueDuration, 0.55 * origDur) {
                        ne = r.end
                        break
                    }
                }
                warped[idx] = SubtitleLine(
                    id: orig.id,
                    start: ns,
                    end: max(ns + minCueDuration, ne),
                    originalText: orig.originalText,
                    translatedText: orig.translatedText
                )
            }
        }

        return enforceMonotonic(warped)
    }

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
        guard !wordTokens.isEmpty else {
            let fallback = vadFallbackCues.count == cues.count ? vadFallbackCues : cues
            return enforceMonotonic(fallback)
        }

        let stream = flattenWordCharStream(wordTokens)
        guard !stream.chars.isEmpty else {
            let fallback = vadFallbackCues.count == cues.count ? vadFallbackCues : cues
            return enforceMonotonic(fallback)
        }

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

        let n = qChars.count
        let m = stream.chars.count
        guard n > 0 else {
            let fallback = vadFallbackCues.count == cues.count ? vadFallbackCues : cues
            return enforceMonotonic(fallback)
        }

        let rChars = stream.chars
        let rTimes = stream.times
        let rStarts = rTimes.map(\.start)

        var qBands: [(lo: Int, hi: Int)] = []
        qBands.reserveCapacity(n)
        for i in 0..<n {
            let ci = qCueIndex[i]
            let cue = cues[ci]
            let span = cueSpans[ci]
            let frac = Double(i - span.start) / Double(max(1, span.end - span.start))
            let estT = cue.start + frac * max(0.1, cue.end - cue.start)
            let lo = max(0, lowerBound(rStarts, target: estT - timeBandSeconds) - 5)
            let hi = min(m, upperBound(rStarts, target: estT + timeBandSeconds) + 5)
            qBands.append((lo, max(lo, hi)))
        }

        let skipR = -0.05
        let skipQ = -0.60
        let matchScore = 2.0
        let mismatchScore = -1.0

        var prevScores = [Int: Double]()
        for j in qBands[0].lo...qBands[0].hi {
            prevScores[j] = 0
        }

        var backRows: [[Int: UInt8]] = []
        backRows.reserveCapacity(n)

        for i in 0..<n {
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

        var j = prevScores.max(by: { $0.value < $1.value })?.key ?? 0
        var matchedRForQ = Array<Int?>(repeating: nil, count: n)

        for i in stride(from: n - 1, through: 0, by: -1) {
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

        var aligned = cues
        var isHighConfidence = Array(repeating: false, count: cues.count)

        for (ci, cue) in cues.enumerated() {
            let span = cueSpans[ci]
            let qLen = span.end - span.start
            guard qLen > 0 else { continue }

            let rawMatchedQ = (span.start..<span.end).filter { matchedRForQ[$0] != nil }
            let clusteredQ: [Int]
            if rawMatchedQ.count >= 2 {
                let rawR = rawMatchedQ.compactMap { matchedRForQ[$0] }
                let clusteredR = denseCluster(rawR, rTimes: rTimes, maxGap: 1.2)
                if let rMin = clusteredR.first, let rMax = clusteredR.last {
                    clusteredQ = rawMatchedQ.filter {
                        guard let rIdx = matchedRForQ[$0] else { return false }
                        return rIdx >= rMin && rIdx <= rMax
                    }
                } else {
                    clusteredQ = rawMatchedQ
                }
            } else {
                clusteredQ = rawMatchedQ
            }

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

        return enforceMonotonic(aligned)
    }

    public static func enforceMonotonic(_ lines: [SubtitleLine]) -> [SubtitleLine] {
        guard !lines.isEmpty else { return [] }
        var out = lines
        for i in out.indices {
            var s = max(0, out[i].start)
            if i > 0, s < out[i - 1].start + 0.05 {
                s = out[i - 1].start + 0.05
            }
            if i > 0, out[i - 1].end > s {
                let prev = out[i - 1]
                out[i - 1] = SubtitleLine(
                    id: prev.id,
                    start: prev.start,
                    end: max(prev.start + minCueDuration, s),
                    originalText: prev.originalText,
                    translatedText: prev.translatedText
                )
            }
            let cur = out[i]
            out[i] = SubtitleLine(
                id: cur.id,
                start: s,
                end: max(s + minCueDuration, cur.end),
                originalText: cur.originalText,
                translatedText: cur.translatedText
            )
        }
        return out
    }

    private static func flattenWordCharStream(
        _ tokens: [WordLevelSpeechToken]
    ) -> (chars: [Character], times: [(start: TimeInterval, end: TimeInterval)]) {
        var chars: [Character] = []
        var times: [(start: TimeInterval, end: TimeInterval)] = []
        for token in tokens {
            let clean = token.romaji.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
            guard !clean.isEmpty else { continue }
            let ts = max(0, token.start)
            let te = max(ts + 0.02, token.end)
            let count = clean.count
            let step = (te - ts) / Double(count)
            for (idx, ch) in clean.enumerated() {
                chars.append(ch)
                times.append((ts + Double(idx) * step, ts + Double(idx + 1) * step))
            }
        }
        return (chars, times)
    }

    private static func denseCluster(
        _ indices: [Int],
        rTimes: [(start: TimeInterval, end: TimeInterval)],
        maxGap: TimeInterval
    ) -> [Int] {
        guard indices.count > 2 else { return indices }
        var clusters: [[Int]] = [[indices[0]]]
        for idx in indices.dropFirst() {
            if let prevIdx = clusters[clusters.count - 1].last {
                let gap = rTimes[idx].start - rTimes[prevIdx].end
                if gap <= maxGap {
                    clusters[clusters.count - 1].append(idx)
                } else {
                    clusters.append([idx])
                }
            }
        }
        return clusters.max(by: { $0.count < $1.count }) ?? indices
    }

    private static func lowerBound(_ sorted: [TimeInterval], target: TimeInterval) -> Int {
        var lo = 0
        var hi = sorted.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if sorted[mid] < target {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    private static func upperBound(_ sorted: [TimeInterval], target: TimeInterval) -> Int {
        var lo = 0
        var hi = sorted.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if sorted[mid] <= target {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }
}
