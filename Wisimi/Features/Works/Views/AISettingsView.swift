import SwiftUI
import WisimiCore

struct AISettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.aiProviderAccountStore) private var accountStore
    @Environment(\.aiSubtitlePreferences) private var preferences
    @Environment(\.aiModelCatalogService) private var catalogService
    let narrationSettings: AINarrationSettings
    @State private var modelCatalog: [AIModelInfo] = []
    @State private var path: [AISettingsRoute]

    init(narrationSettings: AINarrationSettings) {
        self.narrationSettings = narrationSettings
        #if DEBUG
        let debugScreen = ProcessInfo.processInfo.environment["WISIMI_DEBUG_SCREEN"]
        let startsAtCredentials = debugScreen == "openrouter-credentials" || debugScreen == "ai-credentials"
        _path = State(initialValue: startsAtCredentials ? [.providerCredentials] : [])
        #else
        _path = State(initialValue: [])
        #endif
    }

    private var catalogRefreshKey: String {
        "\(accountStore.activeProviderID.rawValue)|\(accountStore.credentialRevision)"
    }

    var body: some View {
        NavigationStack(path: $path) {
            Form {
                AIProviderSummarySection(accountStore: accountStore)
                AISubtitleSettingsSection(preferences: preferences, catalog: modelCatalog, accountStore: accountStore)
                AINarrationSettingsSection(settings: narrationSettings, accountStore: accountStore)

                if let runtimeNotice = narrationSettings.runtimeNotice, narrationSettings.isEnabled {
                    Section("旁白运行状态") {
                        Label(runtimeNotice, systemImage: "waveform")
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("AI 语音旁白状态：\(runtimeNotice)")
                    }
                }
            }
            .navigationTitle("AI 设置")
            .navigationBarTitleDisplayMode(.inline)
            .task(id: catalogRefreshKey) {
                modelCatalog = await catalogService.loadModels(
                    for: accountStore.activeProfile,
                    apiKey: accountStore.activeAPIKeyOrNil()
                )
                await accountStore.refreshKeyInfoIfConfigured()
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .navigationDestination(for: AISettingsRoute.self) { route in
                switch route {
                case .providerCredentials:
                    AIProviderCredentialsView(accountStore: accountStore)
                }
            }
        }
    }
}

private struct AINarrationSettingsSection: View {
    @Bindable var settings: AINarrationSettings
    var accountStore: AIProviderAccountStore
    @State private var isVoicePreviewConfirmationPresented = false

    private var supportsPaidTTS: Bool {
        accountStore.activeProfile.capabilities.supportsOpenRouterTTS
    }

