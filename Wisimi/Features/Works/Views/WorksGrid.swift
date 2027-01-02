import SwiftUI
import WisimiCore

struct MasonryGrid: View {
    private let columnSpacing: CGFloat = 11
    private let rowSpacing: CGFloat = 14

    let works: [WorkPresentation]
    let onSelect: (WorkReference) -> Void
    var onSearchQuery: ((String) -> Void)?
    var selectsCatalogCover = false
    @State private var availableWidth: CGFloat = 0

    private var leftColumn: [WorkPresentation] {
        works.enumerated().compactMap { index, work in
            index.isMultiple(of: 2) ? work : nil
        }
    }

    private var rightColumn: [WorkPresentation] {
        works.enumerated().compactMap { index, work in
            index.isMultiple(of: 2) ? nil : work
        }
    }

    private var columnWidth: CGFloat {
        max(floor((availableWidth - columnSpacing) / 2), 0)
    }

    var body: some View {
        VStack(spacing: 0) {
            Color.clear
                .frame(height: 0)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.width
                } action: { width in
                    availableWidth = width
                }

            if columnWidth > 0 {
                HStack(alignment: .top, spacing: columnSpacing) {
                    column(leftColumn)
                    column(rightColumn)
                }
                .frame(width: availableWidth, alignment: .leading)
            }
        }
    }

    private func column(_ works: [WorkPresentation]) -> some View {
        LazyVStack(spacing: rowSpacing) {
            ForEach(works) { work in
                Button {
                    onSelect(work.id)
                } label: {
                    WorkRow(work: work, width: columnWidth, selectsCatalogCover: selectsCatalogCover)
                }
                .buttonStyle(.plain)
                .contextMenu {
                    workContextMenu(for: work)
                } preview: {
                    WorkContextPreviewCard(work: work)
                }
                .frame(width: columnWidth)
            }
        }
        .frame(width: columnWidth, alignment: .top)
    }

    @ViewBuilder
    private func workContextMenu(for work: WorkPresentation) -> some View {
        Button("复制作品标题", systemImage: "doc.on.doc") {
            AppPasteboard.copy(work.title)
        }

        if let onSearchQuery {
            let voiceActors = work.trimmedVoiceActors.compactMap { actor in
                WorksBrowserState.quickFilterQuery(prefix: "va", name: actor.name).map { (actor, $0) }
            }
            let circle = work.trimmedCircleName.flatMap { name in
                WorksBrowserState.quickFilterQuery(prefix: "circle", name: name).map { (name, $0) }
            }
            let tags = work.trimmedTags.compactMap { tag in
                WorksBrowserState.quickFilterQuery(prefix: "tag", name: tag.name).map { (tag, $0) }
            }

            if !voiceActors.isEmpty || circle != nil || !tags.isEmpty {
                Divider()
            }

            if !voiceActors.isEmpty {
                Menu("按声优筛选", systemImage: "person.wave.2") {
                    ForEach(voiceActors, id: \.0.id) { actor, query in
                        Button(actor.name) {
                            onSearchQuery(query)
                        }
                    }
                }
            }

            if let (circleName, query) = circle {
                Button("社团：\(circleName)", systemImage: "building.2") {
                    onSearchQuery(query)
                }
            }

            if !tags.isEmpty {
                Menu("按标签筛选", systemImage: "tag") {
                    ForEach(tags, id: \.0.id) { tag, query in
                        Button(tag.name) {
                            onSearchQuery(query)
                        }
                    }
                }
            }
        }
    }
}

struct WorkContextPreviewCard: View {
    private let previewWidth: CGFloat = 320
    private let contentPadding: CGFloat = 14

    let work: WorkPresentation

    private var coverSize: CGSize {
        let width = previewWidth - contentPadding * 2
        return CGSize(width: width, height: width * 3 / 4)
    }

    private var ratingText: String? {
        guard let rating = work.rating, rating > 0 else { return nil }
        return String(format: "%.1f", rating)
    }

    private var durationText: String? {
        guard let duration = work.duration else { return nil }
        return PlayerTimelineIndex.formatPlaybackTime(duration)
    }

    private var hasMetaRow: Bool {
        ratingText != nil || durationText != nil || work.formattedDiskUsage != nil || work.hasSubtitle
    }

    private var voiceActors: [NameItem] {
        work.trimmedVoiceActors
    }

    private var circleName: String? {
        work.trimmedCircleName
    }

    private var tags: [NameItem] {
        work.trimmedTags
    }

    private var hasChips: Bool {
        !voiceActors.isEmpty || circleName != nil || !tags.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            CoverImage(
                url: work.coverURL,
                cornerRadius: 16,
                size: coverSize,
                contentMode: .fill
            )
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
            }
            .accessibilityHidden(true)

            Text(work.title)
                .font(.headline.weight(.semibold))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)

            if hasMetaRow {
                metaRow
            }

            if hasChips {
                VStack(alignment: .leading, spacing: 6) {
                    if !voiceActors.isEmpty {
                        chipRow(voiceActors) { VoiceActorChip(text: $0) }
                    }
                    if let circleName {
                        CircleChip(text: circleName)
                    }
                    if !tags.isEmpty {
                        chipRow(tags) { TagChip(text: $0) }
                    }
                }
            }
        }
        .padding(contentPadding)
        .frame(width: previewWidth, alignment: .leading)
        .frame(maxHeight: previewWidth * 1.5)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(.systemBackground))
    }

    private func chipRow<Chip: View>(_ items: [NameItem], chip: @escaping (String) -> Chip) -> some View {
        let visible = items.prefix(2)
        return HStack(spacing: 6) {
            ForEach(visible) { item in
                chip(item.name)
            }
            if items.count > visible.count {
                chip("+\(items.count - visible.count)")
                    .fixedSize()
            }
        }
    }

    private var metaRow: some View {
        HStack(spacing: 10) {
            if let ratingText {
                HStack(spacing: 3) {
                    Image(systemName: "star.fill")
                        .foregroundStyle(.orange)
                    Text(ratingText)
                        .monospacedDigit()
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("评分 \(ratingText)")
            }

            if let durationText {
                HStack(spacing: 3) {
                    Image(systemName: "clock")
                    Text(durationText)
                        .monospacedDigit()
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("时长 \(durationText)")
            }

            if let diskUsageText = work.formattedDiskUsage {
                HStack(spacing: 3) {
                    Image(systemName: "internaldrive")
                    Text(diskUsageText)
                        .monospacedDigit()
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("占用空间 \(diskUsageText)")
            }

            if work.hasSubtitle {
                HStack(spacing: 3) {
                    Image(systemName: "captions.bubble")
                    Text("字幕")
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color(.secondarySystemBackground), in: .capsule)
                .overlay {
                    Capsule()
                        .stroke(.quaternary, lineWidth: 1)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("含字幕")
            }
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
    }
}
