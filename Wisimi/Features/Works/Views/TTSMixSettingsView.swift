import SwiftUI

struct TTSMixSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var settings: TTSMixSettings
    @State private var accountStore = OpenRouterAccountStore.shared
    @State private var preferences = AISubtitlePreferences.shared
    @State private var modelCatalog: [OpenRouterModelInfo] = []
    @State private var path: [TTSMixSettingsRoute]

    init(settings: TTSMixSettings) {
        self.settings = settings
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
                Section {
                    Toggle("开启混音", isOn: $settings.isEnabled)
                } footer: {
                    Text("开启后会预先生成当前字幕和接下来的五条旁白；付费服务不可用时会回退到 Edge TTS。")
                }

                TTSModelSettingsSection(settings: settings)
                TTSVoiceSettingsSection(settings: settings)
                TTSInlineEffectSettingsSection(settings: settings)
                TTSAudioControlsSection(settings: settings)
                AISubtitleSettingsSection(preferences: preferences, catalog: modelCatalog)
                OpenRouterCredentialSummarySection(settings: settings, accountStore: accountStore)

                if let runtimeNotice = settings.runtimeNotice {
                    Section("播放状态") {
                        Label(runtimeNotice, systemImage: "speaker.wave.2")
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("TTS 播放状态：\(runtimeNotice)")
                    }
                }
            }
            .navigationTitle("AI 与混音")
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
            .navigationDestination(for: TTSMixSettingsRoute.self) { route in
                switch route {
                case .openRouterCredentials:
                    OpenRouterCredentialsView(settings: settings)
                }
            }
        }
    }
}

private struct TTSModelSettingsSection: View {
    @ObservedObject var settings: TTSMixSettings

    var body: some View {
        Section {
            Picker("模型", selection: $settings.model) {
                ForEach(TTSModelID.allCases) { model in
                    Text(model.displayName).tag(model)
                }
            }
            .accessibilityLabel("TTS 模型")
            .accessibilityValue(settings.model.displayName)
        } header: {
            Text("旁白模型")
        } footer: {
            if settings.model.provider == .openRouter && !settings.isOpenRouterConfigured {
                Text("尚未配置 OpenRouter Token，播放时会使用 Edge TTS。")
            }
            Text(capabilityText)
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
}

private struct TTSVoiceSettingsSection: View {
    @ObservedObject var settings: TTSMixSettings

    var body: some View {
        if settings.model.capabilities.supportsVoiceSelection || settings.model.capabilities.supportsExpressionSelection {
            Section {
                if settings.model.capabilities.supportsVoiceSelection {
                    Picker("音色", selection: $settings.voiceID) {
                        ForEach(settings.model.capabilities.voices) { voice in
                            Text(voice.displayName).tag(voice.id)
                        }
                    }
                    .accessibilityLabel("TTS 音色")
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
            } header: {
                Text(settings.model.capabilities.supportsExpressionSelection ? "音色与表达" : "音色")
            } footer: {
                if settings.model.capabilities.supportsExpressionSelection {
                    Text("只显示当前模型已经验证可用的表达选项。")
                }
            }
        }
    }
}

private struct TTSInlineEffectSettingsSection: View {
    @ObservedObject var settings: TTSMixSettings

    var body: some View {
        if settings.model.capabilities.supportsInlineEffectSelection {
            Section {
                Picker("句内效果", selection: $settings.inlineEffectPreset) {
                    ForEach(settings.model.capabilities.inlineEffects) { effect in
                        Text(effect.displayName).tag(effect)
                    }
                }
                .accessibilityLabel("MiniMax 句内效果")
                .accessibilityValue(settings.inlineEffectPreset.displayName)
            } header: {
                Text("ASMR 表达")
            } footer: {
                Text("效果会插入自然停顿处，不会改变屏幕上显示的字幕。")
            }
        }
    }
}

private struct TTSAudioControlsSection: View {
    @ObservedObject var settings: TTSMixSettings

    var body: some View {
        Section {
            TTSValueSliderRow(
                title: "旁白音量",
                valueText: volumeText,
                value: $settings.volume,
                range: 0...1,
                step: 0.01
            )

            if let speechRateRange = settings.model.speechRateRange {
                TTSValueSliderRow(
                    title: "生成语速",
                    valueText: speechRateText,
                    value: $settings.maxSpeechRate,
                    range: speechRateRange,
                    step: 0.05
                )
            }
        } header: {
            Text("声音")
        } footer: {
            if settings.model == .minimaxTurbo || settings.model == .minimaxHD {
                Text("MiniMax 语速可在 0.5x～2.0x 之间调整。")
            }
        }
    }

    private var volumeText: String {
        "\(Int((settings.volume * 100).rounded()))%"
    }

    private var speechRateText: String {
        "\(String(format: "%.2f", settings.maxSpeechRate))x"
    }
}

private struct TTSValueSliderRow: View {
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
            Text("字幕生成与翻译")
        } footer: {
            Text("OpenRouter 云端模式使用原生音频大模型一次推理完成听写、去噪与中文意译；系统离线模式完全免费但对耳语较弱。")
        }
    }
}

private struct OpenRouterCredentialSummarySection: View {
    @ObservedObject var settings: TTSMixSettings
    var accountStore: OpenRouterAccountStore

