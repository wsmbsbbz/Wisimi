import SwiftUI
import WisimiCore

struct PlayerView: View {
    let player: WorkAudioPlayer
    let openWorkDetail: () -> Void
    @State private var isShowingSubtitles = false
    @State private var isShowingVideoFullscreen = false
    @State private var isAISettingsPresented = false
    @State private var isMissingSubtitleAlertPresented = false
    @State private var isQueueSheetPresented = false
    @State private var subtitleSheetContext: AISubtitleSheetContext?
    @State private var enableNarrationOnSubtitleSubmit = false
    @State private var aiSubtitles = AISubtitleStore.shared
    @State private var paletteStore = AmbientArtworkPaletteStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if player.currentTrack?.isVideo == true && !isShowingSubtitles {
                    PlayerVideoContent(player: player, isFullscreen: isShowingVideoFullscreen) {
                        isShowingVideoFullscreen = true
                    }
                } else {
                    PlayerMainContent(
                        player: player,
                        isShowingSubtitles: $isShowingSubtitles,
                        palette: paletteStore.currentPalette,
                        onImageLoaded: { url, image in
                            paletteStore.ingestImage(image, for: url)
                        },
                        openWorkDetail: openWorkDetail,
                        openSubtitleSheet: { mode in
                            openSubtitleSheet(forcedMode: mode, enableNarrationAfterSubmit: false)
                        }
                    )
                }
            }
            .frame(maxWidth: .infinity)
            .frame(maxHeight: .infinity)
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 12)

            PlayerTransport(
                player: player,
                palette: paletteStore.currentPalette,
                onNarrationTap: handleNarrationButtonTap,
                openAISettings: { isAISettingsPresented = true },
                openSubtitleSheet: player.canGenerateSubtitles ? {
                    openSubtitleSheet(forcedMode: .transcribeAudio, enableNarrationAfterSubmit: false)
                } : nil,
                openQueueSheet: { isQueueSheetPresented = true }
            )
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
        .background {
            AmbientArtworkBackdrop(palette: paletteStore.currentPalette)
        }
        .task(id: player.coverURL) {
            paletteStore.loadPalette(for: player.coverURL)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { player.stopIfSleepTimerExpired() }
        }
        .fullScreenCover(isPresented: $isShowingVideoFullscreen) {
            VideoFullscreenView(
                player: player,
                palette: paletteStore.currentPalette,
                onNarrationTap: {
                    if !player.subtitles.isEmpty || player.isNarrationEnabled {
                        player.toggleNarration()
                    } else {
                        isShowingVideoFullscreen = false
                        handleNarrationButtonTap()
                    }
                },
                openAISettings: {
                    isShowingVideoFullscreen = false
                    isAISettingsPresented = true
                },
                openSubtitleSheet: player.canGenerateSubtitles ? {
                    isShowingVideoFullscreen = false
                    openSubtitleSheet(forcedMode: .transcribeAudio, enableNarrationAfterSubmit: false)
                } : nil
            )
        }
        .onChange(of: player.currentTrack?.isVideo) {
            if player.currentTrack?.isVideo != true { isShowingVideoFullscreen = false }
        }
        .sheet(item: $subtitleSheetContext) { context in
            AISubtitleSheet(context: context, store: aiSubtitles) {
                if enableNarrationOnSubtitleSubmit {
                    player.setNarrationEnabled(true)
                    isShowingSubtitles = true
                }
                enableNarrationOnSubtitleSubmit = false
            }
            .presentationDetents([.large])
        }
        .sheet(isPresented: $isAISettingsPresented) {
            AISettingsSheet(narrationSettings: player.narrationSettings)
                .presentationDetents([.large])
        }
        .sheet(isPresented: $isQueueSheetPresented) {
            PlayerQueueSheet(player: player, palette: paletteStore.currentPalette)
        }
        .alert("当前音轨暂无字幕", isPresented: $isMissingSubtitleAlertPresented) {
            if player.canGenerateSubtitles {
                Button("生成 AI 字幕并开启旁白") {
                    openSubtitleSheet(forcedMode: .transcribeAudio, enableNarrationAfterSubmit: true)
                }
                Button("取消", role: .cancel) {}
            } else {
                Button("前往作品详情", action: openWorkDetail)
                Button("好", role: .cancel) {}
            }
        } message: {
            if player.canGenerateSubtitles {
                Text("AI 语音旁白需要字幕内容。是否为当前音轨生成 AI 字幕？")
            } else {
                Text("在线音轨未提供内置字幕，下载至「本地」后即可生成 AI 字幕并开启语音旁白。")
            }
        }
        .navigationTitle("播放器")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            #if DEBUG
            let screen = ProcessInfo.processInfo.environment["WISIMI_DEBUG_SCREEN"]
            if screen == "narration" || screen == "ai-subtitle" || screen == "ai-subtitle-live" {
                isShowingSubtitles = true
            }
            #endif
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                PlayerToolbarTitle(circleName: player.circleName)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    isShowingSubtitles.toggle()
                } label: {
                    Label(
                        Self.subtitleToggleTitle(isShowingSubtitles: isShowingSubtitles),
                        systemImage: Self.subtitleToggleIcon(isShowingSubtitles: isShowingSubtitles)
                    )
                }
                .accessibilityIdentifier(ToolbarAccessibility.subtitlesIdentifier)
            }
            ToolbarItem(placement: .topBarTrailing) {
                PlayerToolbarOptionsMenu(
                    player: player,
                    openWorkDetail: openWorkDetail,
                    openAISettings: { isAISettingsPresented = true }
                )
            }
        }
        .preferredColorScheme(.dark)
    }

    enum ToolbarAccessibility {
        static let titleIdentifier = "player-toolbar-title"
        static let subtitlesIdentifier = "player-subtitles"
        static let optionsIdentifier = "player-options-menu"
        static let optionsLabel = "播放选项"
    }

    static func subtitleToggleTitle(isShowingSubtitles: Bool) -> String {
        isShowingSubtitles ? "返回画面" : "字幕"
    }

    static func subtitleToggleIcon(isShowingSubtitles: Bool) -> String {
        isShowingSubtitles ? "rectangle.on.rectangle" : "captions.bubble"
    }

    private func handleNarrationButtonTap() {
        if player.isNarrationEnabled {
            player.setNarrationEnabled(false)
            return
        }
        if !player.subtitles.isEmpty {
            player.setNarrationEnabled(true)
            return
        }
        if let localWorkID = player.workReference?.localID,
           let track = player.currentTrack,
           aiSubtitles.matchingUnfinishedJob(localWorkID: localWorkID, track: track) != nil {
            withAnimation(.easeOut(duration: 0.2)) {
                isShowingSubtitles = true
            }
            return
        }
        isMissingSubtitleAlertPresented = true
    }

    private func openSubtitleSheet(forcedMode: AISubtitleTaskMode, enableNarrationAfterSubmit: Bool) {
        guard let localWorkID = player.workReference?.localID,
              let track = player.currentTrack,
              track.playbackURL != nil else { return }
        enableNarrationOnSubtitleSubmit = enableNarrationAfterSubmit
        let candidate = AISubtitleCandidate(
            track: track,
            existingSubtitleURL: player.currentTrackMatchingSubtitleURL,
            aiRecord: aiSubtitles.record(localWorkID: localWorkID, track: track)
        )
        subtitleSheetContext = AISubtitleSheetContext(
            localWorkID: localWorkID,
            workTitle: player.workTitle,
            candidates: [candidate],
            preselectedTrackIDs: [track.id],
            isBatchMode: false,
            forcedMode: forcedMode
        )
    }
}

