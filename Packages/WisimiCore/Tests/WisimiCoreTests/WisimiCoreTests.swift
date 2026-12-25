import AVFoundation
import CoreMedia
import Foundation
import Testing
@testable import WisimiCore

@Suite("WisimiCore")
struct WisimiCoreTests {
    private static func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisimi-core-tests-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func subtitleParserVTTAndLRC() throws {
        let header = AISubtitleVTTHeader(bilingual: true, source: .asr, languageCode: "ja", degradedCount: 1)
        let lines = [
            SubtitleLine(
                start: 1.25,
                end: 4.5,
                originalText: "おやすみなさい（小声）",
                translatedText: "晚安，做个好梦 [轻笑] ♪"
            ),
            SubtitleLine(start: 5.0, end: 8.0, originalText: "（耳かき音）", translatedText: nil)
        ]

        let rendered = VTTWriter.render(lines, header: header)
        let parsed = SubtitleParser.parseDocument(rendered)
        #expect(parsed.header == header)
        #expect(parsed.header?.badgeSummary == "AI 听译 · JA · 1 句保留原文")
        #expect(AISubtitleVTTHeader(bilingual: true, source: .translate, languageCode: "ja").badgeSummary == "AI 翻译 · JA")
        #expect(parsed.lines.count == 2)
        #expect(parsed.lines[0].isBilingual)
        #expect(parsed.lines[0].displayText(for: .originalOnly) == "おやすみなさい（小声）")
        #expect(parsed.lines[0].displayText(for: .chineseOnly) == "晚安，做个好梦 [轻笑] ♪")
        #expect(parsed.lines[0].narrationText == "晚安，做个好梦")

        let lrc = "[00:01.50]hello\n[00:03.00]next"
        let parsedLRC = SubtitleParser.parse(lrc)
        #expect(parsedLRC.count == 2)
        #expect(parsedLRC[0].end == 3.0)

        let lrcMillis = "[00:01.250]first\n[01:02.345]second\n[999999999999999999:00.00]overflow"
        let parsedLRCMillis = SubtitleParser.parse(lrcMillis)
        try #require(parsedLRCMillis.count == 2)
        #expect(abs(parsedLRCMillis[0].start - 1.25) < 0.0001)
        #expect(abs(parsedLRCMillis[0].end - 62.345) < 0.0001)
        #expect(abs(parsedLRCMillis[1].start - 62.345) < 0.0001)

        #expect(SubtitleDisplayMode.bilingual.next == .chineseOnly)
        #expect(SubtitleDisplayMode.chineseOnly.next == .originalOnly)
        #expect(SubtitleDisplayMode.originalOnly.next == .bilingual)

        #expect(SubtitleLine.cleanedForNarration("今天（轻声（笑））过得好吗") == "今天过得好吗")
        #expect(SubtitleLine.cleanedForNarration("别紧张(吐息）马上就好（小声)") == "别紧张马上就好")
        #expect(SubtitleLine.cleanedForNarration("【环境音[雨声]】欢迎回来") == "欢迎回来")
        #expect(SubtitleLine.cleanedForNarration("嗯*轻笑*这样好吗＊呼气＊") == "嗯这样好吗")
        #expect(SubtitleLine.cleanedForNarration("hello (laugh) world") == "hello world")
        #expect(SubtitleLine.cleanedForNarration("café au lait") == "café au lait")
        #expect(SubtitleLine.cleanedForNarration("hello — world") == "hello — world")
        #expect(SubtitleLine.cleanedForNarration("I love 你好") == "I love 你好")
        #expect(SubtitleLine.cleanedForNarration("（吐息）") == "")
        #expect(SubtitleLine.cleanedForNarration("…… —— 、。") == "")
        #expect(SubtitleLine.cleanedForNarration("...") == "")
        #expect(SubtitleLine.cleanedForNarration("（没闭合") == "（没闭合")
    }