    var body: some View {
        Section {
            NavigationLink(value: TTSMixSettingsRoute.openRouterCredentials) {
                HStack(spacing: 12) {
                    Label("OpenRouter 凭据", systemImage: settings.openRouterStatusImage)
                    Spacer(minLength: 8)
                    Text(settings.openRouterStatusText)
                        .foregroundStyle(settings.openRouterStatusColor)
                }
            }
            .accessibilityLabel("OpenRouter 凭据")
            .accessibilityValue(settings.isOpenRouterConfigured ? "已配置" : "未配置")
            .accessibilityHint("打开凭据管理")
        } footer: {
            if let summary = accountStore.keyInfo?.summaryText, settings.isOpenRouterConfigured {
                Text("\(summary)。Token 只保存在本机 Keychain，可随时验证、替换或删除。")
            } else {
                Text("Token 只保存在本机 Keychain，可免费验证连通性或随时替换与删除。")
            }
        }
    }

}

private extension TTSMixSettings {
    var openRouterStatusText: String {
        isOpenRouterConfigured ? "已保存 ••••••••" : "未配置"
    }

    var openRouterStatusImage: String {
        isOpenRouterConfigured ? "checkmark.shield" : "exclamationmark.shield"
    }

    var openRouterStatusColor: Color {
        isOpenRouterConfigured ? .green : .secondary
    }
}

private enum TTSMixSettingsRoute: Hashable {
    case openRouterCredentials
}

struct OpenRouterCredentialsView: View {
    @ObservedObject var settings: TTSMixSettings
    @State private var accountStore = OpenRouterAccountStore.shared
    @State private var tokenDraft = ""
    @State private var isPaidTestConfirmationPresented = false
    @State private var isDeleteConfirmationPresented = false
    @FocusState private var isTokenFocused: Bool

    private var effectiveConfigured: Bool {
        accountStore.isConfigured || settings.isOpenRouterConfigured
    }

