import SwiftUI

struct WorksSearchHeader: View {
    @Binding var searchText: String
    let activeSearchText: String
    let selectedMode: WorksMode
    let summaryText: String?
    var isSearchFocused: FocusState<Bool>.Binding
    let onSearch: () -> Void
    let onClearSearch: () -> Void
    let onModeSelected: (WorksMode) -> Void
    let onFilter: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)

                    TextField("搜索作品 / 标签 / 声优 / RJ号", text: $searchText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .focused(isSearchFocused)
                        .onSubmit(onSearch)

                    if !searchText.isEmpty {
                        Button {
                            onClearSearch()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清空搜索")
                    }
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(.background, in: .rect(cornerRadius: 8))

                Button(action: onFilter) {
                    Image(systemName: "slider.horizontal.3")
                        .frame(width: 42, height: 42)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("筛选")
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(WorksMode.allCases) { mode in
                        let isSelected = selectedMode == mode && activeSearchText.isEmpty
                        Button {
                            onModeSelected(mode)
                        } label: {
                            Label(mode.title, systemImage: mode.systemImage)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .foregroundStyle(isSelected ? .white : .primary)
                                .background(
                                    isSelected ? Color.accentColor : Color.secondary.opacity(0.18),
                                    in: .capsule
                                )
                                .contentShape(.capsule)
                        }
                        .buttonStyle(PressFeedbackButtonStyle())
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
                .padding(.vertical, 1)
            }

            if let activeTag = ParsedSearchTag(keyword: activeSearchText) {
                Button(action: onClearSearch) {
                    Label("\(activeTag.prefixLabel)：\(activeTag.value)", systemImage: "xmark.circle.fill")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if let displaySummaryText {
                Text(displaySummaryText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(10)
        .background(.regularMaterial, in: .rect(cornerRadius: 8))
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
