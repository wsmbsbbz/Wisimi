import SwiftUI
import WisimiCore

struct AIModelPickerView: View {
    let profile: AIProviderProfile
    let apiKey: String?
    let selectedSlug: String
    let mode: AIModelCatalogBrowserMode
    let onSelect: (AIModelInfo) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.aiModelCatalogService) private var envCatalogService
    private let catalogServiceOverride: AIModelCatalogService?

    init(
        profile: AIProviderProfile,
        apiKey: String?,
        selectedSlug: String,
        mode: AIModelCatalogBrowserMode,
        catalogService: AIModelCatalogService? = nil,
        onSelect: @escaping (AIModelInfo) -> Void
    ) {
        self.profile = profile
        self.apiKey = apiKey
        self.selectedSlug = selectedSlug
        self.mode = mode
        self.catalogServiceOverride = catalogService
        self.onSelect = onSelect
    }

    private var catalogService: AIModelCatalogService {
        catalogServiceOverride ?? envCatalogService
    }

    private var title: String {
        switch (profile.wireProtocol, mode) {
        case (.openRouter, .textChat): "OpenRouter 文本目录"
        case (.openRouter, .audioMultimodal): "OpenRouter 音频模型目录"
        case (.openAICompatible, _), (.openAIResponses, _): "可用模型列表"
        }
    }

    private var searchPrompt: String {
        switch mode {
        case .textChat: "搜索模型名称或 ID（如 deepseek / qwen）"
        case .audioMultimodal: "搜索支持音频输入的模型（如 gemini / audio）"
        }
    }

    var body: some View {
        AIModelCatalogBrowser(
            title: title,
            searchPrompt: searchPrompt,
            selectedSlug: selectedSlug,
            mode: mode,
            supportsRichMetadata: profile.capabilities.supportsRichModelCatalog,
            loadCached: { await catalogService.cachedModels(for: profile) },
            loadRemote: { force in
                await catalogService.loadModels(for: profile, apiKey: apiKey, forceRefresh: force)
            }
        ) { model in
            onSelect(model)
            dismiss()
        }
    }
}

enum AIModelCatalogBrowserMode {
    case textChat
    case audioMultimodal
}

private struct AIModelCatalogBrowser: View {
    let title: String
    let searchPrompt: String
    let selectedSlug: String
    let mode: AIModelCatalogBrowserMode
    let supportsRichMetadata: Bool
    let loadCached: () async -> [AIModelInfo]
    let loadRemote: (Bool) async -> [AIModelInfo]
    let onSelect: (AIModelInfo) -> Void

    @State private var models: [AIModelInfo] = []
    @State private var searchText = ""
    @State private var isLoading = false

