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
        let startsAtCredentials = debugScreen == "ai-credentials"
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
                AINarrationSettingsSection(settings: narrationSettings)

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
                let profile = accountStore.activeProfile
                do {
                    let fetched = try await catalogService.fetchModels(
                        for: profile,
                        apiKey: accountStore.activeAPIKeyOrNil()
                    )
                    guard !Task.isCancelled else { return }
                    modelCatalog = fetched
                } catch is CancellationError {
                    return
                } catch let error as URLError where error.code == .cancelled {
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    let cached = await catalogService.cachedModels(for: profile)
                    guard !Task.isCancelled else { return }
                    modelCatalog = cached
                }
                guard !Task.isCancelled else { return }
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

    var body: some View {
        Section {
            Toggle("开启 AI 语音旁白", isOn: $settings.isEnabled)
            if settings.isEnabled {
                Toggle("AI 过滤拟声词", isOn: $settings.isAIFilterEnabled)
            }
        } header: {
            Text("AI 语音旁白")
        } footer: {
            Text(settings.isEnabled
                 ? "播放带字幕音频时预生成接下来 5 条旁白，使用免费 Edge 晓晓。开启过滤后复用文本翻译模型按整轨缓存跳过拟声词；未配置 Key 或失败时照常朗读。"
                 : "开启后可在播放带中文字幕的作品时叠加 AI 语音旁白。")
        }

        if settings.isEnabled {
            Section {
                LabeledContent("旁白模型", value: TTSModelID.edge.displayName)
                    .accessibilityLabel("AI 语音旁白模型")
                    .accessibilityValue(TTSModelID.edge.displayName)
            } header: {
                Text("音色与语速")
            } footer: {
                Text("免费使用固定晓晓音色，支持基础语速调整。")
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

    private var configuredText: String {
        accountStore.isActiveConfigured ? "已配置" : "未配置"
    }

    private var statusText: String {
        "\(accountStore.activeProfile.displayName) · \(configuredText)"
    }

    var body: some View {
        Section {
            NavigationLink(value: AISettingsRoute.providerCredentials) {
                HStack(spacing: 12) {
                    Image(systemName: accountStore.isActiveConfigured ? "checkmark.shield" : "exclamationmark.shield")
                        .font(.body)
                        .foregroundStyle(accountStore.isActiveConfigured ? .green : Color.accentColor)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("AI 服务商")
                        Text(accountStore.activeProfile.displayName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Text(configuredText)
                        .font(.subheadline)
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
