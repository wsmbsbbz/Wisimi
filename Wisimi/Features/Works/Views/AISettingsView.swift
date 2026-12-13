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
                modelCatalog = await catalogService.loadModels()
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
    @Bindable var settings: AINarrationSettings
    var accountStore: AIProviderAccountStore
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

                if settings.model.provider == .openRouter && accountStore.isConfigured(for: .openRouter) {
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
                if settings.model.provider == .openRouter && !accountStore.isConfigured(for: .openRouter) {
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
                    AISubtitleAdvancedSettingsView(preferences: preferences, catalog: catalog)
                } label: {
                    LabeledContent("高级模型与参数", value: preferences.multimodalModelPreset.displayName)
                }
            }
        } header: {
            Text("AI 字幕")
        } footer: {
            Text(preferences.defaultServiceMode.subtitleDescription)
        }
    }
}

private struct OpenRouterCredentialSummarySection: View {
    var accountStore: AIProviderAccountStore

    var body: some View {
        Section {
            NavigationLink(value: AISettingsRoute.openRouterCredentials) {
                HStack(spacing: 12) {
                    Label("OpenRouter 凭据",
                          systemImage: accountStore.isConfigured(for: .openRouter) ? "checkmark.shield" : "exclamationmark.shield")
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(accountStore.isConfigured(for: .openRouter) ? "已配置" : "未配置")
                        .lineLimit(1)
                        .foregroundStyle(accountStore.isConfigured(for: .openRouter) ? .green : .secondary)
                }
            }
            .accessibilityLabel("OpenRouter 凭据")
            .accessibilityValue(accountStore.isConfigured(for: .openRouter) ? "已配置" : "未配置")
            .accessibilityHint("打开凭据管理")
        } footer: {
            if let summary = accountStore.keyInfo?.summaryText, accountStore.isConfigured(for: .openRouter) {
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
    private static let keysConsoleURL = URL(string: "https://openrouter.ai/settings/keys")!

    var accountStore: AIProviderAccountStore
    var onConfigured: (() -> Void)?

    @State private var tokenDraft = ""
    @State private var pasteNotice: String?
    @State private var isReplacingKeyExpanded = false
    @State private var isDeleteConfirmationPresented = false
    @FocusState private var isTokenFocused: Bool

    var body: some View {
        Form {
            if accountStore.isConfigured(for: .openRouter) {
                configuredSections
            } else {
                onboardingSections
            }

            if accountStore.validationState != .idle {
                Section("验证结果") {
                    OpenRouterKeyValidationRow(state: accountStore.validationState)
                    if case .valid = accountStore.validationState, let onConfigured {
                        Button("完成并返回") {
                            onConfigured()
                        }
                        .fontWeight(.semibold)
                    }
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
                accountStore.removeToken(for: .openRouter)
                tokenDraft = ""
                isReplacingKeyExpanded = false
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("删除后 OpenRouter AI 听译、翻译与付费语音旁白将不可用，将回退到本地离线能力与 Edge TTS。")
        }
    }

    @ViewBuilder
    private var onboardingSections: some View {
        Section {
            CredentialStepRow(
                step: 1,
                title: "获取 API Key",
                detail: "在 OpenRouter 控制台新建密钥（建议设置消费上限）。"
            ) {
                Link("打开 OpenRouter Keys 控制台", destination: Self.keysConsoleURL)
                    .font(.subheadline.weight(.medium))
            }

            CredentialStepRow(
                step: 2,
                title: "粘贴到本机 Keychain",
                detail: "密钥仅保存在本机 Keychain，不上传至任何第三方服务器。"
            ) {
                CredentialTokenInputBlock(
                    placeholder: "输入 sk-or-... 开头的 API Key",
                    accessibilityLabel: "OpenRouter API Key",
                    tokenDraft: $tokenDraft,
                    pasteNotice: $pasteNotice,
                    isFocused: $isTokenFocused
                )
            }

            CredentialStepRow(
                step: 3,
                title: "免费验证并保存",
                detail: "通过 OpenRouter 官方接口免费检查有效性与剩余额度，不产生费用。"
            ) {
                Button("免费验证并保存") {
                    verifyNewKey()
                }
                .buttonStyle(.borderedProminent)
                .disabled(isNewKeyVerifyDisabled)
            }
        } header: {
            Text("3 步完成配置")
        }
    }

    @ViewBuilder
    private var configuredSections: some View {
        Section("账户状态") {
            LabeledContent("OpenRouter") {
                Label("已连接", systemImage: "checkmark.shield.fill")
                    .foregroundStyle(.green)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("OpenRouter 配置状态")
            .accessibilityValue("已配置")

            if let info = accountStore.keyInfo {
                LabeledContent("Key 额度", value: info.summaryText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Button("刷新额度（免费）", systemImage: "arrow.clockwise") {
                refreshExistingKey()
            }
            .disabled(isVerifying)
        }

        Section {
            DisclosureGroup("更换 API Key", isExpanded: $isReplacingKeyExpanded) {
                CredentialTokenInputBlock(
                    placeholder: "输入新的 API Key",
                    accessibilityLabel: "新的 OpenRouter API Key",
                    tokenDraft: $tokenDraft,
                    pasteNotice: $pasteNotice,
                    isFocused: $isTokenFocused
                )

                Button("保存并验证新 Key（免费）") {
                    verifyNewKey()
                }
                .disabled(isNewKeyVerifyDisabled)
            }
        }

        Section {
            Button("删除 API Key", role: .destructive) {
                isDeleteConfirmationPresented = true
            }
        } footer: {
            Text("删除后 OpenRouter AI 听译、翻译与付费语音旁白将不可用。")
        }
    }

    private var isVerifying: Bool {
        if case .verifying = accountStore.validationState { return true }
        return false
    }

    private var isNewKeyVerifyDisabled: Bool {
        isVerifying || tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func verifyNewKey() {
        isTokenFocused = false
        pasteNotice = nil
        let candidate = tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return }
        Task {
            await accountStore.verifyAndSave(providerID: .openRouter, candidateToken: candidate)
            if case .valid = accountStore.validationState {
                tokenDraft = ""
                isReplacingKeyExpanded = false
            }
        }
    }

    private func refreshExistingKey() {
        isTokenFocused = false
        Task {
            await accountStore.verifyAndSave(providerID: .openRouter, candidateToken: nil)
        }
    }
}

private struct CredentialTokenInputBlock: View {
    let placeholder: String
    let accessibilityLabel: String
    @Binding var tokenDraft: String
    @Binding var pasteNotice: String?
    var isFocused: FocusState<Bool>.Binding

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SecureField(placeholder, text: $tokenDraft)
                .textContentType(.password)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused(isFocused)
                .accessibilityLabel(accessibilityLabel)

            Button("从剪贴板粘贴", systemImage: "doc.on.clipboard") {
                guard let raw = AppPasteboard.readString()?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !raw.isEmpty else {
                    pasteNotice = "剪贴板中没有文本内容"
                    return
                }
                tokenDraft = raw
                pasteNotice = "已填入剪贴板内容"
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            if let pasteNotice {
                Text(pasteNotice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct CredentialStepRow<Accessory: View>: View {
    let step: Int
    let title: String
    let detail: String
    @ViewBuilder let accessory: () -> Accessory

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(step)")
                .font(.caption.weight(.bold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 22, height: 22)
                .background(Color.accentColor.opacity(0.14), in: .circle)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                accessory()
                    .padding(.top, 2)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct OpenRouterKeyValidationRow: View {
    let state: AIProviderValidationState

    var body: some View {
        switch state {
        case .idle:
            EmptyView()
        case .verifying:
            HStack(spacing: 10) {
                ProgressView()
                Text("正在免费验证 OpenRouter API Key…")
            }
        case .valid(let summary, _):
            Label("验证成功：\(summary)", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .needsChatProbe(let message), .invalid(let message):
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