    private var filteredModels: [AIModelInfo] {
        let base: [AIModelInfo]
        switch (supportsRichMetadata, mode) {
        case (true, .textChat):
            base = models.filter(\.supportsTextChat)
        case (true, .audioMultimodal):
            base = models.filter(\.supportsAudioInput)
        case (false, _):
            base = models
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
                ProgressView("正在拉取模型列表…")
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

                                if model.name != model.id {
                                    Text(model.id)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }

                                if supportsRichMetadata {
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

struct AISubtitleAdvancedSettingsView: View {
    @Bindable var preferences: AISubtitlePreferences
    let catalog: [AIModelInfo]
    var accountStore: AIProviderAccountStore

    private var profile: AIProviderProfile {
        accountStore.activeProfile
    }

    private var capabilities: AIProviderCapabilities {
        profile.capabilities
    }

    private var multimodalAvailability: AIModelAvailability {
        AIModelCatalog.resolveStatus(slug: preferences.effectiveMultimodalModelID(for: profile.id), in: catalog)
    }

    private var translationAvailability: AIModelAvailability {
        AIModelCatalog.resolveStatus(slug: preferences.effectiveTranslationModelID(for: profile.id), in: catalog)
    }

    var body: some View {
        Form {
            Section("译文风格") {
                Picker("风格预设", selection: $preferences.translationStyle) {
                    ForEach(AITranslationStylePreset.allCases) { item in
                        Text(item.displayName).tag(item)
                    }
                }
            }

            if capabilities.supportsRichModelCatalog {
                openRouterModelSections
            } else {
                customEndpointModelSections
            }

            Section {
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent("采样温度 (Temperature)", value: String(format: "%.2f", preferences.temperature))
                        .monospacedDigit()
                    Slider(value: $preferences.temperature, in: 0.1...0.7, step: 0.05) {
                        Text("采样温度")
                    }
                    .labelsHidden()
                }

                if capabilities.supportsProviderRoutingSort {
                    Picker("路由偏好", selection: $preferences.providerSort) {
                        ForEach(AIProviderRoutingSort.allCases) { item in
                            Text(item.displayName).tag(item)
                        }
                    }
                }
            } header: {
                Text(capabilities.supportsProviderRoutingSort ? "推理与路由参数" : "推理参数")
            } footer: {
                Text("这些参数仅影响云端模型，普通用户保持默认即可。")
            }
        }
        .navigationTitle("高级模型与参数")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private var openRouterModelSections: some View {
        Section("音频听译模型") {
            Picker("预设模型", selection: $preferences.multimodalModelPreset) {
                ForEach(AIMultimodalAudioModelPreset.allCases) { item in
                    Text(item.displayName).tag(item)
                }
            }

            AIModelStatusRows(
                subtitle: preferences.multimodalModelPreset.subtitle,
                availability: multimodalAvailability,
                hourlyPriceHint: { $0.hourlyMultimodalSubtitlePriceHint },
                estimatedCostText: { nil }
            )

            NavigationLink {
                AIModelPickerView(
                    profile: profile,
                    apiKey: accountStore.activeAPIKeyOrNil(),
                    selectedSlug: preferences.effectiveMultimodalModelID(for: .openRouter),
                    mode: .audioMultimodal
                ) { model in
                    preferences.applySelectedMultimodalModelSlug(model.id, for: .openRouter)
                }
            } label: {
                LabeledContent(
                    "从音频模型目录选择",
                    value: preferences.multimodalModelPreset == .custom
                        ? preferences.effectiveMultimodalModelID(for: .openRouter)
                        : "浏览全部"
                )
            }

            if preferences.multimodalModelPreset == .custom {
                TextField("自定义音频 Model ID（如 google/gemini-3.8-flash）", text: $preferences.customMultimodalModelID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.subheadline.monospaced())
            }
        }

        Section("文本字幕翻译模型") {
            Picker("预设模型", selection: $preferences.translationModelPreset) {
                ForEach(AITranslationModelPreset.allCases) { item in
                    Text(item.displayName).tag(item)
                }
            }

            AIModelStatusRows(
                subtitle: preferences.translationModelPreset.subtitle,
                availability: translationAvailability,
                hourlyPriceHint: { $0.hourlyTranslationPriceHint },
                estimatedCostText: { nil }
            )

            NavigationLink {
                AIModelPickerView(
                    profile: profile,
                    apiKey: accountStore.activeAPIKeyOrNil(),
                    selectedSlug: preferences.effectiveTranslationModelID(for: .openRouter),
                    mode: .textChat
                ) { model in
                    preferences.applySelectedModelSlug(model.id, for: .openRouter)
                }
            } label: {
                LabeledContent(
                    "从文本模型目录选择",
                    value: preferences.translationModelPreset == .custom
                        ? preferences.effectiveTranslationModelID(for: .openRouter)
                        : "浏览全部"
                )
            }

            if preferences.translationModelPreset == .custom {
                TextField("自定义 Model ID（如 deepseek/deepseek-chat）", text: $preferences.customTranslationModelID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.subheadline.monospaced())
            }
        }
    }

    @ViewBuilder
    private var customEndpointModelSections: some View {
        Section {
            TextField("音频听译 Model ID（默认 \(AISubtitlePreferences.defaultCustomOpenAIMultimodalModelID)）",
                      text: $preferences.customOpenAIMultimodalModelID)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.subheadline.monospaced())

            NavigationLink {
                AIModelPickerView(
                    profile: profile,
                    apiKey: accountStore.activeAPIKeyOrNil(),
                    selectedSlug: preferences.effectiveMultimodalModelID(for: .customOpenAI),
                    mode: .audioMultimodal
                ) { model in
                    preferences.applySelectedMultimodalModelSlug(model.id, for: .customOpenAI)
                }
            } label: {
                LabeledContent("从接口拉取模型列表", value: preferences.effectiveMultimodalModelID(for: .customOpenAI))
            }
        } header: {
            Text("音频听译模型")
        } footer: {
            Text("支持 /v1/chat/completions（input_audio）或 /v1/responses 协议（可在服务商配置中切换接口协议）；不支持音频输入的端点请改用「本地离线识别 + 云端文本翻译」。")
        }

        Section {
            TextField("文本翻译 Model ID（默认 \(AISubtitlePreferences.defaultCustomOpenAITranslationModelID)）",
                      text: $preferences.customOpenAITranslationModelID)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.subheadline.monospaced())

            NavigationLink {
                AIModelPickerView(
                    profile: profile,
                    apiKey: accountStore.activeAPIKeyOrNil(),
                    selectedSlug: preferences.effectiveTranslationModelID(for: .customOpenAI),
                    mode: .textChat
                ) { model in
                    preferences.applySelectedModelSlug(model.id, for: .customOpenAI)
                }
            } label: {
                LabeledContent("从接口拉取模型列表", value: preferences.effectiveTranslationModelID(for: .customOpenAI))
            }
        } header: {
            Text("文本字幕翻译模型")
        } footer: {
            Text("兼容标准 /chat/completions 与 /responses 文本模型（如 deepseek-chat、qwen-plus、gpt-4o-mini）。")
        }
    }
}

private struct AIModelStatusRows: View {
    let subtitle: String
    let availability: AIModelAvailability
    let hourlyPriceHint: (AIModelInfo) -> String?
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
                Label("该模型未在当前模型目录中找到，可能已下线或拼写有误", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            case .unknown:
                EmptyView()
            }
        }
    }
}
