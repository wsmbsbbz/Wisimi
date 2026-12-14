import SwiftUI
import WisimiCore

struct AIProviderCredentialsView: View {
    private static let openRouterKeysURL: URL = {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "openrouter.ai"
        components.path = "/settings/keys"
        return components.url ?? URL(fileURLWithPath: "/")
    }()

    var accountStore: AIProviderAccountStore
    var onConfigured: (() -> Void)?

    @State private var baseURLDraft = ""
    @State private var wireProtocolDraft: AIWireProtocol = .openAICompatible
    @State private var tokenDraft = ""
    @State private var probeModelDraft = AISubtitlePreferences.defaultCustomOpenAITranslationModelID
    @State private var pasteNotice: String?
    @State private var isReplacingKeyExpanded = false
    @State private var isChatProbeExpanded = false
    @State private var isDeleteConfirmationPresented = false
    @FocusState private var isTokenFocused: Bool

    private var selectedProviderBinding: Binding<AIProviderID> {
        Binding(
            get: { accountStore.activeProviderID },
            set: { newValue in
                tokenDraft = ""
                pasteNotice = nil
                isReplacingKeyExpanded = false
                isChatProbeExpanded = false
                accountStore.selectProvider(newValue)
                if newValue == .customOpenAI && baseURLDraft.isEmpty {
                    baseURLDraft = accountStore.customBaseURLString
                    wireProtocolDraft = accountStore.customWireProtocol
                }
            }
        )
    }

