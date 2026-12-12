import Foundation

public enum HybridSubtitleAligner {
    static let minCueDuration = SubtitleCueSegmenter.minCueDuration
    static let highConfidenceThreshold = 0.42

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

    static func flattenWordCharStream(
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

    static func denseCluster(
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

    static func lowerBound(_ sorted: [TimeInterval], target: TimeInterval) -> Int {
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

    static func upperBound(_ sorted: [TimeInterval], target: TimeInterval) -> Int {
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
