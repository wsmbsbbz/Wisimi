#if DEBUG
import AVFoundation
import Foundation
import WisimiCore

extension WorkAudioPlayer {
    func prepareDebugAISubtitlePreview() throws {
        try prepareDebugPlayback()
        guard let debugWorkID = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1") else {
            throw CocoaError(.coderInvalidValue)
        }
        setDebugMetadata(
            workReference: .local(debugWorkID),
            workTitle: "雨夜森林的耳语与篝火",
            circleName: "静夜工坊"
        )
        let original = [
            SubtitleLine(start: 0, end: 6, text: "今夜は静かな雨音が森を包んでいます。"),
            SubtitleLine(start: 6, end: 13, text: "深く息を吸って、ゆっくり肩の力を抜いていきましょう。")
        ]
        let ai = [
            SubtitleLine(
                start: 0, end: 6,
                originalText: "今夜は静かな雨音が森を包んでいます。",
                translatedText: "今晚，安静的雨声正轻轻包裹着整片森林。"
            ),
            SubtitleLine(
                start: 6, end: 13,
                originalText: "深く息を吸って、ゆっくり肩の力を抜いていきましょう。",
                translatedText: "深呼吸一下，慢慢放松肩膀的力气吧。"
            ),
            SubtitleLine(
                start: 13, end: 20,
                originalText: "パチパチと揺れる焚き火の音に、ただ耳を澄ませてみてください。",
                translatedText: "试着静下心来，只去聆听噼啪摇曳的篝火声。"
            ),
            SubtitleLine(
                start: 20, end: 26,
                originalText: "今日の疲れは、雨の音と一緒にそっと手放して大丈夫ですよ。",
                translatedText: "今天的疲惫，就和雨声一起轻轻放下吧，没关系的。"
            ),
            SubtitleLine(
                start: 26, end: 30,
                originalText: "おやすみなさい、どうぞ穏やかな夢を。",
                translatedText: "晚安，祝你做个温柔的好梦。"
            )
        ]
        let loaded = subtitleController.configureDebugSubtitles(
            original: original,
            ai: ai,
            preferredSource: .aiGenerated
        )
        setSubtitleState(
            lines: loaded,
            sources: subtitleController.availableSources,
            active: subtitleController.activeSource
        )
        setCurrentSubtitleIndex(1)
        setNarrationState(.enabled)
    }

    func prepareDebugNarrationPreview() throws {
        try prepareDebugPlayback()
        if ProcessInfo.processInfo.environment["WISIMI_DEBUG_NARRATION_DEMO"] == "1" {
            setDebugMetadata(workTitle: "雨夜森林的耳语与篝火", circleName: "静夜工坊")
            setSubtitleState(
                lines: [
                    SubtitleLine(start: 0, end: 6, text: "今夜は静かな雨音が森を包んでいます。"),
                    SubtitleLine(start: 6, end: 13, text: "深く息を吸って、ゆっくり肩の力を抜いていきましょう。"),
                    SubtitleLine(start: 13, end: 20, text: "パチパチと揺れる焚き火の音に、ただ耳を澄ませてみてください。"),
                    SubtitleLine(start: 20, end: 26, text: "今日の疲れは、雨の音と一緒にそっと手放して大丈夫ですよ。"),
                    SubtitleLine(start: 26, end: 30, text: "おやすみなさい、どうぞ穏やかな夢を。")
                ],
                sources: availableSubtitleSources,
                active: activeSubtitleSource
            )
            setCurrentSubtitleIndex(1)
        } else {
            setSubtitleState(
                lines: [
                    SubtitleLine(start: 0, end: 4, text: "晚安，做个好梦。"),
                    SubtitleLine(start: 4, end: 10, text: String(repeating: "这一句较长，用来检查窄屏与大字体下的完整换行，相邻字幕之间应保持清晰间距。", count: 4)),
                    SubtitleLine(start: 10, end: 20, text: String(repeating: "LongSubtitleWithoutSpaces", count: 12)),
                    SubtitleLine(start: 20, end: 28, text: "第一行：显式换行。\n第二行：完整显示。\n第三行：不覆盖下一条字幕。"),
                    SubtitleLine(start: 28, end: 30, text: "点击周边空白返回封面。")
                ],
                sources: availableSubtitleSources,
                active: activeSubtitleSource
            )
            setCurrentSubtitleIndex(0)
        }
        setNarrationState(
            ProcessInfo.processInfo.environment["WISIMI_DEBUG_NARRATION_STATE"] == "enabled"
                ? .enabled : .failed("测试状态：网络暂不可用")
        )
    }

    func prepareDebugPlayback() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("wisimi-playback-check.caf")
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 240000) else {
            throw CocoaError(.fileWriteUnknown)
        }
        buffer.frameLength = buffer.frameCapacity
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        let json = """
        [{"type":"audio","title":"晚安 · 轻声陪伴与耳边细语","hash":"debug-a","duration":30,"mediaStreamUrl":"\(url.absoluteString)"},
         {"type":"audio","title":"第二段 · 安静休息","hash":"debug-b","duration":30,"mediaStreamUrl":"\(url.absoluteString)"}]
        """
        let decodedQueue = try JSONDecoder().decode([TrackNode].self, from: Data(json.utf8))
        setDebugMetadata(queue: decodedQueue, workTitle: "播放器验证", circleName: "Wisimi")
        narrationSettings.isEnabled = false
        loadCurrent(siblings: queue, autoPlay: false)
    }

    func prepareDebugVideoPlayback() async throws {
        try prepareDebugPlayback()
        let audio = queue[0]
        let url = try await DebugVideoFixture.make()
        let json = """
        [{"type":"other","title":"视频验证 · 完整画面.MP4","hash":"debug-video","duration":8,"mediaDownloadUrl":"\(url.absoluteString)"}]
        """
        let video = try JSONDecoder().decode([TrackNode].self, from: Data(json.utf8))[0]
        setDebugMetadata(queue: [video, audio], currentIndex: 0)
        loadCurrent(siblings: queue, autoPlay: false)
    }
}
#endif
