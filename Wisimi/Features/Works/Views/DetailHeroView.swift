import SwiftUI
import UIKit
import WisimiCore

struct DetailAmbientBackdrop: View {
    let palette: AmbientPalette
    var height: CGFloat = 420

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        ZStack(alignment: .top) {
            Color(.systemBackground)

            glowLayer
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .clipped()
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .white, location: 0),
                            .init(color: .white.opacity(0.86), location: 0.44),
                            .init(color: .white.opacity(0.28), location: 0.76),
                            .init(color: .clear, location: 1)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.45), value: palette)
    }

    @ViewBuilder
    private var glowLayer: some View {
        if reduceTransparency {
            LinearGradient(
                colors: [
                    Color(colorScheme == .dark ? palette.primary : palette.accent)
                        .opacity(colorScheme == .dark ? 0.36 : 0.16),
                    Color(palette.secondary)
                        .opacity(colorScheme == .dark ? 0.16 : 0.06),
                    .clear
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        } else {
            ZStack {
                LinearGradient(
                    colors: [
                        Color(palette.primary).opacity(colorScheme == .dark ? 0.34 : 0.08),
                        .clear
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )

                RadialGradient(
                    colors: [
                        Color(palette.primary).opacity(colorScheme == .dark ? 0.68 : 0.18),
                        Color(palette.primary).opacity(colorScheme == .dark ? 0.28 : 0.06),
                        .clear
                    ],
                    center: UnitPoint(x: 0.24, y: 0.20),
                    startRadius: 10,
                    endRadius: 280
                )

                RadialGradient(
                    colors: [
                        Color(palette.secondary).opacity(colorScheme == .dark ? 0.56 : 0.14),
                        Color(palette.secondary).opacity(colorScheme == .dark ? 0.20 : 0.05),
                        .clear
                    ],
                    center: UnitPoint(x: 0.82, y: 0.34),
                    startRadius: 10,
                    endRadius: 260
                )

                RadialGradient(
                    colors: [
                        Color(palette.accent).opacity(colorScheme == .dark ? 0.18 : 0.22),
                        Color(palette.accent).opacity(colorScheme == .dark ? 0.05 : 0.08),
                        .clear
                    ],
                    center: UnitPoint(x: 0.50, y: 0.12),
                    startRadius: 8,
                    endRadius: 240
                )
            }
            .blur(radius: 32)
        }
    }
}

struct DetailHero: View {
    let work: WorkPresentation
    let metrics: DetailHeroMetrics
    var onSearch: ((String, String) -> Void)?
    var onlineActionTitle: String?
    var onOpenOnlineWork: (() -> Void)?
    var onImageLoaded: ((URL, UIImage) -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .title3) private var titleFontSize: CGFloat = 19

    private var titleFont: Font {
        .system(size: titleFontSize, weight: .bold)
    }

    private var voiceActorTint: Color {
        Color.green.mix(with: .primary, by: colorScheme == .dark ? 0.12 : 0.24)
    }

    private var showsOnlineAction: Bool {
        onlineActionTitle != nil && onOpenOnlineWork != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            coverView

            VStack(alignment: .leading, spacing: 6) {
                Text(work.title)
                    .font(titleFont)
                    .tracking(-0.38)
                    .lineSpacing(1.5)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .accessibilityAddTraits(.isHeader)

                if metrics.hasCreatorLine {
                    creatorLine
                }

                if !metrics.statItems.isEmpty || showsOnlineAction {
                    statsLine
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var coverView: some View {
        let coverShape = RoundedRectangle(cornerRadius: 16, style: .continuous)

        return Color.clear
            .aspectRatio(4 / 3, contentMode: .fit)
            .overlay {
                if let coverURL = work.coverURL {
                    CoverImage(
                        url: coverURL,
                        cornerRadius: 0,
                        contentMode: .fill,
                        onImageLoaded: onImageLoaded
                    )
                } else {
                    noCoverPlaceholder
                }
            }
            .clipShape(coverShape)
            .background {
                coverShape
                    .fill(Color(.systemBackground))
                    .shadow(
                        color: .black.opacity(colorScheme == .dark ? 0.45 : 0.14),
                        radius: 14,
                        y: 6
                    )
            }
            .accessibilityHidden(true)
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
                .font(.largeTitle.weight(.medium))
                .foregroundStyle(.secondary.opacity(0.65))
                .accessibilityHidden(true)
        }
    }

    private var creatorLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            if let voiceActorsText = metrics.voiceActorsDisplayText {
                voiceActorsControl(text: voiceActorsText)
            }

            if metrics.voiceActorsDisplayText != nil, metrics.circleName != nil {
                Text("·")
                    .font(.subheadline)
                    .foregroundStyle(.tertiary)
                    .fixedSize()
                    .accessibilityHidden(true)
            }

            if let circleName = metrics.circleName {
                circleControl(name: circleName)
            }

            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private func voiceActorsControl(text: String) -> some View {
        if let onSearch {
            if metrics.voiceActorNames.count == 1, let actor = metrics.voiceActorNames.first {
                Button {
                    onSearch("va", actor)
                } label: {
                    voiceActorsLabel(text)
                }
                .buttonStyle(.plain)
                .copyContextMenu(actor, label: "声优名称")
                .accessibilityLabel("声优名称：\(actor)")
            } else {
                Menu {
                    Section("按声优搜索") {
                        ForEach(metrics.voiceActorNames, id: \.self) { actor in
                            Button(actor, systemImage: "magnifyingglass") {
                                onSearch("va", actor)
                            }
                        }
                    }
                    Section {
                        Button("复制声优名称", systemImage: "doc.on.doc") {
                            AppPasteboard.copy(text)
                        }
                    }
                } label: {
                    voiceActorsLabel(text)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("声优名称：\(text)")
            }
        } else {
            voiceActorsLabel(text)
                .copyContextMenu(text, label: "声优名称")
                .accessibilityLabel("声优名称：\(text)")
        }
    }

    private func voiceActorsLabel(_ text: String) -> some View {
        Text(text)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(voiceActorTint)
            .lineLimit(1)
            .truncationMode(.tail)
            .contentShape(.rect)
    }

    @ViewBuilder
    private func circleControl(name: String) -> some View {
        if let onSearch {
            Button {
                onSearch("circle", name)
            } label: {
                circleLabel(name)
            }
            .buttonStyle(.plain)
            .copyContextMenu(name, label: "社团名称")
            .accessibilityLabel("社团名称：\(name)")
        } else {
            circleLabel(name)
                .copyContextMenu(name, label: "社团名称")
                .accessibilityLabel("社团名称：\(name)")
        }
    }

    private func circleLabel(_ name: String) -> some View {
        Text(name)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
            .contentShape(.rect)
    }

    private var statsLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if !metrics.statItems.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    ForEach(metrics.statItems, id: \.self) { item in
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            if item != metrics.statItems.first {
                                Text("·")
                                    .foregroundStyle(.tertiary)
                                    .accessibilityHidden(true)
                            }
                            statItemView(item)
                        }
                    }
                }
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            }

            Spacer(minLength: 0)

            if let onlineActionTitle, let onOpenOnlineWork {
                Button(action: onOpenOnlineWork) {
                    Text("\(onlineActionTitle) \(Text(Image(systemName: "arrow.up.right")).font(.caption2.weight(.semibold)))")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.tint)
                        .lineLimit(1)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityLabel("查看在线详情")
            }
        }
    }

    @ViewBuilder
    private func statItemView(_ item: DetailHeroStatItem) -> some View {
        switch item {
        case .rating(let value):
            Text("\(Text(Image(systemName: "star.fill")).font(.caption2).foregroundStyle(.orange)) \(Text(value).fontWeight(.medium).foregroundStyle(.primary))")
                .accessibilityLabel("评分 \(value)")
        case .catalogCode(let code, let copyLabel):
            Text(code)
                .copyContextMenu(code, label: copyLabel)
                .accessibilityLabel("\(copyLabel)：\(code)")
        case .duration(let value):
            Text(value)
                .accessibilityLabel("时长 \(value)")
        case .subtitle:
            Text("字幕")
                .accessibilityLabel("含字幕")
        case .sales(let value):
            Text(value)
                .accessibilityLabel("销量 \(value)")
        case .diskUsage(let value):
            Text(value)
                .accessibilityLabel("占用空间 \(value)")
        }
    }
}

struct DetailTagsFlow: View {
    let tagNames: [String]
    var onSearch: ((String, String) -> Void)?

    @ViewBuilder
    var body: some View {
        if !tagNames.isEmpty {
            let lastTag = tagNames.last
            ChipFlowLayout(spacing: 4) {
                ForEach(tagNames, id: \.self) { tag in
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        tagControl(tag)
                        if tag != lastTag {
                            Text("·")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func tagControl(_ tag: String) -> some View {
        if let onSearch {
            Button {
                onSearch("tag", tag)
            } label: {
                tagLabel(tag)
            }
            .buttonStyle(.plain)
            .copyContextMenu(tag, label: "标签")
            .accessibilityLabel("标签：\(tag)")
        } else {
            tagLabel(tag)
                .copyContextMenu(tag, label: "标签")
                .accessibilityLabel("标签：\(tag)")
        }
    }

    private func tagLabel(_ tag: String) -> some View {
        Text(tag)
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.vertical, 2)
            .contentShape(.rect)
    }
}
