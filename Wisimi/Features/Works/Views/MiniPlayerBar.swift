import SwiftUI
import WisimiCore

struct MiniPlayerBar: View {
    let player: WorkAudioPlayer
    let openPlayer: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: openPlayer) {
                HStack(spacing: 10) {
                    CoverImage(url: player.coverURL, cornerRadius: 6, size: CGSize(width: 42, height: 42),
                               placeholderWhenMissing: player.workReference?.localID != nil)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(player.currentTrack?.title ?? "未播放")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        if let error = player.playbackError {
                            Label(error, systemImage: "exclamationmark.circle")
                                .font(.caption)
                                .foregroundStyle(.red)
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

                    Spacer()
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

            PlaybackToggleButton(state: player.playbackState, isCompact: true, action: player.togglePlayback)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.thinMaterial)
        .overlay(alignment: .top) {
            if player.playbackError == nil, player.duration > 0 {
                GeometryReader { proxy in
                    let fraction = min(max(player.position / player.duration, 0), 1)
                    Rectangle()
                        .fill(Color.accentColor.opacity(0.85))
                        .frame(width: proxy.size.width * fraction, height: 2)
                }
                .frame(height: 2)
                .allowsHitTesting(false)
            }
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
