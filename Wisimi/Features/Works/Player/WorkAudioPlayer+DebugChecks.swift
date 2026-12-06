#if DEBUG
import AVFoundation
import Foundation
import WisimiCore
#if os(iOS)
import MediaPlayer
#endif

extension WorkAudioPlayer {
    func runLocalMediaChecks(mp3: URL) async throws {
        let files = FileManager.default
        let movie = try await DebugVideoFixture.make()
        let root = movie.deletingLastPathComponent()
        let input = root.appendingPathComponent("无元信息作品/音轨", isDirectory: true)
        let library = LocalWorkLibrary(directory: root.appendingPathComponent("Library"), requiresSecurityScope: false)
        let testSource = WorkSource(client: source.client, library: library)
        let saved = UserDefaults.standard.data(forKey: PlaybackSnapshot.storageKey)
        let settingsSuite = "Wisimi.local-check.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: settingsSuite)!
        let settings = AINarrationSettings(defaults: defaults)
        let text = "本地旁白自检 \(UUID().uuidString)"
        let cache = TTSCache.url(for: settings.synthesisRequest(text: text))
        defer {
            UserDefaults.standard.set(saved, forKey: PlaybackSnapshot.storageKey)
            defaults.removePersistentDomain(forName: settingsSuite)
            try? files.removeItem(at: cache)
            try? files.removeItem(at: root)
        }
        UserDefaults.standard.removeObject(forKey: PlaybackSnapshot.storageKey)
        try files.createDirectory(at: input, withIntermediateDirectories: true)
        try files.copyItem(at: movie, to: input.appendingPathComponent("01.mp4"))
        try files.copyItem(at: root.appendingPathComponent("sound.caf"), to: input.appendingPathComponent("02.caf"))
        try "WEBVTT\n\n00:00.000 --> 00:08.000\n\(text)\n".write(to: input.appendingPathComponent("01.vtt"), atomically: true, encoding: .utf8)
        try "[00:00.00]\(text)".write(to: input.appendingPathComponent("02.lrc"), atomically: true, encoding: .utf8)
        try files.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.copyItem(at: mp3, to: cache)
        guard TTSCache.containsValidAudio(at: cache) else { throw URLError(.cannotDecodeContentData) }

        let original = input.deletingLastPathComponent()
        let plan = try await library.inspect(original)
        let entry = try await library.importWork(plan)
        let loaded = try await testSource.loadWork(.local(entry.id))
        let siblings = loaded.tracks[0].children!
        let tracks = siblings.playableTracks
        assert(entry.title == "无元信息作品" && tracks.count == 2)

        settings.isEnabled = true
        let test = WorkAudioPlayer(source: testSource, narrationSettings: settings)
        test.play(queue: tracks, start: tracks[0], siblings: siblings, work: loaded.work)
        for _ in 0..<100 {
            if test.playbackState == .playing, test.narrationPlayer.currentItem != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        assert(test.playbackState == .playing && test.playbackError == nil)
        assert(test.subtitles.first?.text == text && test.currentTrack?.isVideo == true)
        assert((test.narrationPlayer.currentItem?.asset as? AVURLAsset)?.url == cache)
        test.next()
        for _ in 0..<100 {
            if test.playbackState == .playing, test.duration > 4, test.subtitles.first?.text == text { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        assert(test.playbackState == .playing && test.currentTrack?.isAudio == true && test.subtitles.first?.text == text)
        test.pauseCurrent()
        settings.isEnabled = false
        test.seek(to: 3)

        let restored = WorkAudioPlayer(source: testSource, narrationSettings: settings)
        for _ in 0..<100 {
            if restored.duration > 4, abs(restored.player.currentTime().seconds - 3) < 0.1 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        assert(restored.workReference == .local(entry.id) && restored.currentTrack?.id == tracks[1].id)
        assert(abs(restored.player.currentTime().seconds - 3) < 0.1 && restored.playbackState == .paused)
        assert(restored.duration > 4, "Paused restore must publish the actual duration without starting playback")
        restored.seek(to: 4)
        assert(restored.position == 4 && restored.playbackState == .paused)
        try await library.remove(entry.id)
        restored.removeLocalWorkFromPlayback(entry.id)
        assert(restored.currentTrack == nil && UserDefaults.standard.data(forKey: PlaybackSnapshot.storageKey) == nil)
        assert(files.fileExists(atPath: input.appendingPathComponent("01.mp4").path))
        NSLog("Local media checks passed: MP4, CAF, VTT/LRC, cached narration, resume, delete and original preservation")
    }

    func runDownloadedMediaCheck() async throws {
        try await DownloadStore.shared.prepareDebugDownloads()
        let saved = DownloadStore.shared.savedWork(id: 99999999)!
        let loaded = try await source.loadWork(.local(saved.localWorkID))
        let video = loaded.tracks[0]
        let localURL = DownloadStore.shared.localURL(for: video, workID: saved.id)!
        assert(video.playbackURL == localURL)
        narrationSettings.isEnabled = false
        play(queue: loaded.tracks.playableTracks, start: video, siblings: loaded.tracks, work: loaded.work)
        for _ in 0..<200 {
            if player.currentItem?.status == .readyToPlay && !subtitles.isEmpty { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        assert((player.currentItem?.asset as? AVURLAsset)?.url == localURL)
        assert(player.currentItem?.status == .readyToPlay)
        assert(subtitles.first?.text == "这是一段已经缓存的字幕。")
        assert(playbackError == nil)
        pauseCurrent()
        NSLog("Downloaded media integration checks passed: local MP4 decoding and cached subtitles")
    }

    func prepareDebugAISubtitlePreview() throws {
        try prepareDebugPlayback()
        setDebugMetadata(
            workReference: .local(UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!),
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

    func runNarrationChecks() async throws {
        try prepareDebugPlayback()
        // Let the settings subscription finish initialization before installing the test item.
        try await Task.sleep(for: .milliseconds(100))
        let subtitle = SubtitleLine(start: 0, end: 30, text: "截止任务取消验证")
        setSubtitleState(lines: [subtitle], sources: availableSubtitleSources, active: activeSubtitleSource)
        setCurrentSubtitleIndex(0)
        let id = currentNarrationID()!
        narrationPlayer.replaceCurrentItem(with: AVPlayerItem(url: currentTrack!.playbackURL!))
        scheduleNarrationCutoff(at: 20, narrationID: id)
        scheduleNarrationCutoff(at: 20, narrationID: id)
        try await Task.sleep(for: .milliseconds(100))
        assert(narrationPlayer.currentItem != nil, "Cancelled cutoff must not stop the replacement narration")
        setNarrationState(.failed("旧曲失败"))
        loadCurrent(siblings: queue, autoPlay: false)
        assert(narrationState == .off, "New track must discard old narration state")
        narrationSettings.isEnabled = true
        setNarrationState(.failed("旧句失败"))
        updatePlaybackProgress(state: .playing)
        setCurrentSubtitleIndex(nil)
        syncNarration()
        assert(narrationState == .enabled, "Before the first subtitle, stale failure must be cleared")
        narrationSettings.isEnabled = false
        pauseCurrent()
        print("Narration integration checks passed: cutoff cancellation and stale-state reset")
    }

    func prepareDebugPlayback() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("wisimi-playback-check.caf")
        let format = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 240000)!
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

    func runVideoChecks() async throws {
        try await prepareDebugVideoPlayback()
        let video = currentTrack!
        let originalItem = player.currentItem!
        let context = Self.playbackContext(for: video.id, in: queue)
        assert(context?.queue.map(\.id) == ["debug-video", "debug-a"] && context?.index == 0)
        let asset = originalItem.asset
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        assert(videoTracks.count == 1 && audioTracks.count == 1)
        playCurrent()
        for _ in 0..<50 {
            if playbackState == .playing { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        assert(playbackState == .playing && playbackError == nil)
        let surface = VideoSurfaceView()
        surface.playerLayer.player = videoPlayer
        assert(surface.playerLayer.player === player)
        surface.playerLayer.player = nil
        assert(playbackState.wantsPlayback && player.currentItem === originalItem)
        surface.playerLayer.player = videoPlayer
        assert(player.currentItem === originalItem)
        let subtitle = SubtitleLine(start: 2, end: 4, text: "视频字幕")
        setSubtitleState(lines: [subtitle], sources: availableSubtitleSources, active: activeSubtitleSource)
        pauseCurrent()
        seek(to: subtitle)
        syncProgress()
        assert(abs(position - 2) < 0.01, "Pending seek must not revert position on progress sync")
        try await Task.sleep(for: .milliseconds(500))
        assert(abs(position - 2) < 0.6 && currentSubtitle?.text == "视频字幕")
        loadCurrent(siblings: queue, autoPlay: false, resumePosition: 2.5)
        try await Task.sleep(for: .milliseconds(500))
        assert(playbackState == .paused && abs(player.currentTime().seconds - 2.5) < 0.1)
        retryPlayback()
        assert(currentTrack?.id == video.id && playbackError == nil && playbackState.wantsPlayback)
        setSleepTimer(.deadline(.now.addingTimeInterval(0.2)))
        try await Task.sleep(for: .milliseconds(500))
        assert(playbackState == .paused && sleepTimer == .off)
        setSleepTimer(.endOfTrack)
        playCurrent()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            player.seek(to: CMTime(seconds: 7.8, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                continuation.resume()
            }
        }
        for _ in 0..<30 {
            if sleepTimer == .off { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        assert(currentIndex == 0 && playbackState == .paused && sleepTimer == .off)
        playCurrent()
        trackDidEnd()
        assert(currentIndex == 1 && currentTrack?.isAudio == true)
        previous()
        assert(currentTrack?.isVideo == true)
        let missing = #"[{"type":"video","title":"missing.mp4","hash":"missing-video","mediaStreamUrl":"file:///wisimi-missing-check.mp4"}]"#
        setDebugMetadata(
            queue: try JSONDecoder().decode([TrackNode].self, from: Data(missing.utf8)),
            currentIndex: 0
        )
        loadCurrent(siblings: queue, autoPlay: true)
        try await Task.sleep(for: .seconds(1))
        assert(playbackError != nil && playbackState == .paused)
        try await prepareDebugVideoPlayback()
        print("MP4 decoding, mixed queue, surface lifecycle, subtitle, retry and sleep timer checks passed")
    }

    func runPlaybackChecks() async throws {
        try prepareDebugPlayback()
        togglePlayback()
        assert(playbackState == .preparing)
        togglePlayback()
        try await Task.sleep(for: .milliseconds(500))
        assert(playbackState == .paused)
        togglePlayback()
        togglePlayback()
        togglePlayback()
        try await Task.sleep(for: .seconds(1))
        assert(playbackState == .playing)
        updatePlaybackProgress(state: playbackState.receiving(.waiting))
        updateNowPlaying()
        assert(playbackState.wantsPlayback)
        assert(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Int == 0)
        togglePlayback()
        assert(playbackState == .paused)
        playCurrent()
        wasPlayingBeforeInterruption = playbackState.wantsPlayback
        pauseCurrent(preservingInterruption: true)
        assert(wasPlayingBeforeInterruption)
        pauseCurrent()
        assert(!wasPlayingBeforeInterruption)
        failPlayback("验证错误")
        assert(playbackState == .paused && playbackError != nil)
        retryPlayback()
        assert(playbackState.wantsPlayback && playbackError == nil)
        next()
        assert(currentIndex == 1 && playbackState.wantsPlayback)
        next()
        assert(playbackState == .paused)
        setSleepTimer(.deadline(.now.addingTimeInterval(0.2)))
        playCurrent()
        try await Task.sleep(for: .milliseconds(500))
        assert(playbackState == .paused && sleepTimer == .off)
        assert(prefetchTasks.isEmpty && narrationTask == nil)
        setSleepTimer(.deadline(.now.addingTimeInterval(0.2)))
        setSleepTimer(.off)
        playCurrent()
        try await Task.sleep(for: .milliseconds(500))
        assert(playbackState.wantsPlayback)
        setSleepTimer(.endOfTrack)
        let index = currentIndex
        trackDidEnd()
        assert(currentIndex == index && playbackState == .paused && sleepTimer == .off)
        setSleepTimer(.endOfTrack)
        previous()
        assert(sleepTimer == .off)
        setSleepTimer(.deadline(.now.addingTimeInterval(-1)))
        assert(playbackState == .paused && sleepTimer == .off)
        try prepareDebugPlayback()
        setDebugMetadata(currentIndex: 0)
        setSleepTimer(.endOfTrack)
        playCurrent()
        try await Task.sleep(for: .milliseconds(500))
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            player.seek(to: CMTime(seconds: 29.9, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                continuation.resume()
            }
        }
        try await Task.sleep(for: .seconds(1))
        assert(currentIndex == 0 && playbackState == .paused && sleepTimer == .off)
        let missingFile = #"[{"type":"audio","title":"missing","hash":"missing","mediaStreamUrl":"file:///wisimi-missing-check.caf"}]"#
        setDebugMetadata(queue: try JSONDecoder().decode([TrackNode].self, from: Data(missingFile.utf8)))
        loadCurrent(siblings: queue, autoPlay: true)
        try await Task.sleep(for: .seconds(1))
        assert(playbackError != nil && playbackState == .paused)
        try prepareDebugPlayback()
        print("Playback and sleep timer integration checks passed")
    }
}
#endif
