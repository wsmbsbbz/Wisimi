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
}
