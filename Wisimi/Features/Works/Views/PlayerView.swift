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
                VStack(spacing: 1) {
                    Text("正在播放")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Color.white.opacity(0.55))
                    Text(player.circleName.isEmpty ? "播放器" : player.circleName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(RGBColor.foregroundLight))
                        .lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    isShowingSubtitles.toggle()
                } label: {
                    Label(isShowingSubtitles ? "返回画面" : "字幕", systemImage: isShowingSubtitles ? "rectangle.on.rectangle" : "captions.bubble")
                }
                .accessibilityIdentifier("player-subtitles")
            }
            ToolbarItem(placement: .topBarTrailing) {
                PlaybackOptionsMenu(player: player)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: openWorkDetail) {
                    Label("作品详情", systemImage: "info.circle")
                }
            }
        }
        .preferredColorScheme(.dark)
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
