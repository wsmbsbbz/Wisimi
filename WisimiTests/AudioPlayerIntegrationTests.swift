import AVFoundation
import Foundation
import MediaPlayer
import Testing
import UIKit
@testable import Wisimi
import WisimiCore

@Suite("Audio Player Integration", .serialized)
@MainActor
struct AudioPlayerIntegrationTests {
    private static func makePlayer() -> WorkAudioPlayer {
        let source = WorkSource(client: makeStubClient(), library: .shared)
        return WorkAudioPlayer(source: source, narrationSettings: AINarrationSettings())
    }

    @Test func subtitleParsingAndPrefetchIndices() async throws {
        let vtt = """
        WEBVTT

        00:00:01.000 --> 00:00:02.500
        hello

        00:00:04.000 --> 00:00:05.000
        next
        """
        let lrc = "[00:01.50]hello\n[00:03.00]next"

        let parsedVTT = SubtitleParser.parse(vtt)
        #expect(parsedVTT.first?.start == 1)
        #expect(WorkAudioPlayer.currentSubtitleIndex(at: 2.0, in: parsedVTT) == 0)
        #expect(WorkAudioPlayer.currentSubtitleIndex(at: 2.8, in: parsedVTT) == 0)
        #expect(WorkAudioPlayer.currentSubtitleIndex(at: 3.5, in: parsedVTT) == nil)
        #expect(WorkAudioPlayer.currentSubtitleIndex(at: 4.1, in: parsedVTT) == 1)
        #expect(WorkAudioPlayer.currentSubtitleIndex(at: 5.5, in: parsedVTT) == nil)
        let lines = SubtitleParser.parse(lrc)
        #expect(lines.count == 2)
        #expect(lines[0].end == 3)
        #expect(WorkAudioPlayer.currentSubtitleIndex(at: 2.9, in: lines) == 0)
        #expect(WorkAudioPlayer.prefetchIndices(after: 0, subtitleCount: 10) == [1, 2, 3, 4, 5])
        #expect(WorkAudioPlayer.prefetchIndices(after: 8, subtitleCount: 10) == [9])
        #expect(WorkAudioPlayer.prefetchIndices(after: 9, subtitleCount: 10).isEmpty)

        let tracksJSON = #"[{"type":"folder","title":"root","children":[{"type":"audio","title":"01.mp3","hash":"a","duration":10,"mediaDownloadUrl":"https://example.com/a.mp3"},{"type":"audio","title":"02.mp3","hash":"b","duration":20,"mediaDownloadUrl":"https://example.com/b.mp3"}]}]"#
        let tracks = try JSONDecoder().decode([TrackNode].self, from: Data(tracksJSON.utf8))
        let context = WorkAudioPlayer.playbackContext(for: "b", in: tracks)
        #expect(context?.queue.count == 2)
        #expect(context?.index == 1)

        // SubtitleTrackController preserves AISubtitleVTTHeader via parseDocument
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("vtt-header-ctrl-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let header = AISubtitleVTTHeader(bilingual: true, source: .translate, languageCode: "ja", degradedCount: 2)
        let rendered = VTTWriter.render(
            [SubtitleLine(start: 0, end: 2, originalText: "おはよう", translatedText: "早安")],
            header: header
        )
        let subURL = tempDir.appendingPathComponent("01.ai.zh.vtt")
        try Data(rendered.utf8).write(to: subURL)
        let audioNode = TrackNode(type: "audio", title: "01.mp3", hash: "a1", duration: 10, children: nil, mediaStreamUrl: nil, mediaDownloadUrl: nil, size: nil)
        let subNode = TrackNode(type: "text", title: "01.ai.zh.vtt", hash: "s1", duration: nil, children: nil, mediaStreamUrl: subURL.absoluteString, mediaDownloadUrl: subURL.absoluteString, size: nil)
        let controller = SubtitleTrackController(
            source: WorkSource(client: ASMRClient(), library: LocalWorkLibrary(directory: tempDir, requiresSecurityScope: false)),
            storage: AISubtitleStorage(directory: tempDir)
        )
        let loaded = await controller.load(track: audioNode, siblings: [audioNode, subNode], localWorkID: nil)
        #expect(loaded.count == 1)
        #expect(controller.activeSource == .aiGenerated)
        #expect(controller.activeHeader == header)
    }

    @Test func scheduledCutoffDoesNotRetainPlayer() async throws {
        weak var released: WorkAudioPlayer?
        do {
            let player = Self.makePlayer()
            released = player
            player.scheduleNarrationCutoff(at: 60, narrationID: "line")
        }
        try await waitUntil { released == nil }
    }

    @Test func narrationCutoffAndStaleStateReset() async throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()
        await player.loadTask?.value
        try await waitUntil { player.narrationState == .off }

        let subtitle = SubtitleLine(start: 0, end: 30, text: "截止任务取消验证")
        player.setSubtitleState(
            lines: [subtitle],
            sources: player.availableSubtitleSources,
            active: player.activeSubtitleSource
        )
        player.setCurrentSubtitleIndex(0)
        let narrationID = try #require(player.currentNarrationID())
        let playbackURL = try #require(player.currentTrack?.playbackURL)
        player.narrationPlayer.replaceCurrentItem(with: AVPlayerItem(url: playbackURL))

        // Replacement cutoff must cancel the earlier 0.05s deadline before it fires.
        player.scheduleNarrationCutoff(at: 0.05, narrationID: narrationID)
        player.scheduleNarrationCutoff(at: 20, narrationID: narrationID)
        try await Task.sleep(for: .milliseconds(100))
        #expect(player.narrationPlayer.currentItem != nil)

        player.setNarrationState(.failed("旧曲失败"))
        player.loadCurrent(siblings: player.queue, autoPlay: false)
        await player.loadTask?.value
        #expect(player.narrationState == .off)

        player.narrationSettings.isEnabled = true
        player.setNarrationState(.failed("旧句失败"))
        player.updatePlaybackProgress(state: .playing)
        player.setCurrentSubtitleIndex(nil)
        player.syncNarration()
        #expect(player.narrationState == .enabled)

        // Silence gap between subtitles must not interrupt active narration before next subtitle start.
        let gapLines = [
            SubtitleLine(start: 1, end: 3, text: "第一句"),
            SubtitleLine(start: 10, end: 12, text: "第二句")
        ]
        player.setSubtitleState(lines: gapLines, sources: player.availableSubtitleSources, active: player.activeSubtitleSource)
        player.setCurrentSubtitleIndex(0)
        player.updatePlaybackProgress(position: 2.0, state: .playing)
        player.syncNarration()
        player.narrationPlayer.replaceCurrentItem(with: AVPlayerItem(url: playbackURL))
        player.updatePlaybackProgress(position: 5.0, state: .playing)
        player.setCurrentSubtitleIndex(nil)
        player.syncNarration()
        #expect(player.narrationPlayer.currentItem != nil)

        player.updatePlaybackProgress(position: 10.0, state: .playing)
        player.syncNarration()
        #expect(player.narrationPlayer.currentItem == nil)

        player.narrationSettings.isEnabled = false
        player.pauseCurrent()
    }

