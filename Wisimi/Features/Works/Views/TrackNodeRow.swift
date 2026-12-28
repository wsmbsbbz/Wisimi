import SwiftUI
import WisimiCore

struct TrackRowActivityStatus: Equatable {
    enum Tone: Equatable {
        case active
        case completed
        case failed
        case neutral
    }

    let title: String
    let symbol: String
    let tone: Tone
    var progress: Double?
    var progressAccessibilityLabel: String = "文件下载进度"
    var errorMessage: String?
    var sizeText: String?

    var foregroundColor: Color {
        switch tone {
        case .failed: .red
        case .active, .completed, .neutral: .secondary
        }
    }
}

struct TrackNodeRow: View {
    let track: TrackNode
    var status: TrackRowActivityStatus?
    var subtitleBadge: String?
    var resumeTimestampText: String?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize

    private var isResumedTrack: Bool {
        resumeTimestampText != nil
    }

    var body: some View {
        let secondaryLeadingInset: CGFloat = typeSize.isAccessibilitySize ? 0 : 44

        VStack(alignment: .leading, spacing: 6) {
            if typeSize.isAccessibilitySize {
                mainRow
                if let resumeTimestampText {
                    resumeHintLabel(resumeTimestampText)
                }
                if let status {
                    statusLabel(status)
                }
                if let sizeText = status?.sizeText {
                    Text(sizeText)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    mainRow
                    if let resumeTimestampText {
                        resumeHintLabel(resumeTimestampText)
                    }
                }

                if let status {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if let sizeText = status.sizeText {
                            Text(sizeText)
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        statusLabel(status)
                    }
                    .padding(.leading, secondaryLeadingInset)
                }
            }

            if status?.tone == .active {
                Group {
                    if let progress = status?.progress {
                        ProgressView(value: progress)
                            .tint(.secondary)
                            .accessibilityLabel(status?.progressAccessibilityLabel ?? "任务进度")
                    } else {
                        ProgressView()
                            .tint(.secondary)
                            .controlSize(.small)
                            .accessibilityLabel(status?.progressAccessibilityLabel ?? "正在处理")
                    }
                }
                .padding(.leading, secondaryLeadingInset)
            }

            if let errorMessage = status?.errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, secondaryLeadingInset)
            }
        }
        .padding(.vertical, 10)
        .frame(minHeight: 44)
        .contentShape(.rect)
    }

    private var mainRow: some View {
        HStack(alignment: .center, spacing: 12) {
            leadingIcon

            VStack(alignment: .leading, spacing: 3) {
                Text(track.title)
                    .font(.subheadline.weight(isResumedTrack ? .semibold : .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    .multilineTextAlignment(.leading)
                if track.isPlayable, let subtitle = playableSubtitle {
                    Text(subtitle)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var leadingIcon: some View {
        if isResumedTrack {
            Image(systemName: "play.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .offset(x: 1)
                .frame(width: 32, height: 32)
                .background(
                    Color.accentColor.opacity(colorScheme == .dark ? 0.18 : 0.11),
                    in: .circle
                )
        } else if track.isFolder {
            Image(systemName: "folder")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: 32, height: 32)
                .background(Color.clear)
        } else {
            Image(systemName: iconName)
                .font(track.isPlayable ? .caption.weight(.semibold) : .footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .offset(x: track.isPlayable ? 1 : 0)
                .frame(width: 32, height: 32)
                .background(
                    Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.055),
                    in: .circle
                )
        }
    }

    private func resumeHintLabel(_ timestamp: String) -> some View {
        Text(timestamp)
            .font(.caption.weight(.semibold).monospacedDigit())
            .foregroundStyle(.tint)
            .lineLimit(1)
            .layoutPriority(1)
            .accessibilityLabel("上次播放至 \(timestamp)")
    }

    private func statusLabel(_ status: TrackRowActivityStatus) -> some View {
        Label(status.title, systemImage: status.symbol)
            .font(.caption.weight(.medium))
            .foregroundStyle(status.foregroundColor)
            .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
            .monospacedDigit()
            .layoutPriority(1)
    }

    private var playableSubtitle: String? {
        var parts: [String] = []
        if track.isVideo {
            parts.append("视频")
        }
        if let duration = track.duration, duration.isFinite, duration >= 0 {
            parts.append(PlayerTimelineIndex.formatPlaybackTime(duration))
        }
        if let subtitleBadge {
            parts.append(subtitleBadge)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var iconName: String {
        if track.isFolder { return "folder" }
        if track.isPlayable { return "play.fill" }
        if track.isSubtitle { return "captions.bubble" }
        if track.isImage { return "photo" }
        if track.isReadableText { return "doc.text" }
        return "doc"
    }
}