    var body: some View {
        Section {
            Toggle("开启 AI 语音旁白", isOn: $settings.isEnabled)
        } header: {
            Text("AI 语音旁白")
        } footer: {
            Text(settings.isEnabled
                 ? "播放带字幕音频时预生成接下来 5 条旁白；付费服务不可用时回退免费 Edge TTS。"
                 : "开启后可在播放带中文字幕的作品时叠加 AI 语音旁白。")
        }

        if settings.isEnabled {
            Section {
                if supportsPaidTTS {
                    Picker("旁白模型", selection: $settings.model) {
                        ForEach(TTSModelID.allCases) { model in
                            Text(model.displayName).tag(model)
                        }
                    }
                    .accessibilityLabel("AI 语音旁白模型")
                    .accessibilityValue(settings.model.displayName)
                } else {
                    LabeledContent("旁白模型", value: TTSModelID.edge.displayName)
                        .accessibilityLabel("AI 语音旁白模型")
                        .accessibilityValue(TTSModelID.edge.displayName)
                }

                if settings.model.capabilities.supportsVoiceSelection {
                    Picker("音色", selection: $settings.voiceID) {
                        ForEach(settings.model.capabilities.voices) { voice in
                            Text(voice.displayName).tag(voice.id)
                        }
                    }
                    .accessibilityLabel("旁白音色")
                    .accessibilityValue(settings.selectedVoice.displayName)
                }

                if settings.model.capabilities.supportsExpressionSelection {
                    Picker("表达", selection: $settings.expressionPreset) {
                        ForEach(settings.model.capabilities.expressions) { preset in
                            Text(preset.displayName).tag(preset)
                        }
                    }
                    .accessibilityLabel("表达预设")
                    .accessibilityValue(settings.expressionPreset.displayName)
                }

                if settings.model.capabilities.supportsInlineEffectSelection {
                    Picker("句内效果", selection: $settings.inlineEffectPreset) {
                        ForEach(settings.model.capabilities.inlineEffects) { effect in
                            Text(effect.displayName).tag(effect)
                        }
                    }
                    .accessibilityLabel("句内声音效果")
                    .accessibilityValue(settings.inlineEffectPreset.displayName)
                }

                if supportsPaidTTS && settings.model.provider == .openRouter && accountStore.isActiveConfigured {
                    Button {
                        isVoicePreviewConfirmationPresented = true
                    } label: {
                        HStack {
                            Text("试听当前音色（付费）")
                            Spacer()
                            if case .testing = settings.voicePreviewState {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(settings.voicePreviewState == .testing)
                }

                if settings.voicePreviewState != .idle {
                    VoicePreviewStatusRow(state: settings.voicePreviewState)
                }
            } header: {
                Text("音色与表达")
            } footer: {
                if !supportsPaidTTS {
                    Text("当前服务商（\(accountStore.activeProfile.displayName)）暂不支持付费语音旁白，将使用免费 Edge TTS。")
                } else if settings.model.provider == .openRouter && !accountStore.isActiveConfigured {
                    Text("尚未配置 OpenRouter API Key，播放时将使用 Edge TTS。")
                } else {
                    Text(capabilityText)
                }
            }
            .alert("将消耗少量 OpenRouter 额度", isPresented: $isVoicePreviewConfirmationPresented) {
                Button("取消", role: .cancel) {}
                Button("继续试听") {
                    Task { await settings.testVoicePreview() }
                }
            } message: {
                Text("将使用 \(settings.previewModel.displayName) 的「\(settings.previewVoice.displayName)」音色合成短句，以验证当前模型与音色可用。")
            }

            Section {
                NarrationValueSliderRow(
                    title: "旁白音量",
                    valueText: volumeText,
                    value: $settings.volume,
                    range: 0...1,
                    step: 0.01
                )

                if let speechRateRange = settings.model.speechRateRange {
                    NarrationValueSliderRow(
                        title: "生成语速",
                        valueText: speechRateText,
                        value: $settings.maxSpeechRate,
                        range: speechRateRange,
                        step: 0.05
                    )
                }
            } header: {
                Text("声音混合")
            } footer: {
                Text("调节旁白叠加在原声上的音量比例与朗读语速。")
            }
        }
    }

    private var capabilityText: String {
        switch settings.model {
        case .edge:
            "免费兜底，使用固定晓晓音色并支持基础语速调整。"
        case .minimaxTurbo:
            "生成较快，支持 6 种 ASMR 女音、语速和句内声音效果。"
        case .minimaxHD:
            "优先保证音质，支持 6 种 ASMR 女音、语速和句内声音效果。"
        case .geminiFlashPreview:
            "实验性模型，支持精选音色和有限的表达设置。"
        }
    }

    private var volumeText: String {
        "\(Int((settings.volume * 100).rounded()))%"
    }

    private var speechRateText: String {
        "\(String(format: "%.2f", settings.maxSpeechRate))x"
    }
}

private struct NarrationValueSliderRow: View {
    let title: String
    let valueText: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent(title, value: valueText)
                .monospacedDigit()

            Slider(value: $value, in: range, step: step) {
                Text(title)
            }
            .labelsHidden()
            .accessibilityLabel(title)
            .accessibilityValue(valueText)
        }
    }
}

private struct AISubtitleSettingsSection: View {
    @Bindable var preferences: AISubtitlePreferences
    let catalog: [AIModelInfo]
    var accountStore: AIProviderAccountStore