    @Test func subtitleParserSRT() {
        let srt = "\u{FEFF}1\r\n00:00:01,250 --> 00:00:04,500\r\n第一行\r\n第二行\r\n\r\n2\r\n00:01:05,000 --> 00:01:08,100 X1:10\r\nおやすみなさい\r\n\r\n"
        let doc = SubtitleParser.parseDocument(srt)
        #expect(doc.header == nil)
        #expect(doc.lines.count == 2)
        #expect(doc.lines[0].start == 1.25)
        #expect(doc.lines[0].end == 4.5)
        #expect(doc.lines[0].originalText == "第一行\n第二行")
        #expect(!doc.lines[0].isBilingual)
        #expect(doc.lines[1].start == 65.0)
        #expect(doc.lines[1].end == 68.1)
        #expect(doc.lines[1].originalText == "おやすみなさい")
    }

    @Test func aiModelCatalogAndReasoningDefaults() {
        #expect(AIMultimodalAudioModelPreset.gemini38Flash.defaultReasoningEffort == "minimal")
        #expect(AIMultimodalAudioModelPreset.gemini4Hydrogen.defaultReasoningEffort == "low")
        #expect(AIMultimodalSubtitleOptions.default.resolvedReasoningEffort == "minimal")

        let flash = AIModelInfo(
            id: "google/gemini-3.8-flash",
            name: "Gemini 3.8 Flash",
            contextLength: 1_048_576,
            promptPricePerToken: 0.000000825,
            completionPricePerToken: 0.000004125,
            audioPricePerToken: 0.000000825,
            inputModalities: ["text", "audio"],
            outputModalities: ["text"]
        )
        #expect(flash.supportsAudioInput)
        #expect(flash.contextLengthText == "1M ctx")
        #expect(flash.tokenPriceHint(includingAudio: true) == "每百万 Token · 文本输入 $0.825 · 音频输入 $0.825 · 输出 $4.125")
        if case .available(let resolved) = AIModelCatalog.resolveStatus(slug: "google/gemini-3.8-flash", in: [flash]) {
            #expect(resolved.id == flash.id)
        } else {
            Issue.record("Expected .available for catalog model")
        }
        #expect(AIModelCatalog.resolveStatus(slug: "missing", in: [flash]) == .notFoundInCatalog)
    }

    @Test func sileroVADStreamingAndAcousticChunkingRegression() async throws {
        let root = try Self.makeTempDir("vad")
        defer { try? FileManager.default.removeItem(at: root) }

        let vadWithGap = [
            SpeechInterval(start: 0.5, end: 26.8),
            SpeechInterval(start: 27.6, end: 52.0)
        ]
        let valleyWindows = AcousticChunker.planWindows(vadSegments: vadWithGap, totalDuration: 55.0)
        #expect(valleyWindows.count == 2)
        #expect(abs(valleyWindows[0].endOffset - 27.2) < 0.05)
        #expect(valleyWindows[1].overlapLeadSeconds == 0)

        let overlapWindows = AcousticChunker.planWindows(
            vadSegments: [SpeechInterval(start: 0, end: 60)],
            totalDuration: 60.0
        )
        #expect(overlapWindows.count >= 2)
        #expect(abs(overlapWindows[1].overlapLeadSeconds - 2.5) < 0.01)

        // Streaming 2.0s WAV through Bundle.module weights + Accelerate SileroVADEngine (v1.7.7 CoreML regression)
        let wavURL = root.appendingPathComponent("tone.wav")
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
        let totalSamples = 32_000
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(totalSamples))!
        buffer.frameLength = AVAudioFrameCount(totalSamples)
        if let channel = buffer.int16ChannelData?[0] {
            for i in 0..<totalSamples {
                channel[i] = (i >= 8_000 && i < 24_000) ? Int16(sin(Double(i) * 0.08) * 12_000) : 0
            }
        }
        try AVAudioFile(
            forWriting: wavURL,
            settings: format.settings,
            commonFormat: .pcmFormatInt16,
            interleaved: true
        ).write(from: buffer)

