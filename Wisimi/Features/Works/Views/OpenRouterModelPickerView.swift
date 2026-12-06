import SwiftUI
import WisimiCore

struct OpenRouterModelPickerView: View {
    @Binding var preset: AITranslationModelPreset
    @Binding var customModelID: String
    let catalogService: OpenRouterCatalogService

    @Environment(\.dismiss) private var dismiss

    init(
        preset: Binding<AITranslationModelPreset>,
        customModelID: Binding<String>,
        catalogService: OpenRouterCatalogService = .shared
    ) {
        _preset = preset
        _customModelID = customModelID
        self.catalogService = catalogService
    }

    private var selectedSlug: String {
        if preset == .custom {
            return customModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return preset.rawValue
    }

    var body: some View {
        OpenRouterModelCatalogBrowser(
            title: "OpenRouter 文本目录",
            searchPrompt: "搜索模型名称或 ID（如 deepseek / qwen）",
            selectedSlug: selectedSlug,
            mode: .textChat,
            loadCached: { await catalogService.cachedModels() },
            loadRemote: { force in await catalogService.loadModels(forceRefresh: force) }
        ) { model in
            let matched = AITranslationModelPreset.matching(slug: model.id)
            preset = matched
            if matched == .custom {
                customModelID = model.id
            }
            dismiss()
        }
    }
}

struct OpenRouterAudioModelPickerView: View {
    @Binding var preset: AIMultimodalAudioModelPreset
    @Binding var customModelID: String
    let catalogService: OpenRouterCatalogService

    @Environment(\.dismiss) private var dismiss

    init(
        preset: Binding<AIMultimodalAudioModelPreset>,
        customModelID: Binding<String>,
        catalogService: OpenRouterCatalogService = .shared
    ) {
        _preset = preset
        _customModelID = customModelID
        self.catalogService = catalogService
    }

    private var selectedSlug: String {
        if preset == .custom {
            return customModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return preset.rawValue
    }

    var body: some View {
        OpenRouterModelCatalogBrowser(
            title: "OpenRouter 音频模型目录",
            searchPrompt: "搜索音频多模态模型（如 gemini / audio）",
            selectedSlug: selectedSlug,
            mode: .audioMultimodal,
            loadCached: { await catalogService.cachedModels() },
            loadRemote: { force in await catalogService.loadModels(forceRefresh: force) }
        ) { model in
            let matched = AIMultimodalAudioModelPreset.matching(slug: model.id)
            preset = matched
            if matched == .custom {
                customModelID = model.id
            }
            dismiss()
        }
    }
}

private enum OpenRouterCatalogBrowserMode {
    case textChat
    case audioMultimodal
}

private struct OpenRouterModelCatalogBrowser: View {
    let title: String
    let searchPrompt: String
    let selectedSlug: String
    let mode: OpenRouterCatalogBrowserMode
    let loadCached: () async -> [OpenRouterModelInfo]
    let loadRemote: (Bool) async -> [OpenRouterModelInfo]
    let onSelect: (OpenRouterModelInfo) -> Void

    @State private var models: [OpenRouterModelInfo] = []
    @State private var searchText = ""
    @State private var isLoading = false

    private var filteredModels: [OpenRouterModelInfo] {
        let base: [OpenRouterModelInfo]
        switch mode {
        case .textChat:
            base = models.filter(\.supportsTextChat)
        case .audioMultimodal:
            base = models.filter(\.supportsAudioInput)
        }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return base }
        return base.filter {
            $0.id.lowercased().contains(query) || $0.name.lowercased().contains(query)
        }
    }

    var body: some View {
        List {
            if isLoading && models.isEmpty {
                ProgressView("正在拉取 OpenRouter 模型目录…")
                    .frame(maxWidth: .infinity, alignment: .center)
            } else if filteredModels.isEmpty {
                ContentUnavailableView(
                    models.isEmpty ? "暂无目录数据" : "没有匹配的模型",
                    systemImage: "magnifyingglass",
                    description: Text(models.isEmpty ? "可下拉刷新或返回直接手填 Model ID。" : "尝试更换关键词，或返回手填 Model ID。")
                )
            } else {
                ForEach(filteredModels) { model in
                    Button {
                        onSelect(model)
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(model.name)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)

                                Text(model.id)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)

                                HStack(spacing: 8) {
                                    switch mode {
                                    case .textChat:
                                        if let price = model.hourlyTranslationPriceHint {
                                            Text(price)
                                        }
                                    case .audioMultimodal:
                                        if let price = model.hourlyMultimodalSubtitlePriceHint {
                                            Text(price)
                                        }
                                    }
                                    if let ctx = model.contextLengthText {
                                        Text(ctx)
                                    }
                                }
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                            if model.id == selectedSlug {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(Color.accentColor)
                                    .font(.subheadline.weight(.semibold))
                            }
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: searchPrompt)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await reload(force: true) }
                } label: {
                    if isLoading {
                        ProgressView()
                    } else {
                        Label("刷新目录", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(isLoading)
            }
        }
        .refreshable {
            await reload(force: true)
        }
        .task {
            let cached = await loadCached()
            if !cached.isEmpty {
                models = cached
            }
            await reload(force: cached.isEmpty)
        }
    }

    private func reload(force: Bool) async {
        isLoading = true
        defer { isLoading = false }
        models = await loadRemote(force)
    }
}

struct AIMultimodalAudioConfigurationRows: View {
    @Binding var preset: AIMultimodalAudioModelPreset
    @Binding var customModelID: String
    @Binding var style: AITranslationStylePreset
    @Binding var temperature: Double
    @Binding var providerSort: OpenRouterProviderSort
    let catalog: [OpenRouterModelInfo]
    var durationForEstimate: TimeInterval? = nil

