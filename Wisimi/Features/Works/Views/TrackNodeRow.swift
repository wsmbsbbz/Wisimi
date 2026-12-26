import SwiftUI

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
        case .active: .accentColor
        case .completed: .green
        case .failed: .red
        case .neutral: .secondary
        }
    }
}

struct TrackNodeRow: View {
    let track: TrackNode
    var status: TrackRowActivityStatus?
    var subtitleBadge: String?
    var resumeTimestampText: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if typeSize.isAccessibilitySize, status != nil || resumeTimestampText != nil {
                mainRow
                if let status {
                    statusLabel(status)
                }
                if let resumeTimestampText {
                    resumeHintLabel(resumeTimestampText)
                }
            } else if let status {
                mainRow
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if let sizeText = status.sizeText {
                        Text(sizeText)
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    } else if let resumeTimestampText {
                        resumeHintLabel(resumeTimestampText)
                    }
                    Spacer(minLength: 8)
                    statusLabel(status)
                }
                if status.sizeText != nil, let resumeTimestampText {
                    resumeHintLabel(resumeTimestampText)
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    mainRow
                    if let resumeTimestampText {
                        resumeHintLabel(resumeTimestampText)
                    }
                }
            }

            if typeSize.isAccessibilitySize, let sizeText = status?.sizeText {
                Text(sizeText)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            if status?.tone == .active {
                if let progress = status?.progress {
                    ProgressView(value: progress)
                        .accessibilityLabel(status?.progressAccessibilityLabel ?? "任务进度")
                } else {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(status?.progressAccessibilityLabel ?? "正在处理")
                }
            }

            if let errorMessage = status?.errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(minHeight: 44)
        .contentShape(.rect)
    }

    private var mainRow: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: iconName)
                .font(.callout.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .background(.regularMaterial, in: .circle)

            VStack(alignment: .leading, spacing: 3) {
                Text(track.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    .multilineTextAlignment(.leading)
                if track.isPlayable, let subtitle = playableSubtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func resumeHintLabel(_ timestamp: String) -> some View {
        Label(timestamp, systemImage: "clock.arrow.circlepath")
            .font(.caption.monospacedDigit())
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
        if track.duration != nil {
            parts.append(track.durationText)
        }
        if let subtitleBadge {
            parts.append(subtitleBadge)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var iconName: String {
        if track.isFolder { return "folder" }
        if track.isVideo { return "video" }
        if track.isAudio { return "play.circle" }
        if track.isSubtitle { return "captions.bubble" }
        if track.isImage { return "photo" }
        if track.isReadableText { return "doc.text" }
        return "doc"
    }
}
