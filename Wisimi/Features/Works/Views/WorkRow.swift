import SwiftUI
import WisimiCore

private let maxCardTags = 3

struct WorkRow: View {
    let work: WorkPresentation
    let width: CGFloat
    var selectsCatalogCover = false
    @Environment(\.displayScale) private var displayScale
    @State private var downloads = DownloadStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var coverSize: CGSize {
        CGSize(width: width, height: width * 3 / 4)
    }

    private var coverURLs: [URL] {
        guard selectsCatalogCover else { return work.coverURL.map { [$0] } ?? [] }
        return work.catalogCoverURLs(pixelSize: CGSize(
            width: ceil(coverSize.width * displayScale),
            height: ceil(coverSize.height * displayScale)
        ))
    }

    private var downloadBadge: (text: String, symbol: String)? {
        guard let localID = work.id.localID else { return nil }
        return downloads.cardBadge(forLocalWork: localID)
    }

    private var firstVoiceActor: String? {
        work.voiceActors
            .lazy
            .map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }

    private var circleName: String? {
        guard let circle = work.circle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !circle.isEmpty else {
            return nil
        }
        return circle
    }

    private var tagNames: [String] {
        work.tags
            .map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private var tagLineText: String? {
        guard !tagNames.isEmpty else { return nil }
        var parts = Array(tagNames.prefix(maxCardTags))
        let remaining = tagNames.count - parts.count
        if remaining > 0 {
            parts.append("+\(remaining)")
        }
        return parts.joined(separator: " · ")
    }

    private var voiceActorTint: Color {
        Color.green.mix(with: .primary, by: colorScheme == .dark ? 0.12 : 0.24)
    }

    private var accessibilitySummary: String {
        var parts = [work.title]
        if let firstVoiceActor {
            parts.append("声优 \(firstVoiceActor)")
        }
        if let circleName {
            parts.append("社团 \(circleName)")
        }
        if let duration = work.duration {
            parts.append("时长 \(PlayerTimelineIndex.formatPlaybackTime(duration))")
        }
        if work.hasSubtitle {
            parts.append("含字幕")
        }
        if let downloadBadge {
            parts.append("下载状态：\(downloadBadge.text)")
        }
        if let diskUsageText = work.formattedDiskUsage {
            parts.append("占用空间 \(diskUsageText)")
        }
        if !tagNames.isEmpty {
            let preview = tagNames.prefix(maxCardTags).joined(separator: "、")
            if tagNames.count > maxCardTags {
                parts.append("标签 \(preview) 等 \(tagNames.count) 项")
            } else {
                parts.append("标签 \(preview)")
            }
        }
        return parts.joined(separator: "，")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            coverView

            VStack(alignment: .leading, spacing: 4) {
                Text(work.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if firstVoiceActor != nil || circleName != nil {
                    metaLine
                }

                if let tagLineText {
                    Text(tagLineText)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }

                if let diskUsageText = work.formattedDiskUsage {
                    HStack(spacing: 3) {
                        Image(systemName: "internaldrive")
                            .accessibilityHidden(true)
                        Text(diskUsageText)
                            .monospacedDigit()
                    }
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
            }
            .padding(.horizontal, 1)
            .padding(.top, 6)
        }
        .frame(width: width, alignment: .leading)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
    }

    private var coverView: some View {
        let coverShape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let urls = coverURLs

        return Group {
            if let coverURL = urls.first {
                CoverImage(
                    url: coverURL,
                    cornerRadius: 0,
                    size: coverSize,
                    contentMode: .fill,
                    fallbackURL: urls.dropFirst().first
                )
            } else {
                noCoverPlaceholder
            }
        }
        .frame(width: coverSize.width, height: coverSize.height)
        .overlay(alignment: .topLeading) {
            if work.hasSubtitle {
                CoverCornerBadge(text: "字幕", systemImage: "captions.bubble")
                    .padding(7)
            }
        }
        .overlay(alignment: .bottom) {
            if downloadBadge != nil || work.duration != nil {
                HStack(spacing: 6) {
                    if let downloadBadge {
                        CoverCornerBadge(text: downloadBadge.text, systemImage: downloadBadge.symbol)
                            .animation(reduceMotion ? nil : .default, value: downloadBadge.text)
                            .accessibilityLabel("下载状态：\(downloadBadge.text)")
                    }
                    Spacer(minLength: 4)
                    if let duration = work.duration {
                        CoverCornerBadge(text: PlayerTimelineIndex.formatPlaybackTime(duration))
                            .monospacedDigit()
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .padding(7)
            }
        }
        .clipShape(coverShape)
        .overlay {
            coverShape
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        }
        .background {
            coverShape
                .fill(Color(.systemBackground))
                .shadow(color: .black.opacity(0.08), radius: 8, y: 3)
        }
    }

    private var noCoverPlaceholder: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color.secondary.opacity(colorScheme == .dark ? 0.22 : 0.14),
                    Color.secondary.opacity(colorScheme == .dark ? 0.08 : 0.04)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            Image(systemName: "music.note")
                .font(.title2.weight(.medium))
                .foregroundStyle(.secondary.opacity(0.65))
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var metaLine: some View {
        if let firstVoiceActor, let circleName {
            Text("\(Text(firstVoiceActor).foregroundStyle(voiceActorTint)) · \(Text(circleName))")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        } else if let firstVoiceActor {
            Text(firstVoiceActor)
                .font(.caption)
                .foregroundStyle(voiceActorTint)
                .lineLimit(1)
        } else if let circleName {
            Text(circleName)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}

struct CoverCornerBadge: View {
    let text: String
    var systemImage: String?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    static func backgroundColor(reduceTransparency: Bool) -> Color {
        Color.black.opacity(reduceTransparency ? 1 : 0.68)
    }

    var body: some View {
        HStack(spacing: 3) {
            if let systemImage {
                Image(systemName: systemImage)
                    .accessibilityHidden(true)
            }
            Text(text)
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(.white)
        .lineLimit(1)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(
            Self.backgroundColor(reduceTransparency: reduceTransparency),
            in: Capsule()
        )
    }
}

struct VoiceActorChip: View {
    let text: String

    var body: some View {
        TextChip(text: text, tint: .green, weight: .semibold)
    }
}

struct CircleChip: View {
    let text: String

    var body: some View {
        TextChip(text: text, tint: .blue, weight: .semibold)
    }
}

struct TagChip: View {
    let text: String

    var body: some View {
        TextChip(text: text)
    }
}

private struct TextChip: View {
    let text: String
    var tint: Color?
    var weight: Font.Weight = .medium

    var body: some View {
        if let tint {
            label
                .foregroundStyle(.primary)
                .background(tint.opacity(0.12), in: .capsule)
                .overlay {
                    Capsule()
                        .stroke(tint.opacity(0.25), lineWidth: 1)
                }
        } else {
            label
                .foregroundStyle(.primary)
                .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(.quaternary, lineWidth: 1)
                }
        }
    }

    private var label: some View {
        Text(text)
            .font(.caption.weight(weight))
            .multilineTextAlignment(.leading)
            .lineLimit(1)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
    }
}

struct ChipFlowLayout: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? 0
        guard maxWidth > 0 else {
            let size = subviews.reduce(CGSize.zero) { result, subview in
                let size = subview.sizeThatFits(.unspecified)
                return CGSize(width: max(result.width, size.width), height: result.height + size.height + spacing)
            }
            return CGSize(width: size.width, height: max(size.height - spacing, 0))
        }

        var rowWidth: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalHeight: CGFloat = 0

        for subview in subviews {
            let size = boundedSize(for: subview, maxWidth: maxWidth)
            if rowWidth > 0, rowWidth + spacing + size.width > maxWidth {
                totalHeight += rowHeight + spacing
                rowWidth = size.width
                rowHeight = size.height
            } else {
                rowWidth += rowWidth == 0 ? size.width : spacing + size.width
                rowHeight = max(rowHeight, size.height)
            }
        }

        return CGSize(width: maxWidth, height: totalHeight + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = boundedSize(for: subview, maxWidth: bounds.width)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }

            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }

    private func boundedSize(for subview: LayoutSubview, maxWidth: CGFloat) -> CGSize {
        let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
        return CGSize(width: min(size.width, maxWidth), height: size.height)
    }
}
