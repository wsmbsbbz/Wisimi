import SwiftUI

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
        if preset == .custom {
            let trimmed = customModelID.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? AIMultimodalAudioModelPreset.gemini38Flash.rawValue : trimmed
        }
        return preset.rawValue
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

        VStack(alignment: .leading, spacing: 4) {
            Text(preset.subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)

            switch availability {
            case .available(let info):
                HStack(spacing: 6) {
                    if let hint = info.hourlyMultimodalSubtitlePriceHint {
                        Text(hint)
                    }
                    if let ctx = info.contextLengthText {
                        Text("· \(ctx)")
                    }
                    if let duration = durationForEstimate,
                       let est = AIModelCatalog.estimatedMultimodalCostText(slug: effectiveSlug, durationSeconds: duration, in: catalog) {
                        Text("· 本次\(est)")
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            case .notFoundInCatalog:
                Label("该模型未在当前 OpenRouter 目录中找到，请确认拼写或从目录选择", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            case .unknown:
                EmptyView()
            }
        }

        Picker("字幕风格", selection: $style) {
            ForEach(AITranslationStylePreset.allCases) { item in
                Text(item.displayName).tag(item)
            }
        }

        DisclosureGroup("更多音频模型与参数", isExpanded: $isAdvancedExpanded) {
            NavigationLink {
                OpenRouterAudioModelPickerView(preset: $preset, customModelID: $customModelID)
            } label: {
                LabeledContent("从音频目录选择", value: preset == .custom ? effectiveSlug : "浏览全部")
            }

            if preset == .custom {
                TextField("自定义音频 Model ID（如 google/gemini-3.8-flash）", text: $customModelID)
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
        if preset == .custom {
            let trimmed = customModelID.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? AITranslationModelPreset.deepseekChat.rawValue : trimmed
        }
        return preset.rawValue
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

        VStack(alignment: .leading, spacing: 4) {
            Text(preset.subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)

            switch availability {
            case .available(let info):
                HStack(spacing: 6) {
                    if let hint = info.hourlyTranslationPriceHint {
                        Text(hint)
                    }
                    if let ctx = info.contextLengthText {
                        Text("· \(ctx)")
                    }
                    if let duration = durationForEstimate,
                       let est = AIModelCatalog.estimatedCostText(slug: effectiveSlug, durationSeconds: duration, in: catalog) {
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

        Picker("翻译风格", selection: $style) {
            ForEach(AITranslationStylePreset.allCases) { item in
                Text(item.displayName).tag(item)
            }
        }

        DisclosureGroup("高级模型与参数", isExpanded: $isAdvancedExpanded) {
            NavigationLink {
                OpenRouterModelPickerView(preset: $preset, customModelID: $customModelID)
            } label: {
                LabeledContent("从 OpenRouter 目录选择", value: preset == .custom ? effectiveSlug : "浏览全部")
            }

            if preset == .custom {
                TextField("自定义 Model ID（如 deepseek/deepseek-chat）", text: $customModelID)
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
}
