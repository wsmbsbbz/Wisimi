import SwiftUI
import WisimiCore

struct AISettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var narrationSettings: AINarrationSettings
    @State private var accountStore = OpenRouterAccountStore.shared
    @State private var preferences = AISubtitlePreferences.shared
    @State private var modelCatalog: [OpenRouterModelInfo] = []
    @State private var path: [AISettingsRoute]

    init(narrationSettings: AINarrationSettings) {
        self.narrationSettings = narrationSettings
        #if DEBUG
        let startsAtCredentials = ProcessInfo.processInfo.environment["WISIMI_DEBUG_SCREEN"] == "openrouter-credentials"
        _path = State(initialValue: startsAtCredentials ? [.openRouterCredentials] : [])
        #else
        _path = State(initialValue: [])
        #endif
    }

    var body: some View {
        NavigationStack(path: $path) {
            Form {
                OpenRouterCredentialSummarySection(accountStore: accountStore)
                AISubtitleSettingsSection(preferences: preferences, catalog: modelCatalog)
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
            .task {
                modelCatalog = await OpenRouterCatalogService.shared.loadModels()
                await accountStore.refreshKeyInfoIfConfigured()
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .navigationDestination(for: AISettingsRoute.self) { route in
                switch route {
                case .openRouterCredentials:
                    OpenRouterCredentialsView(accountStore: accountStore)
                }
            }
        }
    }
}

private struct AINarrationSettingsSection: View {
    @ObservedObject var settings: AINarrationSettings
    var accountStore: OpenRouterAccountStore
    @State private var isVoicePreviewConfirmationPresented = false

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
                Picker("旁白模型", selection: $settings.model) {
                    ForEach(TTSModelID.allCases) { model in
                        Text(model.displayName).tag(model)
                    }
                }
                .accessibilityLabel("AI 语音旁白模型")
                .accessibilityValue(settings.model.displayName)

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

                if settings.model.provider == .openRouter && accountStore.isConfigured {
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
                if settings.model.provider == .openRouter && !accountStore.isConfigured {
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
    let catalog: [OpenRouterModelInfo]

    var body: some View {
        Section {
            Picker("默认原声语言", selection: $preferences.defaultSourceLanguage) {
                ForEach(AISubtitleLanguage.allCases) { lang in
                    Text(lang.displayName).tag(lang)
                }
            }

            Picker("默认生成引擎", selection: $preferences.defaultASREngine) {
                ForEach(AISubtitleASREngineKind.allCases) { engine in
                    Text(engine.displayName).tag(engine)
                }
            }

            if preferences.defaultASREngine == .openRouter {
                AIMultimodalAudioConfigurationRows(
                    preset: $preferences.multimodalModelPreset,
                    customModelID: $preferences.customMultimodalModelID,
                    style: $preferences.translationStyle,
                    temperature: $preferences.temperature,
                    providerSort: $preferences.providerSort,
                    catalog: catalog
                )
            }

            Toggle("默认同步翻译中文", isOn: $preferences.defaultTranslateToChinese)

            if preferences.defaultASREngine == .appleOffline {
                Picker("离线识别后翻译", selection: $preferences.defaultTranslationEngine) {
                    ForEach(AISubtitleTranslationEngineKind.allCases) { engine in
                        Text(engine.displayName).tag(engine)
                    }
                }

                if preferences.defaultTranslationEngine == .openRouter {
                    AITranslationConfigurationRows(
                        preset: $preferences.translationModelPreset,
                        customModelID: $preferences.customTranslationModelID,
                        style: $preferences.translationStyle,
                        temperature: $preferences.temperature,
                        providerSort: $preferences.providerSort,
                        catalog: catalog
                    )
                }
            }
        } header: {
            Text("AI 字幕默认设置")
        }
    }
}

private struct OpenRouterCredentialSummarySection: View {
    var accountStore: OpenRouterAccountStore

    var body: some View {
        Section {
            NavigationLink(value: AISettingsRoute.openRouterCredentials) {
                HStack(spacing: 12) {
                    Label("OpenRouter 凭据",
                          systemImage: accountStore.isConfigured ? "checkmark.shield" : "exclamationmark.shield")
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(accountStore.isConfigured ? "已配置" : "未配置")
                        .lineLimit(1)
                        .foregroundStyle(accountStore.isConfigured ? .green : .secondary)
                }
            }
            .accessibilityLabel("OpenRouter 凭据")
            .accessibilityValue(accountStore.isConfigured ? "已配置" : "未配置")
            .accessibilityHint("打开凭据管理")
        } footer: {
            if let summary = accountStore.keyInfo?.summaryText, accountStore.isConfigured {
                Text("\(summary)，只保存在本机 Keychain，可随时验证或替换。")
            } else {
                Text("API Key 仅保存在本机 Keychain，统一用于 AI 字幕听译、翻译与付费语音旁白。")
            }
        }
    }
}

private enum AISettingsRoute: Hashable {
    case openRouterCredentials
}

struct OpenRouterCredentialsView: View {
    var accountStore: OpenRouterAccountStore = .shared
    @State private var tokenDraft = ""
    @State private var isDeleteConfirmationPresented = false
    @FocusState private var isTokenFocused: Bool

    var body: some View {
        Form {
            Section("配置状态") {
                LabeledContent("OpenRouter") {
                    Label(accountStore.isConfigured ? "已配置" : "未配置",
                          systemImage: accountStore.isConfigured ? "checkmark.shield" : "exclamationmark.shield")
                        .foregroundStyle(accountStore.isConfigured ? .green : .secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("OpenRouter 配置状态")
                .accessibilityValue(accountStore.isConfigured ? "已配置" : "未配置")

                if let info = accountStore.keyInfo, accountStore.isConfigured {
                    LabeledContent("Key 状态", value: info.summaryText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                SecureField(tokenPlaceholder, text: $tokenDraft)
                    .textContentType(.password)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($isTokenFocused)
                    .accessibilityLabel("OpenRouter API Key")
                    .accessibilityHint(accountStore.isConfigured ? "留空会刷新已保存的 Key 额度" : "输入具有消费限额的 OpenRouter API Key")

                Button(freeVerifyButtonTitle) {
                    verifyFreeKey()
                }
                .disabled(isVerifyDisabled)
            } header: {
                Text(accountStore.isConfigured ? "验证或替换" : "配置 API Key")
            } footer: {
                Text("仅保存至本机 Keychain，并通过 OpenRouter 官方接口免费验证 Key 额度与有效性。")
            }

            if accountStore.validationState != .idle {
                Section("Key 验证结果") {
                    OpenRouterKeyValidationRow(state: accountStore.validationState)
                }
            }

            if accountStore.isConfigured {
                Section {
                    Button("删除 API Key", role: .destructive) {
                        isDeleteConfirmationPresented = true
                    }
                } footer: {
                    Text("删除后 OpenRouter AI 听译、翻译与付费语音旁白将不可用。")
                }
            }
        }
        .navigationTitle("OpenRouter 凭据")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await accountStore.refreshKeyInfoIfConfigured()
        }
        .confirmationDialog("删除 OpenRouter API Key？", isPresented: $isDeleteConfirmationPresented, titleVisibility: .visible) {
            Button("删除 API Key", role: .destructive) {
                try? accountStore.deleteToken()
                tokenDraft = ""
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("删除后 OpenRouter AI 听译、翻译与付费语音旁白将不可用，将回退到系统离线能力与 Edge TTS。")
        }
    }

    private var tokenPlaceholder: String {
        accountStore.isConfigured ? "输入新 API Key 以替换（可留空）" : "输入 OpenRouter API Key"
    }

    private var freeVerifyButtonTitle: String {
        let tokenIsEmpty = tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !tokenIsEmpty || !accountStore.isConfigured {
            return "保存并验证（免费）"
        }
        return "刷新 Key 额度（免费）"
    }

    private var isVerifyDisabled: Bool {
        if case .verifying = accountStore.validationState { return true }
        return tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !accountStore.isConfigured
    }

    private func verifyFreeKey() {
        isTokenFocused = false
        let candidate = tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            await accountStore.verifyAndSave(candidateToken: candidate.isEmpty ? nil : candidate)
            if case .valid = accountStore.validationState {
                tokenDraft = ""
            }
        }
    }
}

private struct OpenRouterKeyValidationRow: View {
    let state: OpenRouterAccountValidationState

    var body: some View {
        switch state {
        case .idle:
            EmptyView()
        case .verifying:
            HStack(spacing: 10) {
                ProgressView()
                Text("正在免费验证 OpenRouter API Key…")
            }
        case .valid(let info):
            Label("验证成功：\(info.summaryText)", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .invalid(let message):
            Label(message, systemImage: "xmark.circle.fill")
                .foregroundStyle(.red)
        }
    }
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
