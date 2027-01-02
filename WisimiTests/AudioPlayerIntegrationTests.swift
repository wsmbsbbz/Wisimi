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
        player.simulatePlayback(state: .playing)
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
        player.simulatePlayback(position: 2.0, state: .playing)
        player.syncNarration()
        player.narrationPlayer.replaceCurrentItem(with: AVPlayerItem(url: playbackURL))
        player.simulatePlayback(position: 5.0, state: .playing)
        player.setCurrentSubtitleIndex(nil)
        player.syncNarration()
        #expect(player.narrationPlayer.currentItem != nil)

        player.simulatePlayback(position: 10.0, state: .playing)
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
            !player.machine.seeking && abs(player.position - 2) < 0.6 && player.currentSubtitle?.originalText == "视频字幕"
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

        player.setRepeatMode(.sequential)
        player.playCurrent()
        player.trackDidEnd(itemID: player.machine.itemID)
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

        player.simulatePlayback(state: .preparing)
        player.updateNowPlaying()
        #expect(player.playbackState.wantsPlayback)
        #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Int == 0)

        player.togglePlayback()
        #expect(player.playbackState == .paused)

        player.playCurrent()
        player.handleAudioSessionDidBecomeInactive(source: .system, interruptionReason: .default)
        #expect(player.machine.block == .interruption)
        player.pauseCurrent()
        #expect(player.machine.block != .interruption)

        player.send(.stop(.mediaFailed))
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
        player.trackDidEnd(itemID: player.machine.itemID)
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
        player.simulatePlayback(state: .playing)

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
        try await waitUntil { player.playbackState == .playing && !player.machine.activating }

        player.seek(to: 5)
        try await waitUntil { !player.machine.seeking && player.playbackState == .playing }

        let playbackURL = try #require(player.currentTrack?.playbackURL)
        player.narrationPlayer.replaceCurrentItem(with: AVPlayerItem(url: playbackURL))
        #expect(player.narrationPlayer.currentItem != nil)

        player.player.pause()
        try await waitUntil { player.playbackState == .paused && player.narrationPlayer.currentItem == nil }
    }

    @Test func unknownDeactivationDoesNotGrantResumption() async throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()
        player.playCurrent()
        try await waitUntil { player.playbackState == .playing && !player.machine.activating }

        player.player.pause()
        NotificationCenter.default.post(
            name: AVAudioSession.didBecomeInactiveNotification,
            object: AVAudioSession.sharedInstance()
        )
        try await waitUntil { player.playbackState == .paused }
        try await Task.sleep(for: .milliseconds(50))
        #expect(player.machine.block != .interruption)
        player.pauseCurrent()
    }

    @Test func endOfTrackAdvancesEvenWithoutKnownDuration() async throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()
        player.setRepeatMode(.sequential)
        player.playCurrent()
        try await waitUntil { player.playbackState == .playing && !player.machine.activating }

        player.updatePlaybackProgress(duration: 0)
        let currentItem = try #require(player.player.currentItem)
        player.player.pause()
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: currentItem)
        try await Task.sleep(for: .milliseconds(50))
        #expect(player.currentIndex == 1)
        #expect(player.playbackState.wantsPlayback)
        player.pauseCurrent()
    }

    @Test func shortTrackLoopsUntilEndTimer() async throws {
        let player = Self.makePlayer()
        player.makePlayerItem = { _ in AVPlayerItem(url: TestFixtures.silenceMP3URL) }
        try player.prepareDebugPlayback()
        player.setDebugMetadata(currentIndex: 0)
        player.setRepeatMode(.singleTrack)
        let firstSeek = player.machine.seekID
        player.playCurrent()
        try await waitUntil { player.machine.seekID >= firstSeek + 2 }
        #expect(player.currentIndex == 0 && player.playbackState.wantsPlayback)
        player.setSleepTimer(.endOfTrack)
        try await waitUntil { player.sleepTimer == .off && player.playbackState == .paused }
        #expect(player.currentIndex == 0 && player.player.rate == 0)
        #expect(player.keepAliveHandle == nil && player.stallRecoveryTask == nil)
    }

    @Test func duplicateEndAndRemotePauseInvalidateRecovery() async throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()
        player.setRepeatMode(.sequential)
        player.playCurrent()
        try await waitUntil { player.playbackState == .playing }
        let old = try #require(player.player.currentItem)
        let center = NotificationCenter.default
        center.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: old)
        let current = try #require(player.player.currentItem)
        #expect(current !== old && player.currentIndex == 1)
        center.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: old)
        #expect(player.player.currentItem === current && player.playbackState.wantsPlayback)
        center.post(name: AVPlayerItem.playbackStalledNotification, object: current)
        let recovery = try #require(player.stallRecoveryTask)
        player.executeRemote(.pause, receivedAt: 0)
        #expect(recovery.isCancelled)
        #expect(player.stallRecoveryTask == nil && player.stallDeadline == nil && player.keepAliveHandle == nil)
        center.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: current)
        center.post(name: AVPlayerItem.playbackStalledNotification, object: current)
        await recovery.value
        #expect(player.playbackState == .paused && player.player.rate == 0)
        #expect(player.stallRecoveryTask == nil && player.currentIndex == 1)
    }

    @Test func duplicateSessionInactivePreservesResumptionFlag() async throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()
        player.playCurrent()
        try await waitUntil { player.playbackState == .playing && !player.machine.activating }

        player.handleAudioSessionDidBecomeInactive(source: .system, interruptionReason: .default)
        #expect(player.playbackState == .paused)
        #expect(player.machine.session != .active)
        #expect(player.machine.block == .interruption)

        // A second deactivation while already paused must not overwrite the resumption intent.
        player.handleAudioSessionDidBecomeInactive(source: .system, interruptionReason: .default)
        #expect(player.machine.block == .interruption)

        player.handleAudioSessionResumption(shouldResume: true)
        #expect(player.playbackState.wantsPlayback)
        #expect(player.machine.block != .interruption)
        player.pauseCurrent(reason: "testCleanup")
    }

    @Test func zeroPositionLoadSkipsRedundantExactSeek() throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()

        player.loadCurrent(siblings: player.queue, autoPlay: true, resumePosition: 0)
        #expect(!player.machine.seeking)
        player.pauseCurrent(reason: "testCleanup")

        player.loadCurrent(siblings: player.queue, autoPlay: false, resumePosition: 5)
        #expect(player.machine.seeking)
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
        try await waitUntil { player.playbackState == .playing && player.position > 0 && player.keepAliveHandle == nil }
        #expect(player.keepAliveHandle == nil)
        #expect(recorder.ended == recorder.begun)
        player.pauseCurrent(reason: "testCleanup")
    }

    @Test func autoAdvanceReusesActiveSessionAndPublishesActualRate() async throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()
        player.setRepeatMode(.sequential)
        player.playCurrent()
        try await waitUntil { player.playbackState == .playing && !player.machine.activating }
        player.updateNowPlaying()
        #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 1)

        player.trackDidEnd(itemID: player.machine.itemID)
        #expect(player.currentIndex == 1)
        #expect(player.playbackState.wantsPlayback)
        #expect(!player.machine.activating)
        player.player.pause()
        player.syncProgress()
        let rate = MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? NSNumber
        #expect(rate?.doubleValue == 0)
        #expect(player.playbackState == .preparing)
        player.pauseCurrent(reason: "testCleanup")
    }

    @Test func transportPauseDoesNotConfirmRecoveryOrSwallowEnd() async throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()
        player.setRepeatMode(.sequential)
        player.playCurrent()
        try await waitUntil { player.playbackState == .playing }
        let item = try #require(player.player.currentItem)
        player.player.pause()
        _ = player.transition(.rateZero(.background, player.playbackEnvironment))
        _ = player.transition(.recovery(player.machine.recoveryID, output: .waiting, position: player.position,
                                        expired: false, local: true, environment: player.playbackEnvironment))
        player.beginPlaybackKeepAlive(reason: "test")
        player.syncProgress()
        #expect(player.playbackState == .preparing)
        #expect(player.machine.backgroundAttempts == 1)
        #expect(player.machine.stallAttempts == 1)
        #expect(player.keepAliveHandle != nil)
        #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Int == 0)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
        #expect(player.currentIndex == 1)
        player.pauseCurrent()
    }

    @Test func mediaServicesResetRebuildsPlayersAndWaitsForUser() async throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()
        player.playCurrent()
        try await waitUntil { player.playbackState == .playing && !player.machine.activating }
        player.seek(to: 3)
        let previousItem = try #require(player.player.currentItem)

        let primary = player.player
        let narration = player.narrationPlayer
        player.handleMediaServicesLost()
        player.playCurrent()
        player.handleAudioSessionResumption(shouldResume: true)
        #expect(player.playbackState == .paused)
        #expect(player.keepAliveHandle == nil)
        player.handleMediaServicesWereReset()
        #expect(player.player !== primary)
        #expect(player.narrationPlayer !== narration)
        #expect(player.player.currentItem !== previousItem)
        #expect(!player.playbackState.wantsPlayback)
        #expect(abs(player.position - 3) < 0.5)
        try await waitUntil { !player.machine.seeking }
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: previousItem)
        #expect(player.currentIndex == 0 && player.player.rate == 0)
        player.executeRemote(.play, receivedAt: 0)
        try await waitUntil { player.position > 3.1 && player.playbackState == .playing }
        player.pauseCurrent(reason: "testCleanup")
    }

    @Test(arguments: [false, true])
    func waitingWithoutProgressRetriesOnceThenTimesOut(local: Bool) async throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()
        player.stallRecoveryDelays = [.milliseconds(100), .milliseconds(100), .milliseconds(100)]
        let loader = NeverFinishingResourceLoader()
        let url = try #require(URL(string: "wisimi-stall://track.mp3"))
        player.makePlayerItem = { _ in
            let asset = AVURLAsset(url: url)
            asset.resourceLoader.setDelegate(loader, queue: .main)
            return AVPlayerItem(asset: asset)
        }
        if !local {
            let json = #"[{"type":"audio","title":"stream.mp3","hash":"stall-stream","mediaStreamUrl":"wisimi-stall://track.mp3"}]"#
            player.setDebugMetadata(queue: try JSONDecoder().decode([TrackNode].self, from: Data(json.utf8)), currentIndex: 0)
        }
        player.loadCurrent(siblings: player.queue, autoPlay: true)
        let initialItem = try #require(player.player.currentItem)
        try await waitUntil { player.player.timeControlStatus == .waitingToPlayAtSpecifiedRate }
        if !local {
            NotificationCenter.default.post(name: AVPlayerItem.playbackStalledNotification, object: initialItem)
            NotificationCenter.default.post(name: AVPlayerItem.playbackStalledNotification, object: initialItem)
        }
        try await waitUntil { player.machine.stallAttempts == 1 }
        #expect(player.player.currentItem === initialItem)
        try await waitUntil { player.player.currentItem !== initialItem }
        let replacement = player.player.currentItem
        try await waitUntil { player.playbackState == .paused }
        #expect(player.player.currentItem === replacement)
        #expect(player.playbackError == (local ? "本地播放超时，请检查文件后重试" : "网络缓冲超时，请检查网络后重试"))
        #expect(player.keepAliveHandle == nil && player.stallRecoveryTask == nil)
    }

    @Test func interruptionRequiresPositiveRecommendationAndUnchangedRoute() throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()
        player.outputRoute = { .headphones }
        for recommendation in [false, nil] as [Bool?] {
            player.playCurrent()
            player.handleAudioSessionDidBecomeInactive(source: .system, interruptionReason: .default)
            player.handleAudioSessionResumption(shouldResume: recommendation)
            player.handleAudioSessionResumption(shouldResume: true)
            #expect(player.playbackState == .paused)
        }
        player.playCurrent()
        player.handleAudioSessionDidBecomeInactive(source: .system, interruptionReason: .default)
        player.otherAudioPlaying = { true }
        player.handleAudioSessionResumption(shouldResume: true)
        #expect(player.playbackState == .paused && !player.machine.activating)
        player.otherAudioPlaying = { false }
        player.playCurrent()
        player.handleAudioSessionDidBecomeInactive(source: .system, interruptionReason: .routeDisconnected)
        player.handleAudioSessionResumption(shouldResume: true)
        #expect(player.playbackState == .paused)
        player.playCurrent()
        player.handleAudioSessionDidBecomeInactive(source: .system, interruptionReason: .default)
        player.outputRoute = { .speaker }
        player.handleAudioSessionResumption(shouldResume: true)
        #expect(player.playbackState == .paused)
        #expect(!player.machine.activating)
    }

    @Test func routeLossAndRemotePauseCancelPendingPlayback() async throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()
        player.outputRoute = { .headphones }
        player.executeRemote(.play, receivedAt: 0)
        player.outputRoute = { .unknown }
        player.handleRouteChange(previous: .headphones, reason: .oldDeviceUnavailable)
        player.outputRoute = { .speaker }
        player.handleRouteChange(previous: .unknown, reason: .newDeviceAvailable)
        player.handleAudioSessionResumption(shouldResume: true)
        try await Task.sleep(for: .milliseconds(100))
        #expect(player.player.rate == 0 && player.playbackState == .paused)
        player.executeRemote(.play, receivedAt: 0)
        try await waitUntil { player.playbackState == .playing }
        player.handleAudioSessionDidBecomeInactive(source: .system, interruptionReason: .default)
        player.executeRemote(.pause, receivedAt: 0)
        player.handleAudioSessionResumption(shouldResume: true)
        player.executeRemote(.seek(10), receivedAt: 0)
        player.executeRemote(.forward(15), receivedAt: 0)
        #expect(player.position == 25)
        player.executeRemote(.backward(15), receivedAt: 0)
        try await waitUntil { !player.machine.seeking }
        #expect(player.position == 10 && player.playbackState == .paused)
        #expect(player.player.rate == 0 && player.narrationPlayer.currentItem == nil)
    }

    @Test func seekingDoesNotReplenishRecoveryBudget() async throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()
        player.playCurrent()
        try await waitUntil { player.playbackState == .playing }
        _ = player.transition(.rateZero(.background, player.playbackEnvironment))
        _ = player.transition(.recovery(player.machine.recoveryID, output: .waiting, position: player.position,
                                        expired: false, local: true, environment: player.playbackEnvironment))
        player.seek(to: 12)
        player.syncProgress(periodic: true)
        #expect(player.machine.backgroundAttempts == 1 && player.machine.stallAttempts == 1)
        player.handleAudioSessionDidBecomeInactive(source: .system, interruptionReason: .default)
        #expect(player.machine.backgroundAttempts == 1 && player.machine.stallAttempts == 1)
        player.handleAudioSessionResumption(shouldResume: true)
        try await waitUntil { player.position > 12.1 && player.machine.backgroundAttempts == 0 }
        #expect(player.machine.stallAttempts == 0 && player.keepAliveHandle == nil)
        player.pauseCurrent()
    }

    @Test func timerAndInactiveSessionBlockBackgroundRecovery() throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()
        _ = player.transition(.replace(autoPlay: true))
        player.handleRateDidChange(reason: .appBackgrounded)
        #expect(!player.machine.activating && player.playbackState == .paused)
        player.playCurrent()
        player.handleAudioSessionDidBecomeInactive(source: .system, interruptionReason: .default)
        player.setSleepTimer(.deadline(.distantPast))
        player.handleAudioSessionResumption(shouldResume: true)
        #expect(player.playbackState == .paused && player.sleepTimer == .off)
    }

    @Test func diagnosticSnapshotExcludesMediaMetadataAndFreeText() throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()
        let snapshot = player.diagnosticSnapshot()
        #expect(snapshot.contains("source=local"))
        #expect(!snapshot.contains(player.workTitle))
        let title = try #require(player.currentTrack?.title)
        #expect(!snapshot.contains(title))
        #expect(!snapshot.contains("wisimi-playback-check"))
        let error = NSError(domain: "user-private-domain", code: 42, userInfo: [NSLocalizedDescriptionKey: "private"])
        #expect(WorkAudioPlayer.diagnosticError(error) == "domain=other code=42")
        player.syncProgress()
        let before = player.timeline.sequence
        player.timeline.lastSnapshot -= 61
        player.syncProgress(periodic: true)
        let after = player.timeline.sequence
        #expect(after > before)
        player.syncProgress(periodic: true)
        #expect(player.timeline.sequence == after)
    }

    @Test func rateDidChangeHandlesSetRateFailedAndAppBackgrounded() async throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()
        player.playCurrent()
        try await waitUntil { player.playbackState == .playing && !player.machine.activating }

        player.player.pause()
        player.handleRateDidChange(reason: .appBackgrounded)
        #expect(player.playbackState.wantsPlayback)
        #expect(player.machine.backgroundAttempts == 1)
        #expect(player.player.rate > 0)

        player.player.pause()
        player.handleRateDidChange(reason: .appBackgrounded)
        #expect(player.machine.backgroundAttempts == 2)

        // Third appBackgrounded pause exhausts recovery bound and stops with retryable error.
        player.player.pause()
        player.handleRateDidChange(reason: .appBackgrounded)
        #expect(player.playbackState == .paused)
        #expect(player.playbackError == "后台播放被系统暂停，请重试")

        player.playCurrent()
        try await waitUntil { player.playbackState == .playing && !player.machine.activating }
        player.player.pause()
        player.handleRateDidChange(reason: .setRateFailed)
        #expect(player.playbackState == .paused)
        #expect(player.playbackError == "本地媒体无法播放，请检查文件后重试")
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

    @Test func reloadAtNonZeroResumePositionPreservesFullThirdStageWindow() async throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()
        player.stallRecoveryDelays = [.milliseconds(100), .milliseconds(100), .seconds(3)]
        let loader = NeverFinishingResourceLoader()
        let url = try #require(URL(string: "wisimi-reload-window://track.mp3"))
        player.makePlayerItem = { _ in
            let asset = AVURLAsset(url: url)
            asset.resourceLoader.setDelegate(loader, queue: .main)
            return AVPlayerItem(asset: asset)
        }
        let json = #"[{"type":"audio","title":"stream.mp3","hash":"stall-resume","duration":60,"mediaStreamUrl":"wisimi-reload-window://track.mp3"}]"#
        player.setDebugMetadata(queue: try JSONDecoder().decode([TrackNode].self, from: Data(json.utf8)), currentIndex: 0)
        player.loadCurrent(siblings: player.queue, autoPlay: true, resumePosition: 15)
        let initialItem = try #require(player.player.currentItem)

        try await waitUntil { player.player.currentItem !== initialItem }
        #expect(player.position == 15)
        #expect(player.playbackState == .preparing)

        // At 1.5s after reload, third-stage 3s window must NOT be clamped to 1s.
        try await Task.sleep(for: .milliseconds(1500))
        #expect(player.playbackState == .preparing)
        #expect(player.playbackError == nil)

        try await waitUntil { player.playbackState == .paused }
        #expect(player.playbackError == "网络缓冲超时，请检查网络后重试")
    }

    @Test func activatingSessionSurvivesQueueRemovalLocalRemovalAndTrackEnd() async throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()
        player.setRepeatMode(.sequential)

        // 1. removeQueueItem during activation must re-activate cleanly instead of pausing with .inactive
        player.playCurrent()
        #expect(player.machine.activating)
        let firstID = try #require(player.currentQueueItem?.id)
        player.removeQueueItem(id: firstID)
        #expect(player.playbackState.wantsPlayback)
        #expect(player.machine.block == nil)
        try await waitUntil { player.playbackState == .playing && !player.machine.activating }
        player.pauseCurrent(reason: "testCleanup")

        // 2. removeLocalWorkFromPlayback during activation must re-activate cleanly
        let localID = UUID()
        let audioURL = try #require(player.currentTrack?.playbackURL)
        let localJSON = """
        [{"type":"audio","title":"local-1.caf","hash":"l1","duration":30,"mediaStreamUrl":"\(audioURL.absoluteString)"}]
        """
        let onlineJSON = """
        [{"type":"audio","title":"online-2.caf","hash":"o2","duration":30,"mediaStreamUrl":"\(audioURL.absoluteString)"}]
        """
        let localTrack = try JSONDecoder().decode([TrackNode].self, from: Data(localJSON.utf8))[0]
        let onlineTrack = try JSONDecoder().decode([TrackNode].self, from: Data(onlineJSON.utf8))[0]
        player.replaceQueue([
            PlaybackQueueItem(track: localTrack, siblings: [localTrack], workReference: .local(localID), workTitle: "Local", circleName: "", coverURL: nil),
            PlaybackQueueItem(track: onlineTrack, siblings: [onlineTrack], workReference: .asmrOne(888), workTitle: "Online", circleName: "", coverURL: nil)
        ], currentIndex: 0, syncContext: true)
        player.loadCurrent(siblings: [localTrack], autoPlay: true)
        #expect(player.machine.activating)
        player.removeLocalWorkFromPlayback(localID, trackID: localTrack.id)
        #expect(player.playbackState.wantsPlayback)
        #expect(player.currentTrack?.id == onlineTrack.id)
        try await waitUntil { player.playbackState == .playing && !player.machine.activating }
        player.pauseCurrent(reason: "testCleanup")

        // 3. trackDidEnd during activation in sequential & singleTrack modes must not pause with .inactive
        try player.prepareDebugPlayback()
        player.setRepeatMode(.sequential)
        player.playCurrent()
        #expect(player.machine.activating)
        player.trackDidEnd(itemID: player.machine.itemID)
        #expect(player.currentIndex == 1 && player.playbackState.wantsPlayback)
        try await waitUntil { player.playbackState == .playing && !player.machine.activating }
        player.pauseCurrent(reason: "testCleanup")

        try player.prepareDebugPlayback()
        player.setDebugMetadata(currentIndex: 0)
        player.setRepeatMode(.singleTrack)
        player.playCurrent()
        #expect(player.machine.activating)
        player.trackDidEnd(itemID: player.machine.itemID)
        #expect(player.currentIndex == 0 && player.playbackState.wantsPlayback)
        try await waitUntil { player.playbackState == .playing && !player.machine.activating }
        player.pauseCurrent(reason: "testCleanup")
    }

    @Test func otherAudioPlayingSkipsNarrationWithoutKillingMainPlayback() async throws {
        let suite = "OccupiedMix-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("wisimi-occupied-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let settings = AINarrationSettings(defaults: defaults)
        settings.model = .edge
        let stubProvider = StubPrefetchTTSProvider()
        let coordinator = TTSCoordinator(edge: stubProvider, cacheDirectory: cacheDir)
        let source = WorkSource(client: makeStubClient(), library: .shared)
        let player = WorkAudioPlayer(source: source, narrationSettings: settings, synthesis: coordinator)
        try player.prepareDebugPlayback()
        await player.loadTask?.value

        player.otherAudioPlaying = { true }
        settings.isEnabled = true
        player.setSubtitleState(lines: [SubtitleLine(start: 0, end: 30, text: "环境混音中")], sources: [.original], active: .original)
        player.setCurrentSubtitleIndex(0)

        player.playCurrent()
        try await waitUntil { player.playbackState == .playing && !player.machine.activating }
        player.syncNarration()
        try await waitUntil { !stubProvider.requestedTexts.isEmpty }
        try await Task.sleep(for: .milliseconds(50))

        #expect(player.playbackState == .playing)
        #expect(player.narrationPlayer.currentItem == nil)
        #expect(player.narrationState == .enabled)

        // Single-track repeat and sequential auto-advance must also remain playing while occupied
        player.setRepeatMode(.singleTrack)
        player.trackDidEnd(itemID: player.machine.itemID)
        #expect(player.playbackState.wantsPlayback)
        try await waitUntil { !player.machine.seeking }

        player.setRepeatMode(.sequential)
        player.trackDidEnd(itemID: player.machine.itemID)
        #expect(player.currentIndex == 1 && player.playbackState.wantsPlayback)
        player.pauseCurrent(reason: "testCleanup")
    }

    @Test func hungSeekAfterStablePlaybackMonitorsReloadsAndTimesOut() async throws {
        let player = Self.makePlayer()
        try player.prepareDebugPlayback()
        player.stallRecoveryDelays = [.milliseconds(100), .milliseconds(100), .milliseconds(100)]

        // Build a ~60s 44.1kHz Int16 WAV (~5.3MB) so AVPlayer starts playback from 0..1.5MB and stalls on far seek
        let sampleRate = 44_100.0
        let totalFrames = AVAudioFrameCount(sampleRate * 60)
        let tempWAV = FileManager.default.temporaryDirectory.appendingPathComponent("wisimi-seek-stall-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tempWAV) }
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames))
        buffer.frameLength = totalFrames
        try AVAudioFile(
            forWriting: tempWAV,
            settings: format.settings,
            commonFormat: .pcmFormatInt16,
            interleaved: true
        ).write(from: buffer)
        let audioData = try Data(contentsOf: tempWAV)

        let loader = SeekStallingResourceLoader(data: audioData, contentType: AVFileType.wav.rawValue)
        let url = try #require(URL(string: "wisimi-seek-stall://track.wav"))
        player.makePlayerItem = { _ in
            let asset = AVURLAsset(url: url)
            asset.resourceLoader.setDelegate(loader, queue: .main)
            return AVPlayerItem(asset: asset)
        }
        let json = #"[{"type":"audio","title":"long.wav","hash":"seek-stall","duration":60,"mediaStreamUrl":"wisimi-seek-stall://track.wav"}]"#
        player.setDebugMetadata(queue: try JSONDecoder().decode([TrackNode].self, from: Data(json.utf8)), currentIndex: 0)
        player.loadCurrent(siblings: player.queue, autoPlay: true)
        let initialItem = try #require(player.player.currentItem)

        try await waitUntil { player.playbackState == .playing && player.position > 0.1 }
        player.seek(to: 50)
        #expect(player.machine.seeking)
        #expect(player.stallRecoveryTask != nil)

        // First two recovery steps trigger reload of AVPlayerItem, then final timeout stops playback
        try await waitUntil { player.player.currentItem !== initialItem }
        try await waitUntil { player.playbackState == .paused }
        #expect(player.playbackError == "网络缓冲超时，请检查网络后重试")
        #expect(player.keepAliveHandle == nil && player.stallRecoveryTask == nil)
    }

    @Test func usbAndOtherRouteDisconnectionsPausePlayback() throws {
        #expect(PlaybackRoute(ports: [.usbAudio]) == .headphones)
        #expect(PlaybackRoute(ports: [.headsetMic]) == .headphones)
        #expect(PlaybackRoute(ports: [.airPlay]) == .other)
        #expect(PlaybackRoute(ports: [.carAudio]) == .other)
        #expect(PlaybackRoute(ports: [.lineOut]) == .other)
        #expect(PlaybackRoute(ports: [.builtInSpeaker]) == .speaker)
        #expect(PlaybackRoute(ports: []) == .unknown)

        let player = Self.makePlayer()
        try player.prepareDebugPlayback()
        player.outputRoute = { .other }
        player.playCurrent()
        _ = player.transition(.activation(player.machine.activationID, success: true, player.playbackEnvironment))
        #expect(player.playbackState.wantsPlayback)

        player.outputRoute = { .speaker }
        player.handleRouteChange(previous: .other, reason: .oldDeviceUnavailable)
        #expect(player.playbackState == .paused && player.machine.block == .disconnected)

        // Interruption while on .other followed by fallback to .speaker blocks resumption
        player.outputRoute = { .other }
        player.playCurrent()
        _ = player.transition(.activation(player.machine.activationID, success: true, player.playbackEnvironment))
        player.handleAudioSessionDidBecomeInactive(source: .system, interruptionReason: .default)
        player.outputRoute = { .speaker }
        player.handleAudioSessionResumption(shouldResume: true)
        #expect(player.playbackState == .paused && player.machine.block == .disconnected)
    }

    @Test func repeatTrackAndPausedFirstMonitorAcquireAndReleaseKeepAlive() async throws {
        final class Recorder: @unchecked Sendable {
            var nextToken: PlaybackKeepAliveController.Token = 1
            var begunReasons: [String] = []
            var begunTokens: [PlaybackKeepAliveController.Token] = []
            var endedTokens: [PlaybackKeepAliveController.Token] = []
        }

        let recorder = Recorder()
        let player = Self.makePlayer()
        player.keepAliveController = PlaybackKeepAliveController(
            begin: { name, _ in
                let token = recorder.nextToken
                recorder.nextToken += 1
                recorder.begunReasons.append(name)
                recorder.begunTokens.append(token)
                return token
            },
            end: { token in
                recorder.endedTokens.append(token)
            }
        )

        try player.prepareDebugPlayback()
        player.setDebugMetadata(currentIndex: 0)
        player.setRepeatMode(.singleTrack)
        player.playCurrent()
        try await waitUntil { player.playbackState == .playing && player.keepAliveHandle == nil }

        // .repeatTrack acquires bounded keep-alive and releases once forward playback resumes
        player.trackDidEnd(itemID: player.machine.itemID)
        #expect(recorder.begunReasons.contains("WisimiPlayback.repeatTrack"))
        try await waitUntil { !player.machine.seeking && player.keepAliveHandle == nil }

        // Paused-first .monitor must NOT block subsequent .waiting / .stalled keep-alive acquisition
        player.player.pause()
        _ = player.send(.rateZero(.other, player.playbackEnvironment))
        #expect(player.stallDeadline != nil && player.keepAliveHandle == nil)
        let currentItem = try #require(player.player.currentItem)
        NotificationCenter.default.post(name: AVPlayerItem.playbackStalledNotification, object: currentItem)
        #expect(recorder.begunReasons.contains("WisimiPlayback.playbackStalled"))
        #expect(player.keepAliveHandle != nil)

        player.playCurrent()
        try await waitUntil { player.keepAliveHandle == nil }
        #expect(recorder.endedTokens == recorder.begunTokens)
        player.pauseCurrent(reason: "testCleanup")
    }

    @Test func narrationAsyncGateFailureRestoresStateAndRetriesOnResume() async throws {
        let suite = "WSM86-Gate-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisimi-wsm86-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let settings = AINarrationSettings(defaults: defaults)
        settings.model = .edge
        let speech = KeyedSpeechStub()
        let coordinator = TTSCoordinator(edge: speech, cacheDirectory: cacheDir)
        let player = WorkAudioPlayer(
            source: WorkSource(client: makeStubClient(), library: .shared),
            narrationSettings: settings,
            synthesis: coordinator
        )
        try player.prepareDebugPlayback()
        await player.loadTask?.value
        player.player.replaceCurrentItem(with: nil)
        await Task.yield()
        defer {
            speech.resumeAll()
        }
        settings.isEnabled = true

        func activateSingleCue(_ text: String, start: TimeInterval, end: TimeInterval, duration: TimeInterval) {
            player.setSubtitleState(lines: [SubtitleLine(start: start, end: end, text: text)], sources: [.original], active: .original)
            player.setCurrentSubtitleIndex(0)
            player.simulatePlayback(position: start + 1, duration: duration, state: .playing)
        }

        // 1. Async completion while !isOutputPlaying restores .enabled and retries once output resumes.
        speech.shouldSuspend = true
        player.isOutputPlaying = { _ in false }
        activateSingleCue("输出暂停后恢复", start: 0, end: 8, duration: 30)
        player.syncNarration()
        try await waitUntil { speech.hasPending(for: "输出暂停后恢复") }
        #expect(player.narrationState == .preparing)

        speech.resume(for: "输出暂停后恢复")
        try await waitUntil { player.narrationTask == nil }
        #expect(player.narrationState == .enabled)
        #expect(player.narrationPlayer.currentItem == nil)
        #expect(player.lastNarrationID == nil)
        #expect(player.lastNarrationWindow == nil)

        player.isOutputPlaying = { _ in true }
        player.syncNarration()
        try await waitUntil { player.narrationPlayer.currentItem != nil }
        #expect(player.narrationState == .enabled)
        #expect(speech.requests.count == 1)

        // 2. Async completion while playbackState != .playing restores .enabled and retries once .playing returns.
        player.stopNarration(clearLast: true)
        speech.shouldSuspend = true
        activateSingleCue("缓冲降级后恢复", start: 8, end: 16, duration: 30)
        player.syncNarration()
        try await waitUntil { speech.hasPending(for: "缓冲降级后恢复") }
        #expect(player.narrationState == .preparing)

        player.isOutputPlaying = { _ in false }
        player.simulatePlayback(position: 9, duration: 30, state: .preparing)
        speech.resume(for: "缓冲降级后恢复")
        try await waitUntil { player.narrationTask == nil }
        #expect(player.narrationState == .enabled)
        #expect(player.lastNarrationID == nil)

        player.isOutputPlaying = { _ in true }
        player.simulatePlayback(position: 9, duration: 30, state: .playing)
        player.syncNarration()
        try await waitUntil { player.narrationPlayer.currentItem != nil }
        #expect(player.narrationState == .enabled)
        #expect(speech.requests.count == 2)

        // 3. Async completion after position passes effectiveCutoff restores .enabled without sticking.
        player.stopNarration(clearLast: true)
        speech.shouldSuspend = true
        activateSingleCue("超时后不卡死", start: 16, end: 22, duration: 22)
        player.syncNarration()
        try await waitUntil { speech.hasPending(for: "超时后不卡死") }
        #expect(player.narrationState == .preparing)

        player.updatePlaybackProgress(position: 22.1)
        speech.resume(for: "超时后不卡死")
        try await waitUntil { player.narrationTask == nil }
        #expect(player.narrationState == .enabled)
        #expect(player.narrationPlayer.currentItem == nil)
        #expect(player.lastNarrationID == nil)

        // 4. Async completion when send(.narration) returns .none (occupied) restores .enabled and retries when clear.
        player.stopNarration(clearLast: true)
        speech.shouldSuspend = true
        player.otherAudioPlaying = { true }
        activateSingleCue("他音频占用后恢复", start: 22, end: 26, duration: 30)
        player.syncNarration()
        try await waitUntil { speech.hasPending(for: "他音频占用后恢复") }
        #expect(player.narrationState == .preparing)

        speech.resume(for: "他音频占用后恢复")
        try await waitUntil { player.narrationTask == nil }
        #expect(player.narrationState == .enabled)
        #expect(player.narrationPlayer.currentItem == nil)
        #expect(player.lastNarrationID == nil)

        player.otherAudioPlaying = { false }
        player.syncNarration()
        try await waitUntil { player.narrationPlayer.currentItem != nil }
        #expect(player.narrationState == .enabled)
        #expect(speech.requests.count == 4)

        // 5. Async completion when send(.narration) pauses for unsafe route restores .enabled instead of .preparing.
        player.pauseCurrent(reason: "resetRoute")
        speech.shouldSuspend = true
        player.outputRoute = { .headphones }
        activateSingleCue("路由断开重置状态", start: 26, end: 30, duration: 30)
        player.syncNarration()
        try await waitUntil { speech.hasPending(for: "路由断开重置状态") }
        #expect(player.narrationState == .preparing)

        player.outputRoute = { .speaker }
        speech.resume(for: "路由断开重置状态")
        try await waitUntil { player.narrationTask == nil }
        #expect(player.playbackState == .paused)
        #expect(player.machine.block == .disconnected)
        #expect(player.narrationState == .enabled)
        #expect(player.lastNarrationID == nil)

        // 6. Calling syncNarration during buffering while synthesis is preparing cancels cleanly and retries on play.
        player.outputRoute = { .headphones }
        speech.shouldSuspend = true
        activateSingleCue("缓冲取消后恢复", start: 30, end: 36, duration: 36)
        player.syncNarration()
        try await waitUntil { speech.hasPending(for: "缓冲取消后恢复") }
        #expect(player.narrationState == .preparing)

        player.simulatePlayback(position: 31, duration: 36, state: .preparing)
        player.syncNarration()
        #expect(player.narrationTask == nil)
        #expect(player.narrationState == .enabled)
        #expect(player.lastNarrationID == nil)
        speech.shouldSuspend = false
        speech.resume(for: "缓冲取消后恢复")

        player.simulatePlayback(position: 31, duration: 36, state: .playing)
        player.syncNarration()
        try await waitUntil { player.narrationPlayer.currentItem != nil }
        #expect(player.narrationState == .enabled)

        player.pauseCurrent(reason: "testCleanup")
    }

    @Test func sequentialQueueEndRewindsAndReplaysWithoutTransportTimeout() async throws {
        let player = Self.makePlayer()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisimi-wsm87-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        func makeCAF(name: String, seconds: Double) throws -> URL {
            let url = tempDir.appendingPathComponent(name)
            let sampleRate = 8000.0
            let frames = AVAudioFrameCount(sampleRate * seconds)
            let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1))
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buffer.frameLength = frames
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
            return url
        }

        let track1URL = try makeCAF(name: "01.caf", seconds: 0.4)
        let track2URL = try makeCAF(name: "02.caf", seconds: 2.0)
        let json = """
        [
          {"type":"audio","title":"01.caf","hash":"seq-1","duration":0.4,"mediaStreamUrl":"\(track1URL.absoluteString)"},
          {"type":"audio","title":"02.caf","hash":"seq-2","duration":2.0,"mediaStreamUrl":"\(track2URL.absoluteString)"}
        ]
        """
        let tracks = try JSONDecoder().decode([TrackNode].self, from: Data(json.utf8))

        // 1. Multi-track sequential queue reaching .queueEnd restarts from track 0 at 0s cleanly.
        player.setDebugMetadata(queue: tracks, workTitle: "顺序队尾测试", circleName: "Wisimi")
        player.setRepeatMode(.sequential)
        player.loadCurrent(siblings: tracks, autoPlay: true)
        try await waitUntil({ player.currentIndex == 1 && player.playbackState == .playing }, maxAttempts: 1500)
        // Seek close to end of track 2 so natural didPlayToEndTimeNotification triggers .queueEnd.
        player.seek(to: 1.7)
        try await waitUntil({ player.machine.block == .queueEnd && player.playbackState == .paused }, maxAttempts: 1500)
        #expect(player.currentIndex == 1)
        #expect(player.position >= 1.5)

        player.playCurrent()
        try await waitUntil({
            player.currentIndex == 0 && player.playbackState == .playing && player.position > 0.05
        }, maxAttempts: 1500)
        #expect(player.machine.block == nil)
        #expect(player.playbackError == nil)

        // 2. Seeking away while at .queueEnd resumes from the seek position instead of resetting to track 0.
        try await waitUntil({ player.currentIndex == 1 && player.playbackState == .playing }, maxAttempts: 1500)
        player.seek(to: 1.7)
        try await waitUntil({ player.machine.block == .queueEnd && player.playbackState == .paused }, maxAttempts: 1500)
        player.seek(to: 0.4)
        #expect(player.machine.block == .user)
        try await waitUntil({ !player.machine.seeking }, maxAttempts: 1500)
        player.playCurrent()
        try await waitUntil({ player.playbackState == .playing && player.position >= 0.4 }, maxAttempts: 1500)
        #expect(player.currentIndex == 1)
        #expect(player.playbackError == nil)
        player.pauseCurrent(reason: "testCleanup")

        // 3. Single-track sequential queue reaching .queueEnd rewinds to 0s and plays past 1s without .transport stop.
        let singleTrack = [tracks[1]]
        player.setDebugMetadata(queue: singleTrack, currentIndex: 0)
        player.loadCurrent(siblings: singleTrack, autoPlay: true)
        try await waitUntil({ player.playbackState == .playing && !player.machine.activating }, maxAttempts: 1500)
        player.seek(to: 1.7)
        try await waitUntil({ player.machine.block == .queueEnd && player.playbackState == .paused }, maxAttempts: 1500)

        player.playCurrent()
        try await waitUntil({ player.playbackState == .playing && !player.machine.seeking }, maxAttempts: 1500)
        try await waitUntil({ player.position >= 1.2 && player.playbackState == .playing }, maxAttempts: 1500)
        #expect(player.currentIndex == 0)
        #expect(player.machine.block == nil)
        #expect(player.playbackError == nil)
        player.pauseCurrent(reason: "testCleanup")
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

