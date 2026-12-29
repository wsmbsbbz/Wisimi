import SwiftUI
import WisimiCore

struct SubtitleGenerationStrip: View {
    let job: AISubtitleJob
    let preview: AISubtitlePreviewSnapshot?
    let isDisplayingPreview: Bool
    let player: WorkAudioPlayer
    var palette: AmbientPalette = .duskFallback
    let onPause: () -> Void
    let onResume: () -> Void
    let onSkip: () -> Void
    let onCancel: () -> Void

    private static let errorTint = Color(RGBColor(r: 1, g: 142.0 / 255.0, b: 130.0 / 255.0))

    private var summaryText: String {
        let base = job.displayState.shortStatusText
        guard let preview else {
            return job.activeStageDetail ?? base
        }
        switch preview.kind {
        case .prefixTranscription where preview.generatedThrough > 0:
            let frontier = SubtitleFrontierFormatter.formatTimestamp(preview.generatedThrough)
            return "\(base) · 至 \(frontier)"
        case .progressiveTranslation(let translated, let total) where total > 0:
            return "\(base) · \(translated)/\(total)"
        default:
            return job.activeStageDetail ?? base
        }
    }

    private var secondaryMessage: (text: String, isError: Bool)? {
        if let error = job.displayState.detailMessage {
            return (error, true)
        }
        if isDisplayingPreview, let preview, preview.isPositionBeyondFrontier(player.position) {
            let frontier = SubtitleFrontierFormatter.formatTimestamp(preview.generatedThrough)
            return ("当前播放超出已生成进度（\(frontier)），生成至此处后自动显示", false)
        }
        return nil
    }

    private var showsProgressBar: Bool {
        job.status.isActive && job.status != .queued
    }

    var body: some View {
        let secondary = secondaryMessage
        let capsuleShape = RoundedRectangle(cornerRadius: secondary == nil ? 999 : 16, style: .continuous)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                statusIndicator

                VStack(alignment: .leading, spacing: 5) {
                    Text(summaryText)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color(RGBColor.foregroundLight))
                        .monospacedDigit()
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if showsProgressBar {
                        let fraction = job.progress.isFinite ? min(max(job.progress, 0), 1) : 0
                        GeometryReader { proxy in
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(Color.white.opacity(0.16))
                                Capsule()
                                    .fill(Color(palette.accent))
                                    .frame(width: proxy.size.width * fraction)
                            }
                        }
                        .frame(height: 3)
                        .accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                actionControls
            }

            if let secondary {
                Text(secondary.text)
                    .font(.caption2)
                    .foregroundStyle(secondary.isError ? Self.errorTint : Color.white.opacity(0.68))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(palette.accent).opacity(0.15), in: capsuleShape)
        .overlay {
            capsuleShape
                .stroke(Color(palette.accent).opacity(0.30), lineWidth: 1)
        }
        .padding(.horizontal, 6)
        .padding(.bottom, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("player-subtitle-generation-strip")
    }

    @ViewBuilder
    private var statusIndicator: some View {
        switch job.displayState {
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(Self.errorTint)
                .accessibilityHidden(true)
        case .paused:
            Image(systemName: "pause.circle.fill")
                .font(.caption)
                .foregroundStyle(Color(palette.accent))
                .accessibilityHidden(true)
        case .running, .queued, .completed:
            Circle()
                .fill(Color(palette.accent).opacity(job.displayState == .queued ? 0.6 : 1))
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var actionControls: some View {
        HStack(spacing: 4) {
            if job.status.isActive {
                compactCircleButton(
                    systemImage: "pause.fill",
                    foreground: Color(RGBColor.foregroundLight),
                    fill: Color.white.opacity(0.14),
                    accessibilityLabel: "暂停生成字幕",
                    action: onPause
                )
            } else if job.status == .paused || job.status == .failed {
                compactCircleButton(
                    systemImage: job.status == .failed ? "arrow.clockwise" : "play.fill",
                    foreground: Color(palette.accent),
                    fill: Color(palette.accent).opacity(0.22),
                    accessibilityLabel: job.status == .failed ? "重试生成字幕" : "继续生成字幕",
                    action: onResume
                )
            }

            if job.status == .failed, job.canSkipFailedUnit {
                Button(action: onSkip) {
                    Text(job.skipFailedUnitTitle)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color(RGBColor.foregroundLight))
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(Color.white.opacity(0.14), in: Capsule())
                        .contentShape(.capsule)
                }
                .buttonStyle(PressFeedbackButtonStyle())
            }

            compactCircleButton(
                systemImage: "xmark",
                foreground: Color.white.opacity(0.75),
                fill: Color.white.opacity(0.10),
                accessibilityLabel: "取消字幕任务",
                role: .destructive,
                action: onCancel
            )
        }
    }

    private func compactCircleButton(
        systemImage: String,
        foreground: Color,
        fill: Color,
        accessibilityLabel: String,
        role: ButtonRole? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(role: role, action: action) {
            Image(systemName: systemImage)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(foreground)
                .frame(width: 28, height: 28)
                .background(fill, in: Circle())
                .contentShape(.rect)
        }
        .buttonStyle(PressFeedbackButtonStyle())
        .accessibilityLabel(accessibilityLabel)
    }
}

struct SubtitleFrontierFooterRow: View {
    let job: AISubtitleJob
    let preview: AISubtitlePreviewSnapshot
    let player: WorkAudioPlayer

    private var primaryText: String {
        switch preview.kind {
        case .progressiveTranslation(let translated, let total):
            return "已翻译 \(translated)/\(total) 句，其余暂显示原文"
        case .prefixTranscription:
            let frontier = SubtitleFrontierFormatter.formatTimestamp(preview.generatedThrough)
            switch job.displayState {
            case .running, .queued:
                return preview.generatedThrough > 0
                    ? "已生成至 \(frontier) · 后续字幕生成中…"
                    : "后续字幕生成中…"
            case .paused(let isSystemSuspended):
                let label = isSystemSuspended ? "切回前台后继续" : "已暂停"
                return preview.generatedThrough > 0 ? "\(label) · 已生成至 \(frontier)" : label
            case .failed:
                return preview.generatedThrough > 0 ? "生成已中断 · 已生成至 \(frontier)" : "生成已中断"
            case .completed:
                return ""
            }
        }
    }

    var body: some View {
        if !primaryText.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if job.status.isActive {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(Color.white.opacity(0.55))
                    }
                    Text(primaryText)
                        .font(.caption)
                        .foregroundStyle(Color.white.opacity(0.55))
                        .monospacedDigit()
                }
                if preview.isPositionBeyondFrontier(player.position) {
                    Text("当前播放位置尚未生成，完成后自动同步高亮")
                        .font(.caption2)
                        .foregroundStyle(Color.white.opacity(0.40))
                }
            }
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 6)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .allowsHitTesting(false)
            .accessibilityIdentifier("player-subtitle-frontier-footer")
        }
    }
}
