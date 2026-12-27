import SwiftUI
import WisimiCore

struct LocalDownloadStatusCard: View {
    let summary: DownloadSummary
    let downloads: DownloadStore
    var localWorkID: UUID?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var isWorkScoped: Bool { localWorkID != nil }
    private var isDownloading: Bool { summary.count(.downloading) > 0 }
    private var hasPaused: Bool { summary.count(.paused) > 0 }
    private var hasFailed: Bool { summary.count(.failed) > 0 }
    private var hasActions: Bool { isDownloading || hasPaused || hasFailed }

    var body: some View {
        let cardShape = RoundedRectangle(cornerRadius: 16, style: .continuous)

        HStack(spacing: 10) {
            leadingIcon
            statusContent
            if hasActions {
                trailingActions
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, hasActions ? 9 : 12)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground(in: cardShape))
        .overlay {
            cardShape
                .strokeBorder(
                    Color.primary.opacity(reduceTransparency ? 0.12 : 0.07),
                    lineWidth: 1
                )
        }
        .shadow(
            color: .black.opacity(colorScheme == .dark ? 0.24 : 0.06),
            radius: 8,
            y: 3
        )
    }

    private var leadingIcon: some View {
        let tint: Color = isDownloading ? .accentColor : .primary
        let bgOpacity = isDownloading
            ? (colorScheme == .dark ? 0.22 : 0.12)
            : (colorScheme == .dark ? 0.12 : 0.07)

        return Image(systemName: "arrow.down.circle")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(isDownloading ? Color.accentColor : Color.secondary)
            .frame(width: 34, height: 34)
            .background(tint.opacity(bgOpacity), in: .circle)
            .accessibilityHidden(true)
    }

    private var statusContent: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(isWorkScoped ? "文件下载" : "后台下载")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .layoutPriority(1)

                Spacer(minLength: 4)

                Text(isWorkScoped ? summary.completionText : "\(summary.unfinishedWorkCount) 部未完成")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }

            if !summary.statusText.isEmpty {
                Text(summary.statusText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }

            progressView
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var progressView: some View {
        if let progress = summary.progress {
            let clampedProgress = min(max(progress, 0), 1)
            ProgressView(value: clampedProgress)
                .progressViewStyle(.linear)
                .tint(progressTint)
                .scaleEffect(x: 1, y: 0.75, anchor: .center)
                .padding(.top, 2)
                .accessibilityLabel("\(isWorkScoped ? "作品下载进度" : "总下载进度") \(Int((clampedProgress * 100).rounded()))%")
        } else if isDownloading {
            IndeterminateMiniProgressBar()
                .padding(.top, 2)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(isWorkScoped ? "作品下载中" : "后台下载中")
        }
    }

    private var progressTint: Color {
        if isDownloading { return .accentColor }
        if hasFailed { return retryForeground }
        return .secondary
    }

    private var trailingActions: some View {
        HStack(spacing: 0) {
            if isDownloading {
                actionButton(
                    systemImage: "pause.fill",
                    foreground: .primary,
                    fill: Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08),
                    accessibilityLabel: isWorkScoped ? "暂停全部" : "全部暂停"
                ) {
                    downloads.pauseAll(localWorkID: localWorkID)
                }
            }
            if hasPaused {
                actionButton(
                    systemImage: "play.fill",
                    foreground: .accentColor,
                    fill: Color.accentColor.opacity(colorScheme == .dark ? 0.22 : 0.14),
                    accessibilityLabel: isWorkScoped ? "继续全部" : "全部继续"
                ) {
                    downloads.resumeAll(localWorkID: localWorkID)
                }
            }
            if hasFailed {
                actionButton(
                    systemImage: "arrow.clockwise",
                    foreground: retryForeground,
                    fill: Color.orange.opacity(colorScheme == .dark ? 0.22 : 0.15),
                    accessibilityLabel: isWorkScoped ? "重试失败项" : "重试失败"
                ) {
                    downloads.retryFailed(localWorkID: localWorkID)
                }
            }
        }
        .disabled(!downloads.isReady)
        .opacity(downloads.isReady ? 1 : 0.45)
    }

    private var retryForeground: Color {
        colorScheme == .dark ? .orange : Color.orange.mix(with: .red, by: 0.35)
    }

    private func actionButton(
        systemImage: String,
        foreground: Color,
        fill: Color,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.caption.weight(.semibold))
                .foregroundStyle(foreground)
                .offset(x: systemImage == "play.fill" ? 1 : 0)
                .frame(width: 30, height: 30)
                .background(fill, in: .circle)
                .frame(minWidth: 36, minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(PressFeedbackButtonStyle())
        .accessibilityLabel(accessibilityLabel)
    }

    @ViewBuilder
    private func cardBackground(in shape: RoundedRectangle) -> some View {
        if reduceTransparency {
            shape.fill(Color(colorScheme == .dark ? .secondarySystemBackground : .systemBackground))
        } else {
            shape.fill(.regularMaterial)
        }
    }
}

private struct IndeterminateMiniProgressBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isAnimating = false

    var body: some View {
        GeometryReader { proxy in
            let trackWidth = proxy.size.width
            let segmentWidth = min(max(trackWidth * 0.35, 24), trackWidth)
            let travel = max(trackWidth - segmentWidth, 0)

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.10))
                Capsule()
                    .fill(Color.accentColor.opacity(reduceMotion ? 0.55 : 0.85))
                    .frame(width: reduceMotion ? trackWidth * 0.45 : segmentWidth)
                    .offset(x: reduceMotion ? 0 : (isAnimating ? travel : 0))
                    .animation(
                        reduceMotion ? nil : .easeInOut(duration: 1.1).repeatForever(autoreverses: true),
                        value: isAnimating
                    )
            }
        }
        .frame(height: 3)
        .clipShape(.capsule)
        .onAppear {
            isAnimating = !reduceMotion
        }
        .onChange(of: reduceMotion) { _, shouldReduce in
            isAnimating = !shouldReduce
        }
        .onDisappear {
            isAnimating = false
        }
    }
}
