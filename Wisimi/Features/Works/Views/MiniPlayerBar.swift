import SwiftUI
import WisimiCore

struct MiniPlayerBar: View {
    let player: WorkAudioPlayer
    var palette: AmbientPalette = .duskFallback
    let openPlayer: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var canAdvanceTrack: Bool {
        player.currentIndex + 1 < player.queueItems.count
    }

    private var progressFraction: Double {
        guard player.playbackError == nil, player.duration.isFinite, player.duration > 0 else {
            return 0
        }
        return PlaybackProgressState(
            position: player.position,
            duration: player.duration
        ).progressFraction
    }

    private var ringColor: Color {
        colorScheme == .dark ? Color(palette.accent) : Color(palette.primary)
    }

    private var errorTint: Color {
        colorScheme == .dark
            ? Color.red.mix(with: .orange, by: 0.25).mix(with: .white, by: 0.2)
            : .red
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: openPlayer) {
                HStack(spacing: 10) {
                    artworkView

                    VStack(alignment: .leading, spacing: 2) {
                        Text(player.currentTrack?.title ?? "未播放")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        if let error = player.playbackError {
                            Label(error, systemImage: "exclamationmark.circle")
                                .font(.caption)
                                .foregroundStyle(errorTint)
                                .lineLimit(2)
                        } else {
                            let subtitleLine = player.currentSubtitle.map {
                                $0.displayText(for: player.subtitleDisplayMode)
                                    .replacingOccurrences(of: "\n", with: " · ")
                            }
                            Text(player.playbackState == .preparing ? "正在准备播放…" : subtitleLine ?? player.workTitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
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

            HStack(spacing: 4) {
                playPauseRingButton

                Button {
                    player.next()
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(canAdvanceTrack ? Color.primary : Color.secondary.opacity(0.4))
                        .frame(width: 34, height: 34)
                        .contentShape(.circle)
                }
                .buttonStyle(PressFeedbackButtonStyle())
                .disabled(!canAdvanceTrack)
                .accessibilityLabel("下一曲")
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .padding(.vertical, 9)
        .modifier(MiniPlayerCapsuleSurface(
            palette: palette,
            colorScheme: colorScheme,
            reduceTransparency: reduceTransparency
        ))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.45), value: palette)
    }

    @ViewBuilder
    private var artworkView: some View {
        if player.coverURL != nil {
            CoverImage(url: player.coverURL, cornerRadius: 11, size: CGSize(width: 48, height: 36))
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(palette.primary).opacity(colorScheme == .dark ? 0.45 : 0.14),
                                Color(palette.secondary).opacity(colorScheme == .dark ? 0.35 : 0.08)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                    }

                Image(systemName: "music.note")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ringColor.opacity(0.85))
                    .accessibilityHidden(true)
            }
            .frame(width: 48, height: 36)
        }
    }

    private var playPauseRingButton: some View {
        let isPlayingOrPreparing = player.playbackState.wantsPlayback
        return Button(action: player.togglePlayback) {
            ZStack {
                Circle()
                    .stroke(Color.primary.opacity(0.12), lineWidth: 2)
                if progressFraction > 0 {
                    Circle()
                        .trim(from: 0, to: progressFraction)
                        .stroke(ringColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                Image(systemName: isPlayingOrPreparing ? "pause.fill" : "play.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .contentTransition(.identity)
                    .offset(x: isPlayingOrPreparing ? 0 : 1)
            }
            .frame(width: 34, height: 34)
            .contentShape(.circle)
        }
        .buttonStyle(PressFeedbackButtonStyle())
        .accessibilityLabel(isPlayingOrPreparing ? "暂停" : "播放")
        .accessibilityValue(player.playbackState == .preparing ? "正在准备播放" : "")
    }
}

private struct MiniPlayerCapsuleSurface: ViewModifier {
    let palette: AmbientPalette
    let colorScheme: ColorScheme
    let reduceTransparency: Bool

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(
                    Color(colorScheme == .dark ? .secondarySystemBackground : .systemBackground),
                    in: Capsule()
                )
                .overlay {
                    Capsule()
                        .stroke(Color.primary.opacity(0.12), lineWidth: 1)
                }
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.12), radius: 12, y: 4)
        } else {
            content
                .background {
                    ZStack {
                        Capsule()
                            .fill(.regularMaterial)
                        Capsule()
                            .fill(Color(.systemBackground).opacity(colorScheme == .dark ? 0.36 : 0.56))
                        Capsule()
                            .fill(Color(palette.primary).opacity(colorScheme == .dark ? 0.16 : 0.05))
                    }
                }
                .glassEffect(.regular.interactive(), in: .capsule)
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.30 : 0.10), radius: 14, y: 5)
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
