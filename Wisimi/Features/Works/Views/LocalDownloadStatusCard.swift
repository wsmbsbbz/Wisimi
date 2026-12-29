import SwiftUI
import WisimiCore

enum DetailBannerStyle: Equatable {
    case card
    case flatStrip

    static let flatStripCornerRadius: CGFloat = 14
    static let hairlineColor = Color.primary.opacity(0.085)

    static func flatStripBackground(for colorScheme: ColorScheme) -> Color {
        Color.primary.opacity(colorScheme == .dark ? 0.075 : 0.048)
    }

    static func flatStripActionFill(for colorScheme: ColorScheme) -> Color {
        Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08)
    }
}

struct LocalDownloadStatusCard: View {
    enum Layout {
        static let horizontalInset: CGFloat = 12
        static let topInset: CGFloat = 7
        static let bottomInsetWithDetail: CGFloat = 12
        static let bandSpacing: CGFloat = 4
        static let headerSpacing: CGFloat = 10
        static let actionHitTarget: CGFloat = 44
        static let actionCircleSize: CGFloat = 30
        static let actionTrailingInset: CGFloat = horizontalInset - (actionHitTarget - actionCircleSize) / 2
    }

    let summary: DownloadSummary
    let downloads: DownloadStore
    var localWorkID: UUID?
    var style: DetailBannerStyle = .card

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var isWorkScoped: Bool { localWorkID != nil }
    private var isDownloading: Bool { summary.count(.downloading) > 0 }
    private var hasPaused: Bool { summary.count(.paused) > 0 }
    private var hasFailed: Bool { summary.count(.failed) > 0 }
    private var hasActions: Bool { isDownloading || hasPaused || hasFailed }
    private var hasProgress: Bool { summary.progress != nil || isDownloading }
    private var hasDetailBand: Bool { !summary.statusText.isEmpty || hasProgress }

    var body: some View {
        let cardShape = RoundedRectangle(
            cornerRadius: style == .flatStrip ? DetailBannerStyle.flatStripCornerRadius : 16,
            style: .continuous
        )

        VStack(alignment: .leading, spacing: Layout.bandSpacing) {
            headerRow
            if hasDetailBand {
                DetailBand(summary: summary, isWorkScoped: isWorkScoped, style: style)
            }
        }
        .padding(.top, Layout.topInset)
        .padding(.bottom, hasDetailBand ? Layout.bottomInsetWithDetail : Layout.topInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground(in: cardShape))
        .overlay {
            if style == .card {
                cardShape
                    .strokeBorder(
                        Color.primary.opacity(reduceTransparency ? 0.12 : 0.07),
                        lineWidth: 1
                    )
            }
        }
    }

    private var headerRow: some View {
        HStack(spacing: Layout.headerSpacing) {
            leadingIcon
            HeaderTitle(isWorkScoped: isWorkScoped, summary: summary)
                .frame(maxWidth: .infinity, alignment: .leading)
            if hasActions {
                ActionsRow(
                    isWorkScoped: isWorkScoped,
                    isDownloading: isDownloading,
                    hasPaused: hasPaused,
                    hasFailed: hasFailed,
                    style: style,
                    isReady: downloads.isReady,
                    onPauseAll: { downloads.pauseAll(localWorkID: localWorkID) },
                    onResumeAll: { downloads.resumeAll(localWorkID: localWorkID) },
                    onRetryFailed: { downloads.retryFailed(localWorkID: localWorkID) }
                )
            }
        }
        .frame(minHeight: Layout.actionHitTarget)
        .padding(.leading, Layout.horizontalInset)
        .padding(.trailing, hasActions ? Layout.actionTrailingInset : Layout.horizontalInset)
    }

