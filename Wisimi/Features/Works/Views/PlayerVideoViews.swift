import SwiftUI
import WisimiCore

struct PlayerVideoContent: View {
    let player: WorkAudioPlayer
    let isFullscreen: Bool
    let openFullscreen: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Group {
                if isFullscreen {
                    Color.black
                } else {
                    VideoSurface(player: player.player)
                }
            }
            .clipShape(.rect(cornerRadius: 16))
            .overlay(alignment: .bottom) {
                VideoSubtitleOverlay(player: player)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 58)
            }
            .overlay(alignment: .bottomTrailing) {
                Button(action: openFullscreen) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .foregroundStyle(Color(RGBColor.foregroundLight))
                        .padding(12)
                        .background(.ultraThinMaterial, in: .circle)
                }
                .buttonStyle(.plain)
                .padding(12)
                .accessibilityLabel("全屏观看")
                .accessibilityIdentifier("video-fullscreen")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Text(player.currentTrack?.title ?? "")
                .font(.headline)
                .foregroundStyle(Color(RGBColor.foregroundLight))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .copyContextMenu(player.currentTrack?.title ?? "", label: "文件名")
        }
    }
}

struct VideoFullscreenView: View {
    let player: WorkAudioPlayer
    var palette: AmbientPalette = .duskFallback
    let onNarrationTap: () -> Void
    let openAISettings: () -> Void
    let openSubtitleSheet: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var isShowingControls = true
    @State private var isQueueSheetPresented = false

    var body: some View {
        ZStack {
            Button {
                withAnimation(.easeOut(duration: 0.2)) { isShowingControls.toggle() }
            } label: {
                VideoSurface(player: player.player)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .ignoresSafeArea()
            .accessibilityLabel(isShowingControls ? "隐藏播放控制" : "显示播放控制")

            VStack(spacing: 12) {
                HStack {
                    if isShowingControls {
                        Text(player.currentTrack?.title ?? "视频")
                            .font(.headline)
                            .foregroundStyle(Color(RGBColor.foregroundLight))
                            .lineLimit(1)
                    }
                    Spacer()
                    if isShowingControls {
                        PlaybackOptionsMenu(player: player)
                            .foregroundStyle(Color(RGBColor.foregroundLight))
                            .frame(width: 44, height: 44)
                    }
                    Button("完成", systemImage: "xmark") { dismiss() }
                        .labelStyle(.iconOnly)
                        .foregroundStyle(Color(RGBColor.foregroundLight))
                        .frame(width: 44, height: 44)
                        .accessibilityIdentifier("video-close-fullscreen")
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 16)
                .background {
                    if isShowingControls {
                        LinearGradient(
                            colors: [.black.opacity(0.72), .black.opacity(0.32), .clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .ignoresSafeArea(edges: .top)
                    }
                }
                Spacer(minLength: 0)
                VStack(spacing: 12) {
                    VideoSubtitleOverlay(player: player)
                    if isShowingControls {
                        PlayerTransport(
                            player: player,
                            palette: palette,
                            onNarrationTap: onNarrationTap,
                            openAISettings: openAISettings,
                            openSubtitleSheet: openSubtitleSheet,
                            openQueueSheet: { isQueueSheetPresented = true }
                        )
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 24)
                .padding(.bottom, 12)
                .background {
                    if isShowingControls {
                        LinearGradient(
                            colors: [.clear, .black.opacity(0.45), .black.opacity(0.82)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .ignoresSafeArea(edges: .bottom)
                    }
                }
            }
        }
        .background(.black)
        .preferredColorScheme(.dark)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { player.stopIfSleepTimerExpired() }
        }
        .sheet(isPresented: $isQueueSheetPresented) {
            PlayerQueueSheet(player: player, palette: palette)
        }
    }
}

struct VideoSubtitleOverlay: View {
    let player: WorkAudioPlayer

    var body: some View {
        if let subtitle = player.currentSubtitle, player.position < subtitle.end {
            Text(subtitle.displayText(for: player.subtitleDisplayMode))
                .font(.subheadline)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.black.opacity(0.72), in: .rect(cornerRadius: 8))
        }
    }
}
