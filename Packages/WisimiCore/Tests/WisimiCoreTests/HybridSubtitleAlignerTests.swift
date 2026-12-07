import Foundation
import Testing
@testable import WisimiCore

@Suite("HybridSubtitleAligner")
struct HybridSubtitleAlignerTests {
    @Test
    func dpVADAlignWarpsCuesAndEnforcesMonotonic() {
        let cues = [
            SubtitleLine(start: 1.0, end: 3.0, text: "最初のセリフ"),
            SubtitleLine(start: 3.1, end: 4.5, text: "続くセリフ"),
            SubtitleLine(start: 8.0, end: 10.0, text: "離れたセリフ")
        ]
        let vads = [
            SpeechInterval(start: 1.4, end: 3.2),
            SpeechInterval(start: 3.3, end: 4.9),
            SpeechInterval(start: 8.2, end: 10.4)
        ]

        let aligned = HybridSubtitleAligner.dpVADAlignChunk(cues, vadIntervals: vads, chunkOffset: 0)
        #expect(aligned.count == 3)
        #expect(abs(aligned[0].start - 1.4) < 0.05)
        #expect(aligned[0].end <= aligned[1].start)
        #expect(aligned[1].end <= aligned[2].start)

        // Empty inputs return untouched
        #expect(HybridSubtitleAligner.dpVADAlignChunk([], vadIntervals: vads, chunkOffset: 0).isEmpty)
        #expect(HybridSubtitleAligner.dpVADAlignChunk(cues, vadIntervals: [], chunkOffset: 0).count == 3)
    }

    @Test
    func alignHandlesEmptyWordTokensLowConfidenceGapsAndEdgeRefinement() {
        let cues = [
            SubtitleLine(start: 0.5, end: 2.5, text: "ゆっくりおやすみ"),
            SubtitleLine(start: 3.0, end: 4.0, text: "（吐息）ふぅ"),
            SubtitleLine(start: 5.0, end: 7.5, text: "また明日ね")
        ]
        let vadFallback = [
            SubtitleLine(start: 0.6, end: 2.4, text: "ゆっくりおやすみ"),
            SubtitleLine(start: 3.1, end: 3.9, text: "（吐息）ふぅ"),
            SubtitleLine(start: 5.2, end: 7.4, text: "また明日ね")
        ]

        // No word tokens -> uses monotonic fallback
        let fallbackResult = HybridSubtitleAligner.align(
            cues: cues,
            vadFallbackCues: vadFallback,
            wordTokens: [],
            vadSegments: [],
            language: .japanese
        )
        #expect(fallbackResult.count == 3)
        #expect(abs(fallbackResult[0].start - 0.6) < 0.01)

        // Word tokens matching first and third cue, leaving middle whisper cue low confidence bounded between high-conf neighbors
        let tokens = [
            WordLevelSpeechToken(start: 0.8, end: 1.4, text: "ゆっくり", romaji: "yukkuri", hiragana: "ゆっくり", confidence: 0.95),
            WordLevelSpeechToken(start: 1.45, end: 2.3, text: "おやすみ", romaji: "oyasumi", hiragana: "おやすみ", confidence: 0.95),
            WordLevelSpeechToken(start: 5.1, end: 5.8, text: "また", romaji: "mata", hiragana: "また", confidence: 0.95),
            WordLevelSpeechToken(start: 5.85, end: 7.0, text: "明日ね", romaji: "ashitane", hiragana: "あしたね", confidence: 0.95)
        ]
        let vads = [
            SpeechInterval(start: 0.75, end: 2.5),
            SpeechInterval(start: 5.05, end: 7.2)
        ]

        let aligned = HybridSubtitleAligner.align(
            cues: cues,
            vadFallbackCues: vadFallback,
            wordTokens: tokens,
            vadSegments: vads,
            language: .japanese
        )
        #expect(aligned.count == 3)
        #expect(aligned[0].start >= 0.7)
        #expect(aligned[0].end <= aligned[1].start)
        #expect(aligned[1].end <= aligned[2].start)
        #expect(aligned[2].end >= 7.0)

        // Monotonic enforcement test on overlapping input
        let overlapping = [
            SubtitleLine(start: -1.0, end: 4.0, text: "A"),
            SubtitleLine(start: 2.0, end: 2.05, text: "B")
        ]
        let mono = HybridSubtitleAligner.enforceMonotonic(overlapping)
        #expect(mono[0].start == 0)
        #expect(mono[0].end <= mono[1].start)
        #expect(mono[1].end >= mono[1].start + SubtitleCueSegmenter.minCueDuration)
        #expect(HybridSubtitleAligner.enforceMonotonic([]).isEmpty)
    }