    private var activeModelDisplayValue: String {
        if accountStore.activeProfile.capabilities.supportsRichModelCatalog {
            return preferences.multimodalModelPreset.displayName
        }
        return preferences.effectiveMultimodalModelID(for: accountStore.activeProviderID)
    }

    var body: some View {
        Section {
            Picker("默认方案", selection: $preferences.defaultServiceMode) {
                ForEach(AISubtitleServiceMode.allCases) { mode in
                    Text(mode.displayTitle).tag(mode)
                }
            }

            Picker("默认原声语言", selection: $preferences.defaultSourceLanguage) {
                ForEach(AISubtitleLanguage.allCases) { lang in
                    Text(lang.displayName).tag(lang)
                }
            }

            Toggle("默认生成中文双语", isOn: $preferences.defaultTranslateToChinese)

            if preferences.defaultServiceMode == .cloudAI {
                Picker("译文风格", selection: $preferences.translationStyle) {
                    ForEach(AITranslationStylePreset.allCases) { item in
                        Text(item.displayName).tag(item)
                    }
                }

                NavigationLink {
                    AISubtitleAdvancedSettingsView(
                        preferences: preferences,
                        catalog: catalog,
                        accountStore: accountStore
                    )
                } label: {
                    LabeledContent("高级模型与参数", value: activeModelDisplayValue)
                }
            }
        } header: {
            Text("AI 字幕")
        } footer: {
            Text(preferences.defaultServiceMode.subtitleDescription)
        }
    }
}

private struct AIProviderSummarySection: View {
    var accountStore: AIProviderAccountStore

    private var statusText: String {
        let configuredText = accountStore.isActiveConfigured ? "已配置" : "未配置"
        return "\(accountStore.activeProfile.displayName) · \(configuredText)"
    }

    var body: some View {
        Section {
            NavigationLink(value: AISettingsRoute.providerCredentials) {
                HStack(spacing: 12) {
                    Label("AI 服务商",
                          systemImage: accountStore.isActiveConfigured ? "checkmark.shield" : "exclamationmark.shield")
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(statusText)
                        .lineLimit(1)
                        .foregroundStyle(accountStore.isActiveConfigured ? .green : .secondary)
                }
            }
            .accessibilityLabel("AI 服务商")
            .accessibilityValue(statusText)
            .accessibilityHint("打开服务商与凭据管理")
        } footer: {
            if accountStore.activeProviderID == .openRouter,
               let summary = accountStore.keyInfo?.summaryText,
               accountStore.isActiveConfigured {
                Text("\(summary)，密钥只保存在本机 Keychain，可随时验证或切换服务商。")
            } else if accountStore.activeProviderID == .customOpenAI,
                      accountStore.isActiveConfigured {
                Text("当前端点：\(accountStore.customBaseURLString)，密钥仅保存在本机 Keychain。")
            } else {
                Text("API Key 仅保存在本机 Keychain，支持 OpenRouter 与自定义 OpenAI 兼容端点。")
            }
        }
    }
}

private enum AISettingsRoute: Hashable {
    case providerCredentials
}

private struct VoicePreviewStatusRow: View {
    let state: OpenRouterConnectionTestState

    var body: some View {
        switch state {
        case .idle:
            EmptyView()
        case .testing:
            HStack(spacing: 10) {
                ProgressView()
                Text("正在验证当前旁白音色…")
            }
        case .success(let message):
            Label(message, systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .font(.caption)
        case .failure(let message):
            Label(message, systemImage: "xmark.circle.fill")
                .foregroundStyle(.red)
                .font(.caption)
        }
    }
}
