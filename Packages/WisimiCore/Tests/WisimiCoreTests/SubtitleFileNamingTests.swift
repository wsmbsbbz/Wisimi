import Testing
@testable import WisimiCore

@Suite("SubtitleFileNaming")
struct SubtitleFileNamingTests {
    @Test("Builds AI original and bilingual VTT names from audio filename")
    func buildsAINames() {
        #expect(
            SubtitleFileNaming.aiSubtitleFileName(
                forAudioFileName: "01. 導入.mp3",
                bilingual: false,
                sourceLanguage: .auto
            ) == "01. 導入.ai.ja.vtt"
        )
        #expect(
            SubtitleFileNaming.aiSubtitleFileName(
                forAudioFileName: "01. 導入.mp3",
                bilingual: false,
                sourceLanguage: .english
            ) == "01. 導入.ai.en.vtt"
        )
        #expect(
            SubtitleFileNaming.aiSubtitleFileName(
                forAudioFileName: "01. 導入.mp3",
                bilingual: true,
                sourceLanguage: .japanese
            ) == "01. 導入.ai.zh.vtt"
        )
    }

    @Test("Parses AI and bundled subtitle filenames without misclassifying audio stems")
    func parsesFileNames() {
        let aiJa = SubtitleFileNaming.parse(fileName: "track.01.ai.ja.vtt")
        #expect(aiJa == ParsedSubtitleFileName(stem: "track.01", origin: .ai, languageCode: "ja", fileExtension: "vtt"))
        #expect(aiJa?.isChinese == false)
        #expect(aiJa?.aiBadgeText == "AI 原文")

        let aiZh = SubtitleFileNaming.parse(fileName: "track.01.ai.zh.vtt")
        #expect(aiZh == ParsedSubtitleFileName(stem: "track.01", origin: .ai, languageCode: "zh", fileExtension: "vtt"))
        #expect(aiZh?.isChinese == true)
        #expect(aiZh?.aiBadgeText == "AI 双语")

        let bundled = SubtitleFileNaming.parse(fileName: "track.01.lrc")
        #expect(bundled == ParsedSubtitleFileName(stem: "track.01", origin: .bundled, languageCode: nil, fileExtension: "lrc"))
        #expect(bundled?.isChinese == false)
        #expect(bundled?.aiBadgeText == nil)

        #expect(SubtitleFileNaming.parse(fileName: "cover.jpg") == nil)
    }

    @Test("Translating an AI original VTT replaces language tag instead of stacking .ai suffixes")
    func translatesToZhWithoutStacking() {
        #expect(SubtitleFileNaming.translatedAIFileName(fromSubtitleFileName: "01. 導入.ai.ja.vtt") == "01. 導入.ai.zh.vtt")
        #expect(SubtitleFileNaming.translatedAIFileName(fromSubtitleFileName: "01. 導入.lrc") == "01. 導入.ai.zh.vtt")
    }

    @Test("Matches AI subtitles strictly by stem and bundled subtitles flexibly")
    func matchesAudio() {
        #expect(SubtitleFileNaming.matches(subtitleFileName: "01. 導入.ai.zh.vtt", audioFileName: "01. 導入.mp3"))
        #expect(!SubtitleFileNaming.matches(subtitleFileName: "01. 導入.ai.zh.vtt", audioFileName: "01. 導入 2.mp3"))
        #expect(SubtitleFileNaming.matches(subtitleFileName: "01. 導入_jp.lrc", audioFileName: "01. 導入.mp3"))
    }
}