    @Test func videoPlaybackAndSurfaceLifecycle() async throws {
        let player = Self.makePlayer()
        try await player.prepareDebugVideoPlayback()
        let video = try #require(player.currentTrack)
        let originalItem = try #require(player.player.currentItem)
        let context = WorkAudioPlayer.playbackContext(for: video.id, in: player.queue)
        #expect(context?.queue.map(\.id) == ["debug-video", "debug-a"])
        #expect(context?.index == 0)

        let asset = originalItem.asset
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(videoTracks.count == 1)
        #expect(audioTracks.count == 1)

        player.playCurrent()
        try await waitUntil { player.playbackState == .playing }
        #expect(player.playbackError == nil)

        let surface = VideoSurfaceView()
        surface.playerLayer.player = player.player
        #expect(surface.playerLayer.player === player.player)
        surface.playerLayer.player = nil
        #expect(player.playbackState.wantsPlayback)
        #expect(player.player.currentItem === originalItem)
        surface.playerLayer.player = player.player
        #expect(player.player.currentItem === originalItem)

        let subtitle = SubtitleLine(start: 2, end: 4, text: "视频字幕")
        player.setSubtitleState(
            lines: [subtitle],
            sources: player.availableSubtitleSources,
            active: player.activeSubtitleSource
        )
        player.pauseCurrent()
        player.seek(to: subtitle)
        player.syncProgress()
        #expect(abs(player.position - 2) < 0.01)

        try await waitUntil {
            !player.isSeekingPlayer && abs(player.position - 2) < 0.6 && player.currentSubtitle?.originalText == "视频字幕"
        }

        player.loadCurrent(siblings: player.queue, autoPlay: false, resumePosition: 2.5)
        try await waitUntil {
            player.playbackState == .paused && abs(player.player.currentTime().seconds - 2.5) < 0.1
        }

        player.retryPlayback()
        #expect(player.currentTrack?.id == video.id)
        #expect(player.playbackError == nil)
        #expect(player.playbackState.wantsPlayback)

        player.setSleepTimer(.deadline(.now.addingTimeInterval(0.2)))
        try await waitUntil { player.playbackState == .paused && player.sleepTimer == .off }

        player.setSleepTimer(.endOfTrack)
        player.playCurrent()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            player.player.seek(to: CMTime(seconds: 7.8, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                continuation.resume()
            }
        }
        try await waitUntil { player.sleepTimer == .off && player.playbackState == .paused }
        #expect(player.currentIndex == 0)

        player.playCurrent()
        player.trackDidEnd()
        #expect(player.currentIndex == 1)
        #expect(player.currentTrack?.isAudio == true)
        player.previous()
        #expect(player.currentTrack?.isVideo == true)

        let missing = #"[{"type":"video","title":"missing.mp4","hash":"missing-video","mediaStreamUrl":"file:///wisimi-missing-check.mp4"}]"#
        player.setDebugMetadata(
            queue: try JSONDecoder().decode([TrackNode].self, from: Data(missing.utf8)),
            currentIndex: 0
        )
        player.loadCurrent(siblings: player.queue, autoPlay: true)
        try await waitUntil { player.playbackError != nil && player.playbackState == .paused }
    }

