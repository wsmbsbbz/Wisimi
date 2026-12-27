import SwiftUI

struct WorksSearchHeader: View {
    @Binding var searchText: String
    let activeSearchText: String
    let selectedMode: WorksMode
    let summaryText: String?
    var trailingSummaryText: String?
    var isSearchFocused: FocusState<Bool>.Binding
    let onSearch: () -> Void
    let onClearSearch: () -> Void
    let onModeSelected: (WorksMode) -> Void
    let onFilter: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Namespace private var modeTabNamespace

    private var activeTabSelection: WorksMode? {
        activeSearchText.isEmpty ? selectedMode : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            searchRow
            modeTabBar

            if let activeTag = ParsedSearchTag(keyword: activeSearchText) {
                activeTagChip(activeTag)
            }

            if displaySummaryText != nil || trailingSummaryText != nil {
                summaryRow
            }
        }
    }

    private var searchRow: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)

                    TextField("搜索作品 / 声优 / 标签 / RJ号", text: $searchText)
                        .font(.subheadline)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .focused(isSearchFocused)
                        .onSubmit(onSearch)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if !searchText.isEmpty {
                        Button(action: onClearSearch) {
                            Image(systemName: "xmark.circle.fill")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(width: 28, height: 28)
                                .contentShape(.circle)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清空搜索")
                    }
                }
                .padding(.leading, 14)
                .padding(.trailing, searchText.isEmpty ? 14 : 6)
                .frame(height: 42)
                .modifier(HeaderGlassSurface(
                    shape: Capsule(),
                    colorScheme: colorScheme,
                    reduceTransparency: reduceTransparency
                ))

                Button(action: onFilter) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 42, height: 42)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .modifier(HeaderGlassSurface(
                    shape: Circle(),
                    colorScheme: colorScheme,
                    reduceTransparency: reduceTransparency
                ))
                .accessibilityLabel("筛选")
            }
        }
    }

    private var modeTabBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(WorksMode.allCases) { mode in
                    modeTabButton(mode)
                }
            }
            .animation(
                reduceMotion ? nil : .spring(duration: 0.28, bounce: 0.14),
                value: activeTabSelection
            )

            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(height: 0.5)
        }
    }

    private func modeTabButton(_ mode: WorksMode) -> some View {
        let isSelected = activeTabSelection == mode
        return Button {
            onModeSelected(mode)
        } label: {
            Text(mode.shortTabTitle)
                .font(.subheadline.weight(isSelected ? .bold : .medium))
                .foregroundStyle(isSelected ? .primary : .secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.9)
                .padding(.horizontal, 2)
                .padding(.top, 6)
                .padding(.bottom, 9)
                .overlay(alignment: .bottom) {
                    if isSelected {
                        Capsule()
                            .fill(Color.primary)
                            .frame(height: 2.5)
                            .matchedGeometryEffect(id: "works-mode-underline", in: modeTabNamespace)
                    }
                }
                .frame(maxWidth: .infinity)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(mode.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func activeTagChip(_ activeTag: ParsedSearchTag) -> some View {
        Button(action: onClearSearch) {
            HStack(spacing: 6) {
                Text("\(activeTag.prefixLabel)：\(activeTag.value)")
                    .lineLimit(1)
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .modifier(TagChipSurface(
                colorScheme: colorScheme,
                reduceTransparency: reduceTransparency
            ))
            .contentShape(.capsule)
        }
        .buttonStyle(PressFeedbackButtonStyle())
        .accessibilityLabel("\(activeTag.prefixLabel)：\(activeTag.value)")
        .accessibilityHint("轻点清除筛选")
    }

    private var summaryRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let displaySummaryText {
                Text(displaySummaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 8)
            if let trailingSummaryText {
                Text(trailingSummaryText)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .padding(.horizontal, 2)
    }

    private var displaySummaryText: String? {
        guard let summaryText else { return nil }
        guard ParsedSearchTag(keyword: activeSearchText) != nil else { return summaryText }
        let prefix = "搜索：\(activeSearchText)"
        if summaryText.hasPrefix("\(prefix) · ") {
            return String(summaryText.dropFirst(prefix.count + 3))
        }
        return summaryText == prefix ? nil : summaryText
    }
}

private extension WorksMode {
    var shortTabTitle: String {
        switch self {
        case .latest: "最新"
        case .popular: "热门"
        case .favorites: "收藏"
        case .playlists: "播放列表"
        case .recommended: "推荐"
        }
    }
}

private struct HeaderGlassSurface<S: Shape>: ViewModifier {
    let shape: S
    let colorScheme: ColorScheme
    let reduceTransparency: Bool

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(
                    Color(colorScheme == .dark ? .secondarySystemBackground : .systemBackground),
                    in: shape
                )
                .overlay {
                    shape
                        .stroke(Color.primary.opacity(0.14), lineWidth: 1)
                }
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.30 : 0.08), radius: 8, y: 2)
        } else {
            content
                .background {
                    ZStack {
                        shape.fill(.regularMaterial)
                        shape.fill(Color(.systemBackground).opacity(colorScheme == .dark ? 0.34 : 0.56))
                    }
                }
                .glassEffect(.regular.interactive(), in: shape)
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.28 : 0.08), radius: 10, y: 3)
        }
    }
}

private struct TagChipSurface: ViewModifier {
    let colorScheme: ColorScheme
    let reduceTransparency: Bool

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(Color(.secondarySystemBackground), in: Capsule())
                .overlay {
                    Capsule()
                        .stroke(Color.primary.opacity(0.14), lineWidth: 1)
                }
        } else {
            content
                .background(.thinMaterial, in: Capsule())
                .overlay {
                    Capsule()
                        .stroke(
                            Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.10),
                            lineWidth: 0.75
                        )
                }
        }
    }
}

private struct ParsedSearchTag {
    let prefixLabel: String
    let value: String

    init?(keyword: String) {
        guard keyword.hasPrefix("$"), keyword.hasSuffix("$"), keyword.count > 3 else { return nil }
        let inner = keyword.dropFirst().dropLast()
        guard let colon = inner.firstIndex(of: ":") else { return nil }
        let prefix = String(inner[..<colon])
        let value = String(inner[inner.index(after: colon)...])
        guard !value.isEmpty else { return nil }
        switch prefix {
        case "tag": prefixLabel = "标签"
        case "va": prefixLabel = "声优"
        case "circle": prefixLabel = "社团"
        default: return nil
        }
        self.value = value
    }
}
