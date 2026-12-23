#if DEBUG
import AVFoundation
import Foundation
import WisimiCore

extension WorkAudioPlayer {
    func prepareDebugAISubtitlePreview() throws {
        try prepareDebugPlayback()
        loadTask?.cancel()
        loadTask = nil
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
                start: 0, end: 1.8,
                originalText: "今夜は静かな雨音が森を包んでいます。",
                translatedText: "今晚，安静的雨声正轻轻包裹着整片森林。"
            ),
            SubtitleLine(
                start: 1.8, end: 3.6,
                originalText: "深く息を吸って、ゆっくり肩の力を抜いていきましょう。",
                translatedText: "深呼吸一下，慢慢放松肩膀的力气吧。"
            ),
            SubtitleLine(
                start: 3.6, end: 5.5,
                originalText: "パチパチと揺れる焚き火の音に、ただ耳を澄ませてみてください。",
                translatedText: "试着静下心来，只去聆听噼啪摇曳的篝火声。"
            ),
            SubtitleLine(
                start: 5.5, end: 7.4,
                originalText: "今日の疲れは、雨の音と一緒にそっと手放して大丈夫ですよ。",
                translatedText: "今天的疲惫，就和雨声一起轻轻放下吧，没关系的。"
            ),
            SubtitleLine(
                start: 7.4, end: 9.2,
                originalText: "濡れた葉っぱの上を伝う雫が、小さく光を弾いています。",
                translatedText: "沿着湿润叶片滑落的水滴，正映出微弱的光芒。"
            ),
            SubtitleLine(
                start: 9.2, end: 11.1,
                originalText: "遠くのフクロウも、そろそろ眠りにつく時間ですね。",
                translatedText: "远处的猫头鹰，也差不多到该入睡的时间了呢。"
            ),
            SubtitleLine(
                start: 11.1, end: 13.0,
                originalText: "温かい毛布を肩まで掛けて、少しずつ目を閉じてください。",
                translatedText: "把温暖的毯子拉到肩头，一点一点地闭上眼睛吧。"
            ),
            SubtitleLine(
                start: 13.0, end: 14.9,
                originalText: "私の声に合わせて、ゆっくり息を吐き出してみましょう。",
                translatedText: "配合着我的声音，试着慢慢把气息呼出来吧。"
            ),
            SubtitleLine(
                start: 14.9, end: 16.8,
                originalText: "ほら、胸の奥がじんわりと温かくなってきましたか？",
                translatedText: "你看，胸口深处是不是渐渐变得暖洋洋的了呢？"
            ),
            SubtitleLine(
                start: 16.8, end: 18.7,
                originalText: "明日の予定のことは、今夜はもう思い出さなくていいんですよ。",
                translatedText: "明天的安排之类的事，今晚已经不用再去想了哦。"
            ),
            SubtitleLine(
                start: 18.7, end: 20.6,
                originalText: "この小さな部屋だけは、いつだってあなただけの安心できる場所です。",
                translatedText: "只有这间小小的屋子，永远是专属于你的安心港湾。"
            ),
            SubtitleLine(
                start: 20.6, end: 22.5,
                originalText: "雨脚がさらに柔らかくなって、夜風がそっとカーテンを揺らします。",
                translatedText: "雨势变得更加柔和，夜风轻轻吹动着窗帘。"
            ),
            SubtitleLine(
                start: 22.5, end: 24.4,
                originalText: "まぶたが重くなってきたら、そのまま夢の世界へ委ねてしまいましょう。",
                translatedText: "如果眼皮已经沉重起来，就这样顺势沉入梦乡吧。"
            ),
            SubtitleLine(
                start: 24.4, end: 26.3,
                originalText: "朝が来るまで、ずっとそばで静かに見守っていますからね。",
                translatedText: "直到清晨来临为止，我都会一直在你身边静静守候。"
            ),
            SubtitleLine(
                start: 26.3, end: 28.2,
                originalText: "今日も一日、本当によく頑張りました。",
                translatedText: "今天一整天，你真的已经非常努力了。"
            ),
            SubtitleLine(
                start: 28.2, end: 30,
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

    func prepareDebugIncrementalAISubtitlePreview() throws {
        try prepareDebugAISubtitlePreview()
        guard let localWorkID = workReference?.localID, let track = currentTrack else { return }
        let previewLines = Array(subtitles.prefix(5))
        let jobID = UUID()
        let key = AISubtitleKey.trackKey(for: track)
        let job = AISubtitleJob(
            id: jobID,
            localWorkID: localWorkID,
            workTitle: workTitle,
            trackID: track.id,
            trackKey: key,
            trackTitle: track.title,
            audioURLString: track.playbackURL?.absoluteString ?? "",
            existingSubtitleURLString: nil,
            duration: 180,
            mode: .transcribeAudio,
            sourceLanguage: .japanese,
            translateToChinese: true,
            asrEngine: .cloudAI,
            translationEngine: .cloudAI,
            status: .transcribing,
            progress: 0.35,
            stageDetail: "已完成 3/10 片 · 已出 5 条",
            errorMessage: nil,
            degradedCueCount: 0,
            hasIntermediateTranscript: false,
            createdAt: Date()
        )
        let snapshot = AISubtitlePreviewSnapshot(
            jobID: jobID,
            localWorkID: localWorkID,
            trackKey: key,
            trackID: track.id,
            trackTitle: track.title,
            kind: .prefixTranscription,
            expectsChineseTranslation: true,
            lines: previewLines,
            generatedThrough: 84,
            completedUnits: 3,
            totalUnits: 10,
            sequence: 1
        )
        AISubtitleStore.shared.jobs = [job]
        let loaded = subtitleController.applyIncrementalPreview(snapshot)
        setSubtitleState(
            lines: loaded.lines,
            sources: subtitleController.availableSources,
            active: subtitleController.activeSource,
            preview: subtitleController.previewSnapshot
        )
        updatePlaybackProgress(position: 2.5, duration: 180)
        setCurrentSubtitleIndex(1)
    }

    func prepareDebugNarrationPreview() throws {
        try prepareDebugPlayback()
        loadTask?.cancel()
        loadTask = nil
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