    @Test(.tags(.deviceSmoke))
    func playbackAndSleepTimerIntegration() async throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()

        player.togglePlayback()
        #expect(player.playbackState == .preparing)
        player.togglePlayback()
        try await waitUntil { player.playbackState == .paused }

        player.togglePlayback()
        player.togglePlayback()
        player.togglePlayback()
        try await waitUntil { player.playbackState == .playing }

        player.updatePlaybackProgress(state: player.playbackState.receiving(.waiting))
        player.updateNowPlaying()
        #expect(player.playbackState.wantsPlayback)
        #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Int == 0)

        player.togglePlayback()
        #expect(player.playbackState == .paused)

        player.playCurrent()
        player.wasPlayingBeforeInterruption = player.playbackState.wantsPlayback
        player.pauseCurrent(preservingInterruption: true)
        #expect(player.wasPlayingBeforeInterruption)
        player.pauseCurrent()
        #expect(!player.wasPlayingBeforeInterruption)

        player.failPlayback("验证错误")
        #expect(player.playbackState == .paused && player.playbackError != nil)
        player.retryPlayback()
        #expect(player.playbackState.wantsPlayback && player.playbackError == nil)

        player.next()
        #expect(player.currentIndex == 1 && player.playbackState.wantsPlayback)
        player.next()
        #expect(player.playbackState == .paused)

        player.setSleepTimer(.deadline(.now.addingTimeInterval(0.2)))
        player.playCurrent()
        try await waitUntil { player.playbackState == .paused && player.sleepTimer == .off }
        #expect(player.prefetchTasks.isEmpty && player.narrationTask == nil)

        // Verify cancelling a sleep timer prevents it from pausing active playback.
        player.setSleepTimer(.deadline(.now.addingTimeInterval(0.2)))
        player.setSleepTimer(.off)
        player.playCurrent()
        try await waitUntil { player.playbackState == .playing }
        try await Task.sleep(for: .milliseconds(250))
        #expect(player.playbackState.wantsPlayback)

        player.setSleepTimer(.endOfTrack)
        let index = player.currentIndex
        player.trackDidEnd()
        #expect(player.currentIndex == index && player.playbackState == .paused && player.sleepTimer == .off)

        player.setSleepTimer(.endOfTrack)
        player.previous()
        #expect(player.sleepTimer == .off)

