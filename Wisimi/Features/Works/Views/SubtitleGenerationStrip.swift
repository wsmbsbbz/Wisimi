import SwiftUI
import WisimiCore

struct SubtitleGenerationStrip: View {
    let job: AISubtitleJob
    let preview: AISubtitlePreviewSnapshot?
    let isDisplayingPreview: Bool
    let position: TimeInterval
    let onPause: () -> Void
    let onResume: () -> Void
    let onSkip: () -> Void
    let onCancel: () -> Void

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
        if isDisplayingPreview, let preview, preview.isPositionBeyondFrontier(position) {
            let frontier = SubtitleFrontierFormatter.formatTimestamp(preview.generatedThrough)
            return ("当前播放超出已生成进度（\(frontier)），生成至此处后自动显示", false)
        }
        return nil
    }

    private var statusIcon: String {
        switch job.displayState {
        case .running, .queued: "captions.bubble"
        case .paused: "pause.circle"
        case .failed: "exclamationmark.triangle"
        case .completed: "checkmark.circle"
        }
    }

    private var statusColor: Color {
        switch job.displayState {
        case .running: .accentColor
        case .failed: .red
        case .completed: .green
        case .queued, .paused: .secondary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label(summaryText, systemImage: statusIcon)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(statusColor)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                actionControls
            }

            if let secondary = secondaryMessage {
                Text(secondary.text)
                    .font(.caption2)
                    .foregroundStyle(secondary.isError ? .red : .secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if job.status.isActive && job.status != .queued {
                ProgressView(value: job.progress)
                    .progressViewStyle(.linear)
                    .controlSize(.mini)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) {
            Divider()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("player-subtitle-generation-strip")
    }

    @ViewBuilder
    private var actionControls: some View {
        HStack(spacing: 4) {
            if job.status.isActive {
                Button(action: onPause) {
                    Image(systemName: "pause.fill")
                        .frame(minWidth: 32, minHeight: 32)
                        .contentShape(.rect)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .accessibilityLabel("暂停生成字幕")
            } else if job.status == .paused || job.status == .failed {
                Button(action: onResume) {
                    Image(systemName: job.status == .failed ? "arrow.clockwise" : "play.fill")
                        .frame(minWidth: 32, minHeight: 32)
                        .contentShape(.rect)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
                .accessibilityLabel(job.status == .failed ? "重试生成字幕" : "继续生成字幕")
            }

            if job.status == .failed, job.canSkipFailedUnit {
                Button(job.skipFailedUnitTitle, action: onSkip)
                    .font(.caption2.weight(.medium))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .lineLimit(1)
            }

            Button(role: .destructive, action: onCancel) {
                Image(systemName: "xmark")
                    .frame(minWidth: 32, minHeight: 32)
                    .contentShape(.rect)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .accessibilityLabel("取消字幕任务")
        }
    }
}

struct SubtitleFrontierFooterRow: View {
    let job: AISubtitleJob
    let preview: AISubtitlePreviewSnapshot
    let position: TimeInterval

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
            VStack(spacing: 4) {
                HStack(spacing: 6) {
                    if job.status.isActive {
                        ProgressView()
                            .controlSize(.mini)
                    }
                    Text(primaryText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                if preview.isPositionBeyondFrontier(position) {
                    Text("当前播放位置尚未生成，完成后自动同步高亮")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            .allowsHitTesting(false)
            .accessibilityIdentifier("player-subtitle-frontier-footer")
        }
    }
}
