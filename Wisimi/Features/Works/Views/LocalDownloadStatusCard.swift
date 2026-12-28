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

    var body: some View {
        let cardShape = RoundedRectangle(
            cornerRadius: style == .flatStrip ? DetailBannerStyle.flatStripCornerRadius : 16,
            style: .continuous
        )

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
            if style == .card {
                cardShape
                    .strokeBorder(
                        Color.primary.opacity(reduceTransparency ? 0.12 : 0.07),
                        lineWidth: 1
                    )
            }
        }
        .shadow(
            color: style == .card ? .black.opacity(colorScheme == .dark ? 0.24 : 0.06) : .clear,
            radius: style == .card ? 8 : 0,
            y: style == .card ? 3 : 0
        )
    }

    private var leadingIcon: some View {
        let usesAccent = style == .card && isDownloading
        let tint: Color = usesAccent ? .accentColor : .primary
        let bgOpacity = usesAccent
            ? (colorScheme == .dark ? 0.22 : 0.12)
            : (colorScheme == .dark ? 0.12 : 0.07)
        let size: CGFloat = style == .flatStrip ? 30 : 34

        return Image(systemName: "arrow.down.circle")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(usesAccent ? Color.accentColor : Color.secondary)
            .frame(width: size, height: size)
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
            IndeterminateMiniProgressBar(tint: style == .flatStrip ? .secondary : .accentColor)
                .padding(.top, 2)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(isWorkScoped ? "作品下载中" : "后台下载中")
        }
    }

    private var progressTint: Color {
        if style == .flatStrip { return .secondary }
        if isDownloading { return .accentColor }
        if hasFailed { return retryForeground }
        return .secondary
    }

    private var trailingActions: some View {
        let neutralFill = DetailBannerStyle.flatStripActionFill(for: colorScheme)
        let resumeForeground: Color = style == .flatStrip ? .primary : .accentColor
        let resumeFill: Color = style == .flatStrip
            ? neutralFill
            : Color.accentColor.opacity(colorScheme == .dark ? 0.22 : 0.14)
        let retryFill: Color = style == .flatStrip
            ? neutralFill
            : Color.orange.opacity(colorScheme == .dark ? 0.22 : 0.15)

        return HStack(spacing: 0) {
            if isDownloading {
                actionButton(
                    systemImage: "pause.fill",
                    foreground: .primary,
                    fill: neutralFill,
                    accessibilityLabel: isWorkScoped ? "暂停全部" : "全部暂停"
                ) {
                    downloads.pauseAll(localWorkID: localWorkID)
                }
            }
            if hasPaused {
                actionButton(
                    systemImage: "play.fill",
                    foreground: resumeForeground,
                    fill: resumeFill,
                    accessibilityLabel: isWorkScoped ? "继续全部" : "全部继续"
                ) {
                    downloads.resumeAll(localWorkID: localWorkID)
                }
            }
            if hasFailed {
                actionButton(
                    systemImage: "arrow.clockwise",
                    foreground: retryForeground,
                    fill: retryFill,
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
        if style == .flatStrip {
            shape.fill(DetailBannerStyle.flatStripBackground(for: colorScheme))
        } else if reduceTransparency {
            shape.fill(Color(colorScheme == .dark ? .secondarySystemBackground : .systemBackground))
        } else {
            shape.fill(.regularMaterial)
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