        player.setSleepTimer(.deadline(.now.addingTimeInterval(-1)))
        #expect(player.playbackState == .paused && player.sleepTimer == .off)

        try player.prepareDebugPlayback()
        player.setDebugMetadata(currentIndex: 0)
        player.setSleepTimer(.endOfTrack)
        player.playCurrent()
        try await waitUntil { player.playbackState == .playing }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            player.player.seek(to: CMTime(seconds: 29.9, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                continuation.resume()
            }
        }
        try await waitUntil { player.sleepTimer == .off && player.playbackState == .paused }
        #expect(player.currentIndex == 0)

        let missingFile = #"[{"type":"audio","title":"missing","hash":"missing","mediaStreamUrl":"file:///wisimi-missing-check.caf"}]"#
        player.setDebugMetadata(queue: try JSONDecoder().decode([TrackNode].self, from: Data(missingFile.utf8)))
        player.loadCurrent(siblings: player.queue, autoPlay: true)
        try await waitUntil { player.playbackError != nil && player.playbackState == .paused }
    }

    @Test(.tags(.deviceSmoke))
    func localMediaAndCachedNarration() async throws {
        let files = FileManager.default
        let movie = try await DebugVideoFixture.make()
        let root = movie.deletingLastPathComponent()
        let input = root.appendingPathComponent("无元信息作品/音轨", isDirectory: true)
        let library = LocalWorkLibrary(directory: root.appendingPathComponent("Library"), requiresSecurityScope: false)
        let testSource = WorkSource(client: makeStubClient(), library: library)
        let settingsSuite = "Wisimi.local-check.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: settingsSuite)!
        let settings = AINarrationSettings(defaults: defaults)
        let snapshotStore = PlaybackSnapshotStore(defaults: defaults)
        let text = "本地旁白自检 \(UUID().uuidString)"
        let cache = TTSCache.url(for: settings.synthesisRequest(text: text))
        defer {
            defaults.removePersistentDomain(forName: settingsSuite)
            try? files.removeItem(at: cache)
            try? files.removeItem(at: root)
        }

        try files.createDirectory(at: input, withIntermediateDirectories: true)
        try files.copyItem(at: movie, to: input.appendingPathComponent("01.mp4"))
        try files.copyItem(at: root.appendingPathComponent("sound.caf"), to: input.appendingPathComponent("02.caf"))
        try "WEBVTT\n\n00:00.000 --> 00:08.000\n\(text)\n".write(to: input.appendingPathComponent("01.vtt"), atomically: true, encoding: .utf8)
        try "[00:00.00]\(text)".write(to: input.appendingPathComponent("02.lrc"), atomically: true, encoding: .utf8)
        try files.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.copyItem(at: TestFixtures.silenceMP3URL, to: cache)
        #expect(TTSCache.containsValidAudio(at: cache))

        let original = input.deletingLastPathComponent()
        let plan = try await library.inspect(original)
        let entry = try await library.importWork(plan)
        let loaded = try await testSource.loadWork(.local(entry.id))
        let siblings = try #require(loaded.tracks.first?.children)
        let tracks = siblings.playableTracks
        #expect(entry.title == "无元信息作品" && tracks.count == 2)

        settings.isEnabled = true
        let testPlayer = WorkAudioPlayer(source: testSource, narrationSettings: settings, snapshotStore: snapshotStore)
        testPlayer.play(queue: tracks, start: tracks[0], siblings: siblings, work: loaded.work)
        try await waitUntil { testPlayer.playbackState == .playing && testPlayer.narrationPlayer.currentItem != nil }
        #expect(testPlayer.playbackError == nil)
        #expect(testPlayer.subtitles.first?.originalText == text && testPlayer.currentTrack?.isVideo == true)
        #expect((testPlayer.narrationPlayer.currentItem?.asset as? AVURLAsset)?.url == cache)

        testPlayer.next()
        try await waitUntil {
            testPlayer.playbackState == .playing && testPlayer.duration > 4 && testPlayer.subtitles.first?.originalText == text
        }
        #expect(testPlayer.currentTrack?.isAudio == true)
        testPlayer.pauseCurrent()
        settings.isEnabled = false
        testPlayer.seek(to: 3)

        let restored = WorkAudioPlayer(source: testSource, narrationSettings: settings, snapshotStore: snapshotStore)
        try await waitUntil {
            restored.duration > 4 && abs(restored.player.currentTime().seconds - 3) < 0.1
        }
        #expect(restored.workReference == .local(entry.id))
        #expect(restored.currentTrack?.id == tracks[1].id)
        #expect(restored.playbackState == .paused)
        #expect(restored.duration > 4)

        restored.seek(to: 4)
        #expect(restored.position == 4 && restored.playbackState == .paused)
        try await library.remove(entry.id)
        restored.removeLocalWorkFromPlayback(entry.id)
        #expect(restored.currentTrack == nil && snapshotStore.load() == nil)
        #expect(files.fileExists(atPath: input.appendingPathComponent("01.mp4").path))
    }

    @Test func downloadedMediaPlayback() async throws {
        let player = Self.makePlayer()
        try await DownloadStore.shared.prepareDebugDownloads()
        let saved = try #require(DownloadStore.shared.savedWork(id: 99999999))
        let loaded = try await player.source.loadWork(.local(saved.localWorkID))
        let video = loaded.tracks[0]
        let localURL = try #require(DownloadStore.shared.localURL(for: video, workID: saved.id))
        #expect(video.playbackURL == localURL)

        player.narrationSettings.isEnabled = false
        player.play(queue: loaded.tracks.playableTracks, start: video, siblings: loaded.tracks, work: loaded.work)
        try await waitUntil { player.player.currentItem?.status == .readyToPlay && !player.subtitles.isEmpty }
        #expect((player.player.currentItem?.asset as? AVURLAsset)?.url == localURL)
        #expect(player.player.currentItem?.status == .readyToPlay)
        #expect(player.subtitles.first?.originalText == "这是一段已经缓存的字幕。")
        #expect(player.playbackError == nil)
        player.pauseCurrent()
    }

    @Test func narrationToggleUpdatesState() {
        let suite = "NarrationToggle-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AINarrationSettings(defaults: defaults)
        let source = WorkSource(client: makeStubClient(), library: .shared)
        let player = WorkAudioPlayer(source: source, narrationSettings: settings)

        #expect(!player.isNarrationEnabled)
        #expect(!player.canGenerateSubtitles)

        player.toggleNarration()
        #expect(player.isNarrationEnabled && settings.isEnabled)
        #expect(player.narrationState == .enabled)

        player.setNarrationEnabled(false)
        #expect(!player.isNarrationEnabled && !settings.isEnabled)
        #expect(player.narrationState == .off)
    }

    @Test func narrationSettingsObservationUpdatesPlayerWithoutCombine() {
        let suite = "NarrationObservation-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AINarrationSettings(defaults: defaults)
        let source = WorkSource(client: makeStubClient(), library: .shared)
        let player = WorkAudioPlayer(source: source, narrationSettings: settings)

        settings.volume = 0.25
        #expect(abs(player.narrationPlayer.volume - 0.25) < 0.001)

        settings.isEnabled = true
        #expect(player.isNarrationEnabled)
        #expect(player.narrationState == .enabled)

        player.setNarrationState(.preparing)
        settings.maxSpeechRate = 1.0
        #expect(player.narrationState == .enabled)

        settings.isEnabled = false
        #expect(!player.isNarrationEnabled)
        #expect(player.narrationState == .off)
    }

    @Test func syncProgressSkipsRedundantNowPlayingWrites() async throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()

        player.playCurrent()
        try await waitUntil { player.playbackState == .playing && player.duration > 0 }

        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = 999.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info

        player.syncProgress()
        #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? TimeInterval == 999.0)

        player.pauseCurrent()
        let updatedElapsed = MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? TimeInterval ?? -1
        #expect(updatedElapsed != 999.0)
        #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Int == 0)
    }

    @Test func prefetchTasksCleanUpAfterSuccessAndFailure() async throws {
        let suite = "PrefetchCleanup-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("wisimi-prefetch-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let settings = AINarrationSettings(defaults: defaults)
        settings.model = .edge
        let stubProvider = StubPrefetchTTSProvider()
        let coordinator = TTSCoordinator(edge: stubProvider, cacheDirectory: cacheDir)
        let source = WorkSource(client: makeStubClient(), library: .shared)
        let player = WorkAudioPlayer(source: source, narrationSettings: settings, synthesis: coordinator)
        try player.prepareDebugPlayback()
        await player.loadTask?.value
        settings.isEnabled = true
        player.updatePlaybackProgress(state: .playing)

        let subtitles = [
            SubtitleLine(start: 0, end: 5, text: "第一句"),
            SubtitleLine(start: 6, end: 10, text: "成功预取"),
            SubtitleLine(start: 11, end: 15, text: "失败预取")
        ]
        player.setSubtitleState(lines: subtitles, sources: [.original], active: .original)
        player.setCurrentSubtitleIndex(0)

        player.prefetchUpcomingNarration()
        try await waitUntil {
            player.prefetchTasks.isEmpty && stubProvider.requestedTexts.count == 2
        }
        #expect(player.failedPrefetchKeys.map(\.subtitleID) == [subtitles[2].id])

        // Re-running on next heartbeat must neither re-spawn failed line nor keep tasks.
        player.prefetchUpcomingNarration()
        try await Task.sleep(for: .milliseconds(50))
        #expect(player.prefetchTasks.isEmpty)
        #expect(stubProvider.requestedTexts.count == 2)

        player.cancelPrefetchTasks()
        #expect(player.failedPrefetchKeys.isEmpty)
        player.pauseCurrent()
    }

    @Test func remoteCommandOwnershipTransfersAndCleansUp() {
        let player1 = Self.makePlayer()
        #expect(WorkAudioPlayer.activeRemoteCommandOwner === player1)
        #expect(player1.remoteCommandTargets.count == 8)

        let player2 = Self.makePlayer()
        #expect(WorkAudioPlayer.activeRemoteCommandOwner === player2)
        #expect(player1.remoteCommandTargets.isEmpty)
        #expect(player2.remoteCommandTargets.count == 8)

        player2.removeRemoteCommands()
        #expect(player2.remoteCommandTargets.isEmpty)
        #expect(WorkAudioPlayer.activeRemoteCommandOwner == nil)
    }

    @Test func externalPauseSyncsStateAndStopsNarration() async throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()
        player.playCurrent()
        try await waitUntil { player.playbackState == .playing && !player.isActivatingAudioSession }

        player.seek(to: 5)
        try await waitUntil { !player.isSeekingPlayer && player.playbackState == .playing }

        let playbackURL = try #require(player.currentTrack?.playbackURL)
        player.narrationPlayer.replaceCurrentItem(with: AVPlayerItem(url: playbackURL))
        #expect(player.narrationPlayer.currentItem != nil)

        player.player.pause()
        try await waitUntil { player.playbackState == .paused && player.narrationPlayer.currentItem == nil }
    }

    @Test func externalPausePreservesInterruptionWhenSessionDeactivates() async throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()
        player.playCurrent()
        try await waitUntil { player.playbackState == .playing && !player.isActivatingAudioSession }

        player.player.pause()
        NotificationCenter.default.post(
            name: AVAudioSession.didBecomeInactiveNotification,
            object: AVAudioSession.sharedInstance()
        )
        try await waitUntil { player.playbackState == .paused }
        try await Task.sleep(for: .milliseconds(50))
        #expect(player.wasPlayingBeforeInterruption)
        player.pauseCurrent()
    }

    @Test func endOfTrackAdvancesEvenWithoutKnownDuration() async throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()
        player.setRepeatMode(.sequential)
        player.playCurrent()
        try await waitUntil { player.playbackState == .playing && !player.isActivatingAudioSession }

        player.updatePlaybackProgress(duration: 0)
        let currentItem = try #require(player.player.currentItem)
        player.player.pause()
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: currentItem)
        try await Task.sleep(for: .milliseconds(50))
        #expect(player.currentIndex == 1)
        #expect(player.playbackState.wantsPlayback)
        player.pauseCurrent()
    }

    @Test func duplicateSessionInactivePreservesResumptionFlag() async throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()
        player.playCurrent()
        try await waitUntil { player.playbackState == .playing && !player.isActivatingAudioSession }

        player.handleAudioSessionDidBecomeInactive(source: "system", interruptionReason: "default")
        #expect(player.playbackState == .paused)
        #expect(!player.isAudioSessionActive)
        #expect(player.wasPlayingBeforeInterruption)

        // A second deactivation while already paused must not overwrite the resumption intent.
        player.handleAudioSessionDidBecomeInactive(source: "system", interruptionReason: "default")
        #expect(player.wasPlayingBeforeInterruption)

        player.handleAudioSessionResumption(shouldResume: true)
        #expect(player.playbackState.wantsPlayback)
        #expect(!player.wasPlayingBeforeInterruption)
        player.pauseCurrent(reason: "testCleanup")
    }

    @Test func zeroPositionLoadSkipsRedundantExactSeek() throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()

        player.loadCurrent(siblings: player.queue, autoPlay: true, resumePosition: 0)
        #expect(!player.isSeekingPlayer)
        player.pauseCurrent(reason: "testCleanup")

        player.loadCurrent(siblings: player.queue, autoPlay: false, resumePosition: 5)
        #expect(player.isSeekingPlayer)
    }

    @Test func playbackKeepAliveLifecycleAndExpiration() async throws {
        final class Recorder: @unchecked Sendable {
            var nextToken: PlaybackKeepAliveController.Token = 1
            var begun: [PlaybackKeepAliveController.Token] = []
            var ended: [PlaybackKeepAliveController.Token] = []
            var expireHandlers: [(@MainActor () -> Void)] = []
        }

        let recorder = Recorder()
        let player = Self.makePlayer()
        player.keepAliveController = PlaybackKeepAliveController(
            begin: { _, onExpire in
                let token = recorder.nextToken
                recorder.nextToken += 1
                recorder.begun.append(token)
                recorder.expireHandlers.append(onExpire)
                return token
            },
            end: { token in
                recorder.ended.append(token)
            }
        )

        // Idempotent begin and double-end safety.
        player.beginPlaybackKeepAlive(reason: "first")
        player.beginPlaybackKeepAlive(reason: "second")
        #expect(recorder.begun == [1])
        player.endPlaybackKeepAlive()
        player.endPlaybackKeepAlive()
        #expect(recorder.ended == [1])
        #expect(player.keepAliveHandle == nil)

        // Expiration handler cleans up exactly once.
        player.beginPlaybackKeepAlive(reason: "expiring")
        #expect(recorder.begun == [1, 2])
        recorder.expireHandlers.last?()
        recorder.expireHandlers.last?()
        #expect(recorder.ended == [1, 2])
        #expect(player.keepAliveHandle == nil)

        // Playback transition starts keep-alive and releases it once playing.
        try player.prepareDebugPlayback()
        player.loadCurrent(siblings: player.queue, autoPlay: true)
        #expect(recorder.begun.count == 3)
        try await waitUntil { player.playbackState == .playing }
        #expect(player.keepAliveHandle == nil)
        #expect(recorder.ended == recorder.begun)
        player.pauseCurrent(reason: "testCleanup")
    }

    @Test func autoAdvanceReusesActiveSessionAndPreservesRate() async throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()
        player.setRepeatMode(.sequential)
        player.playCurrent()
        try await waitUntil { player.playbackState == .playing && !player.isActivatingAudioSession }
        player.isAudioSessionActive = true
        player.updateNowPlaying()
        #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Int == 1)

        player.trackDidEnd()
        #expect(player.currentIndex == 1)
        #expect(player.playbackState.wantsPlayback)
        #expect(!player.isActivatingAudioSession)
        #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Int == 1)

        // Duration refresh while still preparing during auto-advance must preserve rate=1.
        player.updatePlaybackProgress(duration: 120, state: .preparing)
        player.syncProgress()
        #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Int == 1)
        player.pauseCurrent(reason: "testCleanup")
    }

    @Test func mediaServicesResetReloadsItemAndResumes() async throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()
        player.playCurrent()
        try await waitUntil { player.playbackState == .playing && !player.isActivatingAudioSession }
        player.seek(to: 3)
        let previousItem = try #require(player.player.currentItem)

        player.handleMediaServicesWereReset()
        #expect(player.player.currentItem !== previousItem)
        #expect(player.playbackState.wantsPlayback)
        #expect(abs(player.position - 3) < 0.5)
        player.pauseCurrent(reason: "testCleanup")
    }

    @Test func stallRecoveryRetriesReloadsAndTimesOut() async throws {
        let player = Self.makePlayer()
        player.stallRecoveryDelays = [.milliseconds(40), .milliseconds(40), .milliseconds(40)]
        let loader = NeverFinishingResourceLoader()
        defer { withExtendedLifetime(loader) {} }
        player.makePlayerItem = { url in
            let asset = AVURLAsset(url: url)
            asset.resourceLoader.setDelegate(loader, queue: .main)
            return AVPlayerItem(asset: asset)
        }

        let streamJSON = #"[{"type":"audio","title":"stream.mp3","hash":"stall-stream","mediaStreamUrl":"wisimi-stall://track.mp3"}]"#
        let streamQueue = try JSONDecoder().decode([TrackNode].self, from: Data(streamJSON.utf8))
        player.setDebugMetadata(queue: streamQueue, currentIndex: 0)
        player.loadCurrent(siblings: streamQueue, autoPlay: true)
        let initialItem = try #require(player.player.currentItem)
        NotificationCenter.default.post(name: AVPlayerItem.playbackStalledNotification, object: initialItem)
        // Repeated stall notifications must not starve/reset the pending timer.
        NotificationCenter.default.post(name: AVPlayerItem.playbackStalledNotification, object: initialItem)

        try await waitUntil { player.stallRecoveryAttempt == 1 }
        try await waitUntil { player.stallRecoveryAttempt == 2 && player.player.currentItem !== initialItem }
        try await waitUntil { player.playbackState == .paused && player.playbackError == "网络缓冲超时，请检查网络后重试" }
    }

    @Test func rateDidChangeHandlesSetRateFailedAndAppBackgrounded() async throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()
        player.playCurrent()
        try await waitUntil { player.playbackState == .playing && !player.isActivatingAudioSession }
        player.isAudioSessionActive = true

        player.player.pause()
        player.handleRateDidChange(reason: .appBackgrounded)
        #expect(player.playbackState.wantsPlayback)
        #expect(player.appBackgroundedRecoveryAttempt == 1)
        #expect(player.player.rate > 0)

        player.player.pause()
        player.handleRateDidChange(reason: .appBackgrounded)
        #expect(player.appBackgroundedRecoveryAttempt == 2)

        // Third appBackgrounded pause exhausts recovery bound and stops with retryable error.
        player.player.pause()
        player.handleRateDidChange(reason: .appBackgrounded)
        #expect(player.playbackState == .paused)
        #expect(player.playbackError == "后台播放被系统暂停，请重试")

        player.playCurrent()
        try await waitUntil { player.playbackState == .playing && !player.isActivatingAudioSession }
        player.player.pause()
        player.handleRateDidChange(reason: .setRateFailed)
        #expect(player.playbackState == .paused)
        #expect(player.playbackError == "无法继续播放，请重试")
    }

    @Test func videoSurfaceLifecycleDetachesAndReattachesOnBackgroundNotifications() async throws {
        let player = Self.makePlayer()
        try await player.prepareDebugVideoPlayback()
        let surface = VideoSurfaceView()
        surface.setBoundPlayer(player.player)
        #expect(surface.playerLayer.player === player.player)

        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        #expect(surface.playerLayer.player == nil)

        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        #expect(surface.playerLayer.player === player.player)

        surface.stopObservingLifecycle()
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        #expect(surface.playerLayer.player === player.player)
    }
}

private final class NeverFinishingResourceLoader: NSObject, AVAssetResourceLoaderDelegate {
    private var pendingRequests: [AVAssetResourceLoadingRequest] = []

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        pendingRequests.append(loadingRequest)
        return true
    }
}

private final class StubPrefetchTTSProvider: TTSProviderSynthesizing, @unchecked Sendable {
    var requestedTexts: [String] = []

    func synthesize(_ request: TTSSynthesisRequest, to outputURL: URL) async throws {
        requestedTexts.append(request.text)
        if request.text == "失败预取" {
            throw TTSSynthesisError.transport
        }
        try Data(contentsOf: TestFixtures.silenceMP3URL).write(to: outputURL)
    }
}