    var body: some View {
        Form {
            Section("配置状态") {
                LabeledContent("OpenRouter") {
                    Label(effectiveConfigured ? "已保存 ••••••••" : "未配置",
                          systemImage: effectiveConfigured ? "checkmark.shield" : "exclamationmark.shield")
                        .foregroundStyle(effectiveConfigured ? .green : .secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("OpenRouter 配置状态")
                .accessibilityValue(effectiveConfigured ? "已配置" : "未配置")

                if let info = accountStore.keyInfo, effectiveConfigured {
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
                    .accessibilityLabel("OpenRouter Token")
                    .accessibilityHint(effectiveConfigured ? "留空会使用已保存的 Token" : "输入具有消费限额的 OpenRouter Token")

                Button(freeVerifyButtonTitle) {
                    verifyFreeKey()
                }
                .disabled(isVerifyDisabled)

                Button(testButtonTitle, action: prepareConnectionTest)
                    .disabled(isConnectionTestDisabled)
                    .accessibilityHint("会合成一句简短中文，可能产生少量 OpenRouter 费用")
            } header: {
                Text(effectiveConfigured ? "验证或替换" : "配置 Token")
            } footer: {
                Text("推荐使用「保存并验证（免费）」，仅查询 Key 状态与剩余额度，不产生费用；如需试听 TTS 音色再使用下方付费测试。")
            }

            if accountStore.validationState != .idle {
                Section("Key 验证结果") {
                    OpenRouterKeyValidationRow(state: accountStore.validationState)
                }
            }

            if settings.connectionTestState != .idle {
                Section("TTS 音频测试") {
                    OpenRouterConnectionStatusRow(state: settings.connectionTestState)
                }
            }

            if effectiveConfigured {
                Section {
                    Button("删除 Token", role: .destructive) {
                        isDeleteConfirmationPresented = true
                    }
                } footer: {
                    Text("删除后会立即切换到免费的 Edge TTS，字幕翻译改用系统离线翻译。")
                }
            }
        }
        .navigationTitle("OpenRouter 凭据")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await accountStore.refreshKeyInfoIfConfigured()
        }
        .alert("将进行一次付费测试", isPresented: $isPaidTestConfirmationPresented) {
            Button("取消", role: .cancel) {}
            Button("继续测试", action: runConnectionTest)
        } message: {
            Text("将使用 \(settings.connectionTestModel.displayName) 的 \(settings.connectionTestVoice.displayName)音色合成“晚安，做个好梦。”，并可能扣除少量 credits。")
        }
        .confirmationDialog("删除 OpenRouter Token？", isPresented: $isDeleteConfirmationPresented, titleVisibility: .visible) {
            Button("删除 Token", role: .destructive, action: deleteToken)
            Button("取消", role: .cancel) {}
        } message: {
            Text("删除后付费模型将不可用，旁白会回退到 Edge TTS。")
        }
    }

    private var tokenPlaceholder: String {
        effectiveConfigured ? "输入新 Token 以替换（可留空）" : "输入 OpenRouter Token"
    }

    private var freeVerifyButtonTitle: String {
        let tokenIsEmpty = tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !tokenIsEmpty || !effectiveConfigured {
            return "保存并验证（免费）"
        }
        return "刷新 Key 额度（免费）"
    }

    private var testButtonTitle: String {
        let tokenIsEmpty = tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !tokenIsEmpty || !effectiveConfigured {
            return "试听短旁白并保存（付费）"
        }
        return "试听短旁白（付费测试）"
    }

    private var isVerifyDisabled: Bool {
        if case .verifying = accountStore.validationState { return true }
        return tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !effectiveConfigured
    }

    private var isConnectionTestDisabled: Bool {
        if case .testing = settings.connectionTestState { return true }
        return tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !effectiveConfigured
    }

    private func verifyFreeKey() {
        isTokenFocused = false
        let candidate = tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            await accountStore.verifyAndSave(candidateToken: candidate.isEmpty ? nil : candidate)
            if case .valid = accountStore.validationState {
                settings.refreshCredentialFromKeychain()
                tokenDraft = ""
            }
        }
    }

    private func prepareConnectionTest() {
        isTokenFocused = false
        isPaidTestConfirmationPresented = true
    }

    private func runConnectionTest() {
        let candidate = tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            await settings.testOpenRouterConnection(candidateToken: candidate.isEmpty ? nil : candidate)
            if case .success = settings.connectionTestState {
                await accountStore.refreshKeyInfoIfConfigured()
                tokenDraft = ""
            }
        }
    }

    private func deleteToken() {
        try? accountStore.deleteToken()
        settings.deleteOpenRouterToken()
        tokenDraft = ""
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
                Text("正在免费验证 OpenRouter Key…")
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

private struct OpenRouterConnectionStatusRow: View {
    let state: OpenRouterConnectionTestState

    var body: some View {
        switch state {
        case .idle:
            Text("未开始测试")
                .foregroundStyle(.secondary)
        case .testing:
            HStack(spacing: 10) {
                ProgressView()
                Text("正在测试短中文音频合成…")
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("正在测试 OpenRouter 连接")
        case .success(let message):
            Label(message, systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .accessibilityLabel("连接成功：\(message)")
        case .failure(let message):
            Label(message, systemImage: "xmark.circle.fill")
                .foregroundStyle(.red)
                .accessibilityLabel("连接失败：\(message)")
        }
    }
}