    private var leadingIcon: some View {
        let usesAccent = style == .card && isDownloading
        let tint: Color = usesAccent ? .accentColor : .primary
        let bgOpacity = usesAccent
            ? (colorScheme == .dark ? 0.22 : 0.12)
            : (colorScheme == .dark ? 0.12 : 0.07)
        let size = Self.leadingIconSize(for: style)

        return Image(systemName: "arrow.down.circle")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(usesAccent ? Color.accentColor : Color.secondary)
            .frame(width: size, height: size)
            .background(tint.opacity(bgOpacity), in: .circle)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func cardBackground(in shape: RoundedRectangle) -> some View {
        if style == .flatStrip {
            shape.fill(DetailBannerStyle.flatStripBackground(for: colorScheme))
        } else if reduceTransparency {
            shape.fill(Color(colorScheme == .dark ? .secondarySystemBackground : .systemBackground))
        } else {
            shape.fill(.regularMaterial)
        }
    }

    static func leadingIconSize(for style: DetailBannerStyle) -> CGFloat {
        style == .flatStrip ? 30 : 34
    }

    static func retryForeground(for colorScheme: ColorScheme, style: DetailBannerStyle) -> Color {
        switch style {
        case .flatStrip:
            if colorScheme == .dark {
                Color.orange.opacity(0.88)
            } else {
                Color.orange.mix(with: .brown, by: 0.22)
            }
        case .card:
            colorScheme == .dark ? .orange : Color.orange.mix(with: .red, by: 0.35)
        }
    }

    struct HeaderTitle: View {
        let isWorkScoped: Bool
        let summary: DownloadSummary

        var body: some View {
            VStack(alignment: .leading, spacing: 2) {
                Text(isWorkScoped ? "文件下载" : "后台下载")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(isWorkScoped ? summary.completionText : "\(summary.unfinishedWorkCount) 部未完成")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
        }
    }

    struct DetailBand: View {
        let summary: DownloadSummary
        let isWorkScoped: Bool
        let style: DetailBannerStyle

        @Environment(\.colorScheme) private var colorScheme

        private var isDownloading: Bool { summary.count(.downloading) > 0 }
        private var hasFailed: Bool { summary.count(.failed) > 0 }

        var body: some View {
            VStack(alignment: .leading, spacing: 4) {
                if !summary.statusText.isEmpty {
                    Self.statusTextLabel(summary.statusText)
                }

                progressView
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Layout.horizontalInset)
        }

        static func statusTextLabel(_ text: String) -> some View {
            Text(text)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.85)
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
                IndeterminateMiniProgressBar(tint: style == .flatStrip ? .secondary : .accentColor)
                    .padding(.top, 2)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(isWorkScoped ? "作品下载中" : "后台下载中")
            }
        }

        private var progressTint: Color {
            if style == .flatStrip { return .secondary }
            if isDownloading { return .accentColor }
            if hasFailed { return LocalDownloadStatusCard.retryForeground(for: colorScheme, style: style) }
            return .secondary
        }
    }

    struct ActionsRow: View {
        let isWorkScoped: Bool
        let isDownloading: Bool
        let hasPaused: Bool
        let hasFailed: Bool
        let style: DetailBannerStyle
        let isReady: Bool
        let onPauseAll: () -> Void
        let onResumeAll: () -> Void
        let onRetryFailed: () -> Void

        @Environment(\.colorScheme) private var colorScheme

        var body: some View {
            let neutralFill = DetailBannerStyle.flatStripActionFill(for: colorScheme)
            let resumeForeground: Color = style == .flatStrip ? .primary : .accentColor
            let resumeFill: Color = style == .flatStrip
                ? neutralFill
                : Color.accentColor.opacity(colorScheme == .dark ? 0.22 : 0.14)
            let retryFill: Color = style == .flatStrip
                ? neutralFill
                : Color.orange.opacity(colorScheme == .dark ? 0.22 : 0.15)
            let retryForeground = LocalDownloadStatusCard.retryForeground(for: colorScheme, style: style)

            HStack(spacing: 0) {
                if isDownloading {
                    actionButton(
                        systemImage: "pause.fill",
                        foreground: .primary,
                        fill: neutralFill,
                        accessibilityLabel: isWorkScoped ? "暂停全部" : "全部暂停",
                        action: onPauseAll
                    )
                }
                if hasPaused {
                    actionButton(
                        systemImage: "play.fill",
                        foreground: resumeForeground,
                        fill: resumeFill,
                        accessibilityLabel: isWorkScoped ? "继续全部" : "全部继续",
                        action: onResumeAll
                    )
                }
                if hasFailed {
                    actionButton(
                        systemImage: "arrow.clockwise",
                        foreground: retryForeground,
                        fill: retryFill,
                        accessibilityLabel: isWorkScoped ? "重试失败项" : "重试失败",
                        action: onRetryFailed
                    )
                }
            }
            .disabled(!isReady)
            .opacity(isReady ? 1 : 0.45)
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
                    .frame(width: Layout.actionCircleSize, height: Layout.actionCircleSize)
                    .background(fill, in: .circle)
                    .frame(minWidth: Layout.actionHitTarget, minHeight: Layout.actionHitTarget)
                    .contentShape(.rect)
            }
            .buttonStyle(PressFeedbackButtonStyle())
            .accessibilityLabel(accessibilityLabel)
        }
    }
}

private struct IndeterminateMiniProgressBar: View {
    var tint: Color = .accentColor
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
                    .fill(tint.opacity(reduceMotion ? 0.55 : 0.85))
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
