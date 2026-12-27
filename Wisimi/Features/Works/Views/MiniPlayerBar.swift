import SwiftUI
import WisimiCore

struct MiniPlayerBar: View {
    let player: WorkAudioPlayer
    var palette: AmbientPalette = .duskFallback
    let openPlayer: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var canAdvanceTrack: Bool {
        player.currentIndex + 1 < player.queueItems.count
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: openPlayer) {
                HStack(spacing: 10) {
                    CoverImage(url: player.coverURL, cornerRadius: 9, size: CGSize(width: 52, height: 39))

                    VStack(alignment: .leading, spacing: 3) {
                        Text(player.currentTrack?.title ?? "未播放")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)

                        if let error = player.playbackError {
                            Label(error, systemImage: "exclamationmark.circle")
                                .font(.caption)
                                .foregroundStyle(Color.red.mix(with: .orange, by: 0.25).mix(with: .white, by: 0.2))
                                .lineLimit(2)
                        } else {
                            let subtitleLine = player.currentSubtitle.map {
                                $0.displayText(for: player.subtitleDisplayMode)
                                    .replacingOccurrences(of: "\n", with: " · ")
                            }
                            Text(player.playbackState == .preparing ? "正在准备播放…" : subtitleLine ?? player.workTitle)
                                .font(.caption)
                                .foregroundStyle(Color.white.opacity(0.68))
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 4)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button("复制文件名", systemImage: "doc.on.doc") {
                    AppPasteboard.copy(player.currentTrack?.title ?? "未播放")
                }
                Button("复制作品标题", systemImage: "doc.on.doc") {
                    AppPasteboard.copy(player.workTitle)
                }
            }

            HStack(spacing: 10) {
                PlaybackToggleButton(state: player.playbackState, isCompact: true, action: player.togglePlayback)
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(Color.white.opacity(0.18), in: Circle())

                Button {
                    player.next()
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(canAdvanceTrack ? .white : Color.white.opacity(0.35))
                        .frame(width: 34, height: 34)
                        .background(
                            Color.white.opacity(canAdvanceTrack ? 0.14 : 0.07),
                            in: Circle()
                        )
                        .contentShape(.circle)
                }
                .buttonStyle(PressFeedbackButtonStyle())
                .disabled(!canAdvanceTrack)
                .accessibilityLabel("下一曲")
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 9)
        .padding(.bottom, 11)
        .background { capsuleBackground }
        .overlay(alignment: .bottom) { progressHairline }
        .clipShape(.rect(cornerRadius: 24, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(Color.white.opacity(0.18), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.24), radius: 14, y: 6)
        .environment(\.colorScheme, .dark)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.45), value: palette)
    }

    @ViewBuilder
    private var capsuleBackground: some View {
        if reduceTransparency {
            LinearGradient(
                colors: [
                    Color(palette.primary),
                    Color(palette.base)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        } else {
            ZStack {
                Rectangle()
                    .fill(.ultraThinMaterial)
                LinearGradient(
                    colors: [
                        Color(palette.primary).opacity(0.94),
                        Color(palette.base).opacity(0.94)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
        }
    }

    @ViewBuilder
    private var progressHairline: some View {
        if player.playbackError == nil, player.duration.isFinite, player.duration > 0 {
            let fraction = PlaybackProgressState(
                position: player.position,
                duration: player.duration
            ).progressFraction
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.14))
                    Capsule()
                        .fill(Color(palette.accent))
                        .frame(width: proxy.size.width * fraction)
                }
            }
            .frame(height: 2)
            .padding(.horizontal, 16)
            .padding(.bottom, 3)
            .allowsHitTesting(false)
        }
    }
}

private struct MiniPlayerBottomInsetKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var miniPlayerBottomInset: CGFloat {
        get { self[MiniPlayerBottomInsetKey.self] }
        set { self[MiniPlayerBottomInsetKey.self] = newValue }
    }
}

private struct MiniPlayerScrollInsetModifier: ViewModifier {
    @Environment(\.miniPlayerBottomInset) private var inset

    func body(content: Content) -> some View {
        content.safeAreaPadding(.bottom, inset)
    }
}

extension View {
    func miniPlayerScrollInset() -> some View {
        modifier(MiniPlayerScrollInsetModifier())
    }
}