    @Test
    func randomizedMonotonicAndDPAlignmentInvariants() {
        var prng = DeterministicPRNG(seed: 0xA119_AE70_0005)
        let samples = ["ゆっくりおやすみ", "（吐息）ふぅ", "静かな夜だね", "耳元でささやくよ", "Good night"]

        for _ in 0..<25 {
            let cueCount = prng.nextInt(in: 1...12)
            var overlappingCues: [SubtitleLine] = []
            var monotonicCursor = 0.0
            var sortedCues: [SubtitleLine] = []
            var fallbackCues: [SubtitleLine] = []

            for idx in 0..<cueCount {
                let rawStart = prng.nextDouble(in: -2...30)
                let rawEnd = rawStart + prng.nextDouble(in: -0.5...4.0)
                let text = samples[idx % samples.count]
                overlappingCues.append(SubtitleLine(start: rawStart, end: rawEnd, text: text))

                let start = monotonicCursor + prng.nextDouble(in: 0.1...1.5)
                let end = start + prng.nextDouble(in: 0.4...3.5)
                sortedCues.append(SubtitleLine(start: start, end: end, text: text))
                fallbackCues.append(
                    SubtitleLine(
                        start: start + prng.nextDouble(in: 0...0.2),
                        end: end + prng.nextDouble(in: 0...0.2),
                        text: text
                    )
                )
                monotonicCursor = end
            }

            let mono = HybridSubtitleAligner.enforceMonotonic(overlappingCues)
            #expect(mono.count == overlappingCues.count)
            for idx in mono.indices {
                #expect(mono[idx].start >= 0)
                #expect(mono[idx].end >= mono[idx].start + SubtitleCueSegmenter.minCueDuration - 1e-6)
                if idx + 1 < mono.count {
                    #expect(mono[idx].start + 0.05 <= mono[idx + 1].start + 1e-6)
                    if mono[idx + 1].start - mono[idx].start >= SubtitleCueSegmenter.minCueDuration - 1e-6 {
                        #expect(mono[idx].end <= mono[idx + 1].start + 1e-6)
                    }
                }
            }

            var vadCursor = 0.0
            var vads: [SpeechInterval] = []
            var tokens: [WordLevelSpeechToken] = []
            for _ in 0..<prng.nextInt(in: 0...8) {
                let vadStart = vadCursor + prng.nextDouble(in: 0.1...2.0)
                let vadEnd = vadStart + prng.nextDouble(in: 0.3...3.0)
                vads.append(SpeechInterval(start: vadStart, end: vadEnd))
                tokens.append(
                    WordLevelSpeechToken(
                        start: vadStart,
                        end: min(vadEnd, vadStart + 0.5),
                        text: samples[prng.nextInt(in: 0...(samples.count - 1))],
                        romaji: "token",
                        hiragana: "とーくん",
                        confidence: prng.nextDouble(in: 0.4...0.99)
                    )
                )
                vadCursor = vadEnd
            }

            let dpAligned = HybridSubtitleAligner.dpVADAlignChunk(sortedCues, vadIntervals: vads, chunkOffset: 0)
            #expect(dpAligned.count == sortedCues.count)
            for idx in dpAligned.indices {
                #expect(dpAligned[idx].start >= 0 && dpAligned[idx].end >= dpAligned[idx].start)
                if idx + 1 < dpAligned.count {
                    #expect(dpAligned[idx].end <= dpAligned[idx + 1].start + 1e-6)
                }
            }

            let hybrid = HybridSubtitleAligner.align(
                cues: sortedCues,
                vadFallbackCues: fallbackCues,
                wordTokens: tokens,
                vadSegments: vads,
                language: .japanese
            )
            #expect(hybrid.count == sortedCues.count)
            for idx in hybrid.indices {
                #expect(hybrid[idx].start >= 0 && hybrid[idx].end >= hybrid[idx].start)
                if idx + 1 < hybrid.count {
                    #expect(hybrid[idx].end <= hybrid[idx + 1].start + 1e-6)
                }
            }
        }
    }
}