    @State private var isAdvancedExpanded = false

    private var effectiveSlug: String {
        preset.resolvedModelID(custom: customModelID)
    }

    private var availability: AIModelAvailability {
        AIModelCatalog.resolveStatus(slug: effectiveSlug, in: catalog)
    }

    var body: some View {
        Picker("音频模型", selection: $preset) {
            ForEach(AIMultimodalAudioModelPreset.allCases) { item in
                Text(item.displayName).tag(item)
            }
        }

        OpenRouterModelStatusRows(
            subtitle: preset.subtitle,
            availability: availability,
            hourlyPriceHint: { $0.hourlyMultimodalSubtitlePriceHint },
            estimatedCostText: {
                durationForEstimate.flatMap {
                    AIModelCatalog.estimatedMultimodalCostText(slug: effectiveSlug, durationSeconds: $0, in: catalog)
                }
            }
        )

        Picker("译文风格", selection: $style) {
            ForEach(AITranslationStylePreset.allCases) { item in
                Text(item.displayName).tag(item)
            }
        }

        DisclosureGroup("模型与高级参数", isExpanded: $isAdvancedExpanded) {
            NavigationLink {
                OpenRouterAudioModelPickerView(preset: $preset, customModelID: $customModelID)
            } label: {
                LabeledContent("从模型目录选择", value: preset == .custom ? effectiveSlug : "浏览全部")
            }

            OpenRouterAdvancedParametersRows(
                isCustom: preset == .custom,
                customPlaceholder: "自定义音频 Model ID（如 google/gemini-3.8-flash）",
                customModelID: $customModelID,
                temperature: $temperature,
                providerSort: $providerSort
            )
        }
    }
}

struct AITranslationConfigurationRows: View {
    @Binding var preset: AITranslationModelPreset
    @Binding var customModelID: String
    @Binding var style: AITranslationStylePreset
    @Binding var temperature: Double
    @Binding var providerSort: OpenRouterProviderSort
    let catalog: [OpenRouterModelInfo]
    var durationForEstimate: TimeInterval? = nil

    @State private var isAdvancedExpanded = false

    private var effectiveSlug: String {
        preset.resolvedModelID(custom: customModelID)
    }

    private var availability: AIModelAvailability {
        AIModelCatalog.resolveStatus(slug: effectiveSlug, in: catalog)
    }

    var body: some View {
        Picker("翻译模型", selection: $preset) {
            ForEach(AITranslationModelPreset.allCases) { item in
                Text(item.displayName).tag(item)
            }
        }

        OpenRouterModelStatusRows(
            subtitle: preset.subtitle,
            availability: availability,
            hourlyPriceHint: { $0.hourlyTranslationPriceHint },
            estimatedCostText: {
                durationForEstimate.flatMap {
                    AIModelCatalog.estimatedCostText(slug: effectiveSlug, durationSeconds: $0, in: catalog)
                }
            }
        )

        Picker("译文风格", selection: $style) {
            ForEach(AITranslationStylePreset.allCases) { item in
                Text(item.displayName).tag(item)
            }
        }

        DisclosureGroup("模型与高级参数", isExpanded: $isAdvancedExpanded) {
            NavigationLink {
                OpenRouterModelPickerView(preset: $preset, customModelID: $customModelID)
            } label: {
                LabeledContent("从模型目录选择", value: preset == .custom ? effectiveSlug : "浏览全部")
            }

            OpenRouterAdvancedParametersRows(
                isCustom: preset == .custom,
                customPlaceholder: "自定义 Model ID（如 deepseek/deepseek-chat）",
                customModelID: $customModelID,
                temperature: $temperature,
                providerSort: $providerSort
            )
        }
    }
}

private struct OpenRouterModelStatusRows: View {
    let subtitle: String
    let availability: AIModelAvailability
    let hourlyPriceHint: (OpenRouterModelInfo) -> String?
    let estimatedCostText: () -> String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)

            switch availability {
            case .available(let info):
                HStack(spacing: 6) {
                    if let hint = hourlyPriceHint(info) {
                        Text(hint)
                    }
                    if let ctx = info.contextLengthText {
                        Text("· \(ctx)")
                    }
                    if let est = estimatedCostText() {
                        Text("· 本次\(est)")
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            case .notFoundInCatalog:
                Label("该模型未在当前 OpenRouter 目录中找到，可能已下线或拼写有误", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            case .unknown:
                EmptyView()
            }
        }
    }
}

private struct OpenRouterAdvancedParametersRows: View {
    let isCustom: Bool
    let customPlaceholder: String
    @Binding var customModelID: String
    @Binding var temperature: Double
    @Binding var providerSort: OpenRouterProviderSort

    var body: some View {
        if isCustom {
            TextField(customPlaceholder, text: $customModelID)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.subheadline.monospaced())
        }

        VStack(alignment: .leading, spacing: 6) {
            LabeledContent("采样温度 (Temperature)", value: String(format: "%.2f", temperature))
                .monospacedDigit()
            Slider(value: $temperature, in: 0.1...0.7, step: 0.05) {
                Text("采样温度")
            }
            .labelsHidden()
        }

        Picker("路由偏好", selection: $providerSort) {
            ForEach(OpenRouterProviderSort.allCases) { item in
                Text(item.displayName).tag(item)
            }
        }
    }
}
