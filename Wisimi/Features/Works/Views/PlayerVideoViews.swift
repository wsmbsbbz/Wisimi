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
                    VideoSurface(player: player.videoPlayer)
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
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .copyContextMenu(player.currentTrack?.title ?? "", label: "文件名")
        }
    }
}

struct VideoFullscreenView: View {
    let player: WorkAudioPlayer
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
                VideoSurface(player: player.videoPlayer)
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
                            .lineLimit(1)
                    }
                    Spacer()
                    if isShowingControls {
                        PlaybackOptionsMenu(player: player)
                            .frame(width: 44, height: 44)
                    }
                    Button("完成", systemImage: "xmark") { dismiss() }
                        .labelStyle(.iconOnly)
                        .frame(width: 44, height: 44)
                        .accessibilityIdentifier("video-close-fullscreen")
                }
                .padding(.horizontal, 16)
                .background(isShowingControls ? .black.opacity(0.65) : .clear)
                Spacer(minLength: 0)
                VStack(spacing: 12) {
                    VideoSubtitleOverlay(player: player)
                    if isShowingControls {
                        PlayerTransport(
                            player: player,
                            onNarrationTap: onNarrationTap,
                            openAISettings: openAISettings,
                            openSubtitleSheet: openSubtitleSheet,
                            openQueueSheet: { isQueueSheetPresented = true }
                        )
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(isShowingControls ? .black.opacity(0.65) : .clear)
            }
        }
        .background(.black)
        .preferredColorScheme(.dark)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { player.stopIfSleepTimerExpired() }
        }
        .sheet(isPresented: $isQueueSheetPresented) {
            PlayerQueueSheet(player: player)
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