    var body: some View {
        Form {
            Section {
                Picker("AI 服务商", selection: selectedProviderBinding) {
                    ForEach(AIProviderID.allCases) { provider in
                        Text(provider.displayName).tag(provider)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("选择 AI 服务商")
            } header: {
                Text("当前服务商")
            } footer: {
                Text(accountStore.activeProviderID == .openRouter
                     ? "OpenRouter 支持听译字幕、文本翻译、免费额度查询与付费 AI 语音旁白。"
                     : "支持 OpenAI 官方、DeepSeek 及各类中转站（/v1），可选 Chat Completions 或 Responses 协议；付费语音旁白将自动回退免费 Edge TTS。")
            }

            switch accountStore.activeProviderID {
            case .openRouter:
                if accountStore.isConfigured(for: .openRouter) {
                    openRouterConfiguredSections
                } else {
                    openRouterOnboardingSections
                }
            case .customOpenAI:
                if accountStore.isConfigured(for: .customOpenAI) {
                    customConfiguredSections
                } else {
                    customOnboardingSections
                }
            }

            if accountStore.validationState != .idle {
                Section("验证结果") {
                    AIProviderValidationRow(state: accountStore.validationState)
                    if case .valid = accountStore.validationState, let onConfigured {
                        Button("完成并返回") {
                            onConfigured()
                        }
                        .fontWeight(.semibold)
                    }
                }
            }
        }
        .navigationTitle("AI 服务商配置")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if baseURLDraft.isEmpty {
                baseURLDraft = accountStore.customBaseURLString
            }
            wireProtocolDraft = accountStore.customWireProtocol
            await accountStore.refreshKeyInfoIfConfigured()
        }
        .confirmationDialog(
            "删除 \(accountStore.activeProviderID.displayName) API Key？",
            isPresented: $isDeleteConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("删除 API Key", role: .destructive) {
                accountStore.removeToken(for: accountStore.activeProviderID)
                tokenDraft = ""
                isReplacingKeyExpanded = false
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("删除后 \(accountStore.activeProviderID.displayName) 云端能力将暂停使用，将回退到本地离线字幕与 Edge TTS。")
        }
    }

    @ViewBuilder
    private var openRouterOnboardingSections: some View {
        Section {
            CredentialStepRow(
                step: 1,
                title: "获取 API Key",
                detail: "在 OpenRouter 控制台新建密钥（建议设置消费上限）。"
            ) {
                Link("打开 OpenRouter Keys 控制台", destination: Self.openRouterKeysURL)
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
                    verifyOpenRouterKey()
                }
                .buttonStyle(.borderedProminent)
                .disabled(isNewKeyVerifyDisabled)
            }
        } header: {
            Text("3 步完成配置")
        }
    }

    @ViewBuilder
    private var openRouterConfiguredSections: some View {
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
                refreshOpenRouterKey()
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
                    verifyOpenRouterKey()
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

    @ViewBuilder
    private var customOnboardingSections: some View {
        Section {
            TextField("https://api.example.com/v1", text: $baseURLDraft)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.subheadline.monospaced())
                .accessibilityLabel("Base URL")

            Picker("接口协议", selection: $wireProtocolDraft) {
                ForEach(AIWireProtocol.customProtocols) { wireProtocol in
                    Text(wireProtocol.displayName).tag(wireProtocol)
                }
            }
            .accessibilityLabel("自定义端点接口协议")

            CredentialTokenInputBlock(
                placeholder: "输入 API Key（sk-...）",
                accessibilityLabel: "自定义服务商 API Key",
                tokenDraft: $tokenDraft,
                pasteNotice: $pasteNotice,
                isFocused: $isTokenFocused
            )

            Button("验证并保存") {
                verifyCustomEndpoint()
            }
            .buttonStyle(.borderedProminent)
            .disabled(isCustomVerifyDisabled)
        } header: {
            Text("连接配置")
        } footer: {
            Text("优先调用 GET /models 验证连接与密钥（不产生模型推理费用）。")
        }

        customProbeSection
    }

    @ViewBuilder
    private var customConfiguredSections: some View {
        Section("连接状态") {
            LabeledContent("自定义端点") {
                Label("已配置", systemImage: "checkmark.shield.fill")
                    .foregroundStyle(.green)
            }

            LabeledContent("Base URL", value: accountStore.customBaseURLString)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(2)

            Picker("接口协议", selection: customWireProtocolBinding) {
                ForEach(AIWireProtocol.customProtocols) { wireProtocol in
                    Text(wireProtocol.displayName).tag(wireProtocol)
                }
            }
            .accessibilityLabel("自定义端点接口协议")

            Button("重新验证 /models", systemImage: "arrow.clockwise") {
                verifyExistingCustomEndpoint()
            }
            .disabled(isVerifying)
        }

        Section {
            DisclosureGroup("修改地址或 API Key", isExpanded: $isReplacingKeyExpanded) {
                TextField("https://api.example.com/v1", text: $baseURLDraft)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.subheadline.monospaced())

                CredentialTokenInputBlock(
                    placeholder: "输入新的 API Key（留空保留现有 Key）",
                    accessibilityLabel: "新的自定义服务商 API Key",
                    tokenDraft: $tokenDraft,
                    pasteNotice: $pasteNotice,
                    isFocused: $isTokenFocused
                )

                Button("保存并验证") {
                    verifyCustomEndpoint()
                }
                .disabled(isVerifying || baseURLDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }

        customProbeSection

        Section {
            Button("删除 API Key", role: .destructive) {
                isDeleteConfirmationPresented = true
            }
        } footer: {
            Text("仅移除自定义端点的密钥，不影响已保存的 OpenRouter 凭据。")
        }
    }

    @ViewBuilder
    private var customProbeSection: some View {
        let needsProbe: Bool = {
            if case .needsChatProbe = accountStore.validationState { return true }
            return false
        }()
        if needsProbe || isChatProbeExpanded {
            Section {
                TextField("测试模型 ID（如 deepseek-chat）", text: $probeModelDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.subheadline.monospaced())

                Button("发送最小请求测试（可能产生极低费用）") {
                    runChatProbe()
                }
                .disabled(isCustomProbeDisabled)
            } header: {
                Text("备用连通性测试")
            } footer: {
                Text("若中转站未开放 /models 接口，将发送 1 个 token 的最小对话请求验证 Key 是否可用。")
            }
        } else {
            Section {
                Button("中转站不支持 /models？使用最小请求测试") {
                    isChatProbeExpanded = true
                }
                .font(.subheadline)
            }
        }
    }

    private var isVerifying: Bool {
        if case .verifying = accountStore.validationState { return true }
        return false
    }

    private var isNewKeyVerifyDisabled: Bool {
        isVerifying || tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var isCustomVerifyDisabled: Bool {
        isVerifying
            || baseURLDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var isCustomProbeDisabled: Bool {
        let hasCandidateOrStored = !tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || accountStore.isConfigured(for: .customOpenAI)
        return isVerifying
            || baseURLDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || probeModelDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !hasCandidateOrStored
    }

    private func verifyOpenRouterKey() {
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

    private func refreshOpenRouterKey() {
        isTokenFocused = false
        Task {
            await accountStore.verifyAndSave(providerID: .openRouter, candidateToken: nil)
        }
    }

    private func verifyCustomEndpoint() {
        isTokenFocused = false
        pasteNotice = nil
        let candidate = tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            await accountStore.verifyAndSave(
                providerID: .customOpenAI,
                baseURLString: baseURLDraft,
                wireProtocol: wireProtocolDraft,
                candidateToken: candidate.isEmpty ? nil : candidate
            )
            if case .valid = accountStore.validationState {
                tokenDraft = ""
                isReplacingKeyExpanded = false
                isChatProbeExpanded = false
            }
        }
    }

    private var customWireProtocolBinding: Binding<AIWireProtocol> {
        Binding(
            get: { accountStore.customWireProtocol },
            set: { newValue in
                wireProtocolDraft = newValue
                accountStore.selectCustomWireProtocol(newValue)
            }
        )
    }

    private func verifyExistingCustomEndpoint() {
        isTokenFocused = false
        Task {
            await accountStore.verifyAndSave(
                providerID: .customOpenAI,
                baseURLString: accountStore.customBaseURLString,
                wireProtocol: accountStore.customWireProtocol,
                candidateToken: nil
            )
        }
    }

    private func runChatProbe() {
        isTokenFocused = false
        pasteNotice = nil
        let candidate = tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetURL = baseURLDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? accountStore.customBaseURLString
            : baseURLDraft
        Task {
            await accountStore.probeChatCompletion(
                baseURLString: targetURL,
                wireProtocol: wireProtocolDraft,
                candidateToken: candidate.isEmpty ? nil : candidate,
                modelID: probeModelDraft
            )
            if case .valid = accountStore.validationState {
                tokenDraft = ""
                isReplacingKeyExpanded = false
                isChatProbeExpanded = false
            }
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

private struct AIProviderValidationRow: View {
    let state: AIProviderValidationState

    var body: some View {
        switch state {
        case .idle:
            EmptyView()
        case .verifying:
            HStack(spacing: 10) {
                ProgressView()
                Text("正在验证连接与 API Key…")
            }
        case .valid(let summary, _):
            Label("验证成功：\(summary)", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .needsChatProbe(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        case .invalid(let message):
            Label(message, systemImage: "xmark.circle.fill")
                .foregroundStyle(.red)
        }
    }
}