        let plan = try await AcousticChunker.scanAudioWindows(from: wavURL)
        #expect(plan.totalDuration > 1.8 && plan.windows.count == 1)
        let chunk = try await AcousticChunker.encodeM4AChunk(
            from: wavURL,
            window: plan.windows[0],
            totalCount: plan.windows.count
        )
        #expect(!chunk.m4aData.isEmpty)
    }

    @Test func hybridAligner4CharWhisperAndPostProcessorRegressions() {
        let tokens = JapanesePhoneticTokenizer.tokenizeWithRanges("普通に嫉妬してた")
        let joinedRomaji = tokens.map(\.romaji).joined(separator: " ")
        #expect(joinedRomaji.contains("futsuu"))
        #expect(joinedRomaji.contains("shitto"))
        #expect(!joinedRomaji.contains("hiroshi"))

        // Regression v1.7.6 -> v1.7.7: 4-char whisper "（小声）すき" ("suki") must not snap to 2-char stray "shi" at 2.0s
        let wordTokens = [
            WordLevelSpeechToken(start: 1.00, end: 1.35, text: "ほら", romaji: "hora", hiragana: "ほら", confidence: 0.9),
            WordLevelSpeechToken(start: 2.00, end: 2.20, text: "し", romaji: "shi", hiragana: "し", confidence: 0.8),
            WordLevelSpeechToken(start: 14.20, end: 14.65, text: "しっかり", romaji: "shikkari", hiragana: "しっかり", confidence: 0.9),
            WordLevelSpeechToken(start: 14.70, end: 15.40, text: "聞いて", romaji: "kiite", hiragana: "きいて", confidence: 0.9)
        ]
        let fullVAD = [
            SpeechInterval(start: 1.00, end: 1.40),
            SpeechInterval(start: 6.80, end: 8.20),
            SpeechInterval(start: 14.15, end: 15.50)
        ]
        let cloudCues = [
            SubtitleLine(start: 1.50, end: 2.10, originalText: "ほら", translatedText: "来"),
            SubtitleLine(start: 7.40, end: 8.60, originalText: "（小声）すき", translatedText: "喜欢"),
            SubtitleLine(start: 13.40, end: 15.00, originalText: "しっかり聞いて", translatedText: "好好听着")
        ]
        let vadFallback = [
            SubtitleLine(start: 1.00, end: 1.40, originalText: "ほら", translatedText: "来"),
            SubtitleLine(start: 6.80, end: 8.20, originalText: "（小声）すき", translatedText: "喜欢"),
            SubtitleLine(start: 14.15, end: 15.50, originalText: "しっかり聞いて", translatedText: "好好听着")
        ]
        let hybrid = HybridSubtitleAligner.align(
            cues: cloudCues,
            vadFallbackCues: vadFallback,
            wordTokens: wordTokens,
            vadSegments: fullVAD,
            language: .japanese
        )
        #expect(hybrid.count == 3)
        #expect(abs(hybrid[0].start - 1.00) < 0.05)
        #expect(abs(hybrid[1].start - 6.80) < 0.05 && abs(hybrid[1].end - 8.20) < 0.05)
        #expect(abs(hybrid[2].start - 14.15) < 0.15 && abs(hybrid[2].end - 15.50) < 0.15)

        let cleaned = SubtitlePostProcessor.process([
            SubtitleLine(start: 0, end: 0.4, text: "。。。"),
            SubtitleLine(start: 1, end: 2, text: "ああああああああああああ"),
            SubtitleLine(start: 3, end: 4, text: "あ"),
            SubtitleLine(start: 3.2, end: 3.8, text: "あ"),
            SubtitleLine(start: 3.9, end: 4.3, text: "あ"),
            SubtitleLine(start: 4.5, end: 5.0, text: "あ"),
            SubtitleLine(start: 6.0, end: 7.0, text: "ねぇ"),
            SubtitleLine(start: 7.2, end: 8.2, text: "聞いて")
        ])
        #expect(cleaned.count == 1)
        #expect(cleaned[0].originalText == "ねぇ聞いて")
    }

    @Test func subtitleParserRejectsNonFiniteAndReversedTimestampsAndWriterIsSafe() {
        let malformed = """
        WEBVTT

        00:00:inf --> 00:00:02.000
        inf start

        00:00:01.000 --> 00:00:nan
        nan end

        00:00:-1.000 --> 00:00:02.000
        negative start

        00:00:1e9 --> 00:00:1e10
        scientific

        00:00:05.000 --> 00:00:02.000
        reversed

        00:ab:01.000 --> 00:00:02.000
        alpha minutes

        00:00:01.000 --> 00:00:03.500
        valid cue
        """
        let lines = SubtitleParser.parse(malformed)
        #expect(lines.count == 1)
        #expect(lines[0].originalText == "valid cue")
        #expect(lines[0].start == 1.0)
        #expect(lines[0].end == 3.5)

        let badSRT = "00:00:inf --> 00:00:02.000\nfoo\n\n[00:01.00]fallback lrc"
        let fallback = SubtitleParser.parse(badSRT)
        #expect(fallback.count == 1)
        #expect(fallback[0].originalText == "fallback lrc")

        #expect(VTTWriter.formatTimestamp(.infinity) == "00:00:00.000")
        #expect(VTTWriter.formatTimestamp(.nan) == "00:00:00.000")
        #expect(VTTWriter.formatTimestamp(-5) == "00:00:00.000")
        #expect(VTTWriter.formatTimestamp(.greatestFiniteMagnitude) != "")

        let dangerous = [
            SubtitleLine(start: .infinity, end: .nan, text: "bad"),
            SubtitleLine(start: 2.0, end: 1.0, text: "reversed"),
            SubtitleLine(start: 3.0, end: 4.0, text: "good")
        ]
        let rendered = VTTWriter.render(dangerous)
        #expect(rendered.contains("good"))
        #expect(!rendered.contains("bad"))
    }

    @Test func sileroVADReadsNonContiguousBlockBufferAndValidatesReaderCompletion() throws {
        var blockBufferOut: CMBlockBuffer?
        let status = CMBlockBufferCreateEmpty(
            allocator: kCFAllocatorDefault,
            capacity: 0,
            flags: 0,
            blockBufferOut: &blockBufferOut
        )
        #expect(status == kCMBlockBufferNoErr)
        let blockBuffer = try #require(blockBufferOut)

        let firstSamples: [Float] = [0.25, -0.5]
        let secondSamples: [Float] = [0.75, -1.0, 0.5]
        for chunk in [firstSamples, secondSamples] {
            let byteCount = chunk.count * MemoryLayout<Float>.size
            let mem = try #require(malloc(byteCount))
            chunk.withUnsafeBytes { raw in
                if let src = raw.baseAddress { mem.copyMemory(from: src, byteCount: byteCount) }
            }
            let appendStatus = CMBlockBufferAppendMemoryBlock(
                blockBuffer,
                memoryBlock: mem,
                length: byteCount,
                blockAllocator: kCFAllocatorMalloc,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: byteCount,
                flags: 0
            )
            #expect(appendStatus == kCMBlockBufferNoErr)
        }

        var lengthAtOffset = 0
        var totalLength = 0
        var ptr: UnsafeMutablePointer<Int8>?
        let probe = CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalLength,
            dataPointerOut: &ptr
        )
        #expect(probe == kCMBlockBufferNoErr)
        #expect(lengthAtOffset < totalLength)

        var scratch: [Float] = []
        let extracted: [Float]? = SileroVADEngine.withFloatSamples(from: blockBuffer, scratch: &scratch) { base, count in
            Array(UnsafeBufferPointer(start: base, count: count))
        }
        #expect(extracted == firstSamples + secondSamples)

        try PCMReaderBox.validateReaderCompletion(isCancelled: false, status: .completed)
        #expect(throws: CancellationError.self) {
            try PCMReaderBox.validateReaderCompletion(isCancelled: true, status: .reading)
        }
        #expect(throws: CancellationError.self) {
            try PCMReaderBox.validateReaderCompletion(isCancelled: false, status: .cancelled)
        }
        #expect(throws: AISubtitleError.audioExtractionFailed) {
            try PCMReaderBox.validateReaderCompletion(isCancelled: false, status: .failed)
        }
        #expect(throws: AISubtitleError.audioExtractionFailed) {
            try PCMReaderBox.validateReaderCompletion(isCancelled: false, status: .reading)
        }
    }
}
