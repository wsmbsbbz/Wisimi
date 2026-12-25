import Foundation
import Testing
@testable import WisimiCore

@Suite("SubtitleCueSegmenter")
struct SubtitleCueSegmenterTests {
    @Test
    func deduplicateOverlapKeepsLongerAndInteriorCues() {
        let prev = [
            SubtitleLine(start: 1.0, end: 3.0, text: "今夜はゆっくりおやすみ。"),
            SubtitleLine(start: 28.5, end: 30.0, text: "そっと耳元")
        ]
        let incoming = [
            SubtitleLine(start: 28.6, end: 31.2, text: "そっと耳元でささやきますね。"),
            SubtitleLine(start: 31.5, end: 34.0, text: "次のセリフです。")
        ]

        let resumed = SubtitleCueSegmenter.deduplicateOverlap(
            previous: prev, incoming: [prev[1], incoming[1]], boundaryTime: 29.5,
            overlapSeconds: 2.0, preservedCount: prev.count
        )
        #expect(resumed == prev + [incoming[1]])

        let merged = SubtitleCueSegmenter.deduplicateOverlap(
            previous: prev,
            incoming: incoming,
            boundaryTime: 29.5,
            overlapSeconds: 2.0
        )
        #expect(merged.count == 3)
        #expect(merged[1].originalText == "そっと耳元でささやきますね。")
        #expect(merged[2].originalText == "次のセリフです。")

        let equalPrev = [SubtitleLine(start: 28.0, end: 29.8, text: "同じセリフを話しています")]
        let equalInc = [SubtitleLine(start: 28.2, end: 30.0, text: "同じセリフを話しています")]
        let dedupedEqual = SubtitleCueSegmenter.deduplicateOverlap(
            previous: equalPrev,
            incoming: equalInc,
            boundaryTime: 29.0,
            overlapSeconds: 2.0
        )
        #expect(dedupedEqual.count == 1)

        #expect(
            SubtitleCueSegmenter.deduplicateOverlap(
                previous: prev,
                incoming: incoming,
                boundaryTime: 29.5,
                overlapSeconds: 0
            ).count == 4
        )
    }

    @Test
    func splitLongCuesWithAcousticAnchorsAndBilingualClauses() {
        let longOrig = "今日は本当に静かな夜ですね、温かいお茶でも飲みながら、ゆっくり深呼吸をしてみてください。それから眠りましょう。"
        let longZh = "今天真是安静的夜晚啊，一边喝点热茶，试着慢慢深呼吸一下吧。然后再好好睡一觉。"
        let shortOrig = "短い一言。"

        let wordTokens = [
            WordLevelSpeechToken(start: 0.2, end: 2.4, text: "今日", romaji: "kyou", hiragana: "きょう", confidence: 0.9),
            WordLevelSpeechToken(start: 2.8, end: 5.0, text: "お茶", romaji: "ocha", hiragana: "おちゃ", confidence: 0.9),
            WordLevelSpeechToken(start: 5.4, end: 8.5, text: "深呼吸", romaji: "shinkokyuu", hiragana: "しんこきゅう", confidence: 0.9),
            WordLevelSpeechToken(start: 9.0, end: 11.5, text: "眠り", romaji: "nemuri", hiragana: "ねむり", confidence: 0.9)
        ]
        let vadSegments = [
            SpeechInterval(start: 0.2, end: 2.6),
            SpeechInterval(start: 2.8, end: 5.2),
            SpeechInterval(start: 5.4, end: 8.6),
            SpeechInterval(start: 9.0, end: 11.8)
        ]

        let cues = [
            SubtitleLine(start: 0.0, end: 12.0, originalText: longOrig, translatedText: longZh),
            SubtitleLine(start: 12.5, end: 14.0, text: shortOrig),
            SubtitleLine(start: 15.0, end: 24.0, originalText: "Hello world, this is a very long English narration sentence. Let us breathe softly together, and rest well tonight.", translatedText: nil),
            SubtitleLine(start: 25.0, end: 26.0, text: "   ")
        ]

        let split = SubtitleCueSegmenter.splitLongCues(
            cues,
            wordTokens: wordTokens,
            vadSegments: vadSegments
        )

        #expect(split.count > 3)
        #expect(split.allSatisfy { !$0.originalText.trimmingCharacters(in: .whitespaces).isEmpty })
        for idx in 1..<split.count {
            #expect(split[idx].start >= split[idx - 1].start)
        }
        #expect(split.contains { $0.originalText == shortOrig })
    }

    @Test
    func splitLongCuesShortDurationDoesNotOverlapNextCue() {
        let cues = [
            SubtitleLine(
                start: 0.0,
                end: 0.4,
                text: "今日は本当に静かな夜ですね、温かいお茶でも飲みながら、ゆっくり深呼吸しましょう。"
            ),
            SubtitleLine(start: 0.4, end: 2.0, text: "次のセリフ。")
        ]
        let split = SubtitleCueSegmenter.splitLongCues(cues)
        #expect(split.count >= 2)
        for idx in 1..<split.count {
            #expect(split[idx].start >= split[idx - 1].end - 1e-6)
        }
        #expect(split.last?.start == 0.4)
        #expect(split.last?.end == 2.0)
    }

    @Test
    func textSimilarityCoversExactEmptyAndBigrams() {
        #expect(SubtitleCueSegmenter.textSimilarity("", "abc") == 0)
        #expect(SubtitleCueSegmenter.textSimilarity("今夜はおやすみ！", "今夜はおやすみ") == 1.0)
        #expect(SubtitleCueSegmenter.textSimilarity("あ", "あ") == 1.0)
        #expect(SubtitleCueSegmenter.textSimilarity("あ", "い") == 0.0)
        #expect(SubtitleCueSegmenter.textSimilarity("ゆっくり休んでね", "ゆっくり休もう") > 0.3)
    }

    @Test
    func randomizedCueSplittingAndSimilarityInvariants() {
        var prng = DeterministicPRNG(seed: 0xC0E5_E6AE_0006)
        let phrases = [
            "今夜はゆっくり休んでくださいね。",
            "温かいお茶を飲みながら深呼吸しましょう、大丈夫ですよ。",
            "耳元でそっとささやきます。",
            "Tonight we rest quietly together, listening to soft rain."
        ]

        for _ in 0..<25 {
            var cursor = 0.0
            var cues: [SubtitleLine] = []
            for _ in 0..<prng.nextInt(in: 1...6) {
                let start = cursor + prng.nextDouble(in: 0.1...1.5)
                let end = start + prng.nextDouble(in: 1.5...12.0)
                let text = Array(repeating: phrases[prng.nextInt(in: 0...(phrases.count - 1))], count: prng.nextInt(in: 1...3)).joined()
                let translated = prng.nextBool() ? "今晚请好好休息，慢慢深呼吸。" : nil
                cues.append(SubtitleLine(start: start, end: end, originalText: text, translatedText: translated))
                cursor = end
            }

            let split = SubtitleCueSegmenter.splitLongCues(cues)
            #expect(split.count >= cues.count)
            for idx in split.indices {
                #expect(!split[idx].originalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                #expect(split[idx].start >= 0 && split[idx].end > split[idx].start)
                if idx > 0 {
                    #expect(split[idx].start >= split[idx - 1].start - 1e-6)
                }
            }

            let boundary = cursor * 0.5
            let previous = Array(split.prefix(split.count / 2 + 1))
            let incoming = Array(split.dropFirst(max(0, split.count / 2 - 1)))
            let merged = SubtitleCueSegmenter.deduplicateOverlap(
                previous: previous,
                incoming: incoming,
                boundaryTime: boundary,
                overlapSeconds: prng.nextDouble(in: 0...4)
            )
            #expect(merged.count <= previous.count + incoming.count)

            let first = phrases[prng.nextInt(in: 0...(phrases.count - 1))]
            let second = phrases[prng.nextInt(in: 0...(phrases.count - 1))]
            let simAB = SubtitleCueSegmenter.textSimilarity(first, second)
            let simBA = SubtitleCueSegmenter.textSimilarity(second, first)
            #expect(simAB >= 0 && simAB <= 1)
            #expect(abs(simAB - simBA) < 1e-9)
            #expect(abs(SubtitleCueSegmenter.textSimilarity(first, first) - 1.0) < 1e-9)
        }
    }
}