struct PlayerToolbarTitle: View {
    let circleName: String

    var displayTitle: String {
        let trimmed = circleName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "播放器" : trimmed
    }

    var body: some View {
        VStack(spacing: 1) {
            Text("正在播放")
                .font(.caption2.weight(.medium))
                .foregroundStyle(Color.white.opacity(0.55))
                .lineLimit(1)
            Text(displayTitle)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color(RGBColor.foregroundLight))
                .lineLimit(1)
                .allowsTightening(true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(PlayerView.ToolbarAccessibility.titleIdentifier)
    }
}

struct PlayerToolbarOptionsMenu: View {
    let player: WorkAudioPlayer
    let openWorkDetail: () -> Void
    let openAISettings: () -> Void

    var body: some View {
        Menu {
            Section("循环模式") {
                ForEach(PlaybackRepeatMode.allCases) { mode in
                    Button {
                        player.setRepeatMode(mode)
                    } label: {
                        if player.repeatMode == mode {
                            Label(mode.displayName, systemImage: "checkmark")
                        } else {
                            Label(mode.displayName, systemImage: mode.systemImageName)
                        }
                    }
                }
            }
            .disabled(player.currentTrack == nil)

            Section("睡眠定时器") {
                ForEach([15, 30, 60], id: \.self) { minutes in
                    Button("\(minutes) 分钟后停止") {
                        player.setSleepTimer(.deadline(.now.addingTimeInterval(Double(minutes) * 60)))
                    }
                }
                Button("本曲结束时停止") { player.setSleepTimer(.endOfTrack) }
                if player.sleepTimer != .off {
                    Button("取消定时", role: .destructive) { player.setSleepTimer(.off) }
                }
            }
            .disabled(player.currentTrack == nil)

            Section {
                Button("作品详情", systemImage: "info.circle", action: openWorkDetail)
                Button("AI 设置", systemImage: "sparkles", action: openAISettings)
            }
        } label: {
            Image(systemName: Self.iconName(repeatMode: player.repeatMode, sleepTimer: player.sleepTimer))
        }
        .accessibilityLabel(PlayerView.ToolbarAccessibility.optionsLabel)
        .accessibilityValue(Self.accessibilityStatus(repeatMode: player.repeatMode, sleepTimer: player.sleepTimer))
        .accessibilityIdentifier(PlayerView.ToolbarAccessibility.optionsIdentifier)
    }

    static func iconName(repeatMode: PlaybackRepeatMode, sleepTimer: SleepTimer) -> String {
        if sleepTimer != .off { return "moon.zzz.fill" }
        if repeatMode == .singleTrack { return "repeat.1" }
        return "ellipsis"
    }

    static func accessibilityStatus(repeatMode: PlaybackRepeatMode, sleepTimer: SleepTimer) -> String {
        let timerDescription = switch sleepTimer {
        case .off: "未定时"
        case .endOfTrack: "本曲结束时停止"
        case .deadline(let deadline): "将在 \(deadline.formatted(date: .omitted, time: .shortened)) 停止"
        }
        return "\(repeatMode.displayName)，\(timerDescription)"
    }
}