private final class SeekStallingResourceLoader: NSObject, AVAssetResourceLoaderDelegate {
    private let data: Data
    private let contentType: String
    private var heldRequests: [AVAssetResourceLoadingRequest] = []

    init(data: Data, contentType: String) {
        self.data = data
        self.contentType = contentType
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        if let info = loadingRequest.contentInformationRequest {
            info.contentType = contentType
            info.contentLength = Int64(data.count)
            info.isByteRangeAccessSupported = true
        }
        guard let dataRequest = loadingRequest.dataRequest else {
            loadingRequest.finishLoading()
            return true
        }
        let offset = Int(dataRequest.requestedOffset)
        let requestedEnd = dataRequest.requestsAllDataToEndOfResource
            ? data.count
            : min(data.count, offset + dataRequest.requestedLength)
        if offset >= data.count - 8_192 {
            if offset < requestedEnd {
                dataRequest.respond(with: data.subdata(in: offset..<requestedEnd))
            }
            loadingRequest.finishLoading()
            return true
        }
        if offset >= 1_500_000 {
            heldRequests.append(loadingRequest)
            return true
        }
        let chunkEnd = min(requestedEnd, 1_500_000)
        if offset < chunkEnd {
            dataRequest.respond(with: data.subdata(in: offset..<chunkEnd))
        }
        if chunkEnd >= requestedEnd {
            loadingRequest.finishLoading()
        } else {
            heldRequests.append(loadingRequest)
        }
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        heldRequests.removeAll { $0 === loadingRequest }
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

@MainActor
private final class KeyedSpeechStub: TTSProviderSynthesizing {
    var requests: [TTSSynthesisRequest] = []
    var shouldSuspend = false
    private var pendingByText: [String: CheckedContinuation<Void, Never>] = [:]

    func hasPending(for text: String) -> Bool {
        pendingByText[text] != nil
    }

    func resume(for text: String) {
        pendingByText.removeValue(forKey: text)?.resume()
    }

    func resumeAll() {
        let continuations = Array(pendingByText.values)
        pendingByText.removeAll()
        for continuation in continuations {
            continuation.resume()
        }
    }

    func synthesize(_ request: TTSSynthesisRequest, to outputURL: URL) async throws {
        requests.append(request)
        if shouldSuspend {
            await withCheckedContinuation { continuation in
                pendingByText[request.text] = continuation
            }
        }
        try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contentsOf: TestFixtures.silenceMP3URL).write(to: outputURL, options: .atomic)
    }
}
