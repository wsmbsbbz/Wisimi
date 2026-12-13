import SwiftUI
import WisimiCore

struct AISubtitleCandidate: Identifiable {
    let track: TrackNode
    let existingSubtitleURL: URL?
    let aiRecord: AISubtitleTrackRecord?
    let siblingAITrack: TrackNode?

    init(
        track: TrackNode,
        existingSubtitleURL: URL?,
        aiRecord: AISubtitleTrackRecord?,
        siblingAITrack: TrackNode? = nil
    ) {
        self.track = track
        self.existingSubtitleURL = existingSubtitleURL
        self.aiRecord = aiRecord
        self.siblingAITrack = siblingAITrack
    }

    var id: String { track.id }

    var recommendedMode: AISubtitleTaskMode {
        track.isSubtitle ? .translateExistingSubtitle : .transcribeAudio
    }

    var statusBadgeText: String? {
        if let siblingAITrack {
            return SubtitleFileNaming.parse(fileName: siblingAITrack.title)?.aiBadgeText ?? "AI 字幕"
        }
        if let aiRecord {
            return aiRecord.badgeText
        }
        if existingSubtitleURL != nil {
            return "原配字幕"
        }
        return nil
    }

    var needsCompletion: Bool {
        if let siblingAITrack {
            return SubtitleFileNaming.parse(fileName: siblingAITrack.title)?.isChinese != true
        }
        guard let aiRecord else { return true }
        return !aiRecord.bilingual
    }

    static func collect(
        in nodes: [TrackNode],
        records: [String: AISubtitleTrackRecord]
    ) -> [AISubtitleCandidate] {
        var result: [AISubtitleCandidate] = []
        collectRecursive(nodes: nodes, records: records, into: &result)
        return result
    }

    private static func collectRecursive(
        nodes: [TrackNode],
        records: [String: AISubtitleTrackRecord],
        into result: inout [AISubtitleCandidate]
    ) {
        for node in nodes {
            if let children = node.children {
                collectRecursive(nodes: children, records: records, into: &result)
            } else if node.isPlayable, node.playbackURL != nil {
                let matched = nodes.matchingSubtitles(for: node)
                let key = AISubtitleKey.trackKey(for: node)
                result.append(AISubtitleCandidate(
                    track: node,
                    existingSubtitleURL: matched.bundled?.downloadSourceURL,
                    aiRecord: records[key],
                    siblingAITrack: matched.preferredAI
                ))
            }
        }
    }
}

struct AISubtitleSheetContext: Identifiable {
    let id = UUID()
    let localWorkID: UUID
    let workTitle: String
    let candidates: [AISubtitleCandidate]
    let preselectedTrackIDs: Set<String>
    let isBatchMode: Bool
    let forcedMode: AISubtitleTaskMode?
}

struct AISubtitleSheet: View {
    let context: AISubtitleSheetContext
    let store: AISubtitleStore
    private let accountStoreOverride: AIProviderAccountStore?
    private let preferencesOverride: AISubtitlePreferences?
    var onSubmitted: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.aiProviderAccountStore) private var envAccountStore
    @Environment(\.aiSubtitlePreferences) private var envPreferences
    @Environment(\.aiModelCatalogService) private var catalogService
    @State private var selectedTrackIDs: Set<String>
    @State private var sourceLanguage: AISubtitleLanguage
    @State private var translateToChinese: Bool
    @State private var serviceMode: AISubtitleServiceMode
    @State private var modelCatalog: [AIModelInfo] = []
    @State private var isConfirmingLongPaidTask = false
    @State private var isSubmitting = false
    @State private var isShowingCredentials = false
    @State private var isShowingAdvancedSettings = false
    @State private var hasInitializedDefaults = false

    private var accountStore: AIProviderAccountStore {
        accountStoreOverride ?? envAccountStore
    }

    private var preferences: AISubtitlePreferences {
        preferencesOverride ?? envPreferences
    }

    init(
        context: AISubtitleSheetContext,
        store: AISubtitleStore,
        accountStore: AIProviderAccountStore? = nil,
        preferences: AISubtitlePreferences? = nil,
        onSubmitted: (() -> Void)? = nil
    ) {
        self.context = context
        self.store = store
        self.accountStoreOverride = accountStore
        self.preferencesOverride = preferences
        self.onSubmitted = onSubmitted
        _selectedTrackIDs = State(initialValue: context.preselectedTrackIDs)
        let isTranslation = context.forcedMode == .translateExistingSubtitle
        let defaultLang = preferences?.defaultSourceLanguage ?? .japanese
        _sourceLanguage = State(
            initialValue: Self.initialSourceLanguage(
                isTranslationOnly: isTranslation,
                candidates: context.candidates,
                preselectedIDs: context.preselectedTrackIDs,
                defaultLanguage: defaultLang
            )
        )
        _translateToChinese = State(initialValue: isTranslation ? true : (preferences?.defaultTranslateToChinese ?? true))
        _serviceMode = State(initialValue: preferences?.defaultServiceMode ?? .onDeviceOffline)
    }

    private static func initialSourceLanguage(
        isTranslationOnly: Bool,
        candidates: [AISubtitleCandidate],
        preselectedIDs: Set<String>,
        defaultLanguage: AISubtitleLanguage
    ) -> AISubtitleLanguage {
        guard isTranslationOnly else { return defaultLanguage }
        if let first = candidates.first(where: { preselectedIDs.contains($0.id) }),
           let code = SubtitleFileNaming.parse(fileName: first.track.title)?.languageCode?.lowercased() {
            switch code {
            case "ja", "jp": return .japanese
            case "en": return .english
            case "ko": return .korean
            default: break
            }
        }
        return .auto
    }

    private var selectedCandidates: [AISubtitleCandidate] {
        context.candidates.filter { selectedTrackIDs.contains($0.id) }
    }

    private var totalDuration: TimeInterval {
        selectedCandidates.reduce(0) { $0 + ($1.track.duration ?? 0) }
    }

    private var hasUnknownDuration: Bool {
        selectedCandidates.contains { $0.track.duration == nil }
    }

    private var hasTranscodeCandidates: Bool {
        selectedCandidates.contains { effectiveMode(for: $0) == .transcribeAudio }
    }

    private var hasExistingSubtitleCandidates: Bool {
        selectedCandidates.contains { effectiveMode(for: $0) == .translateExistingSubtitle }
    }

    private var isTranslationOnlyMode: Bool {
        context.forcedMode == .translateExistingSubtitle
            || (!selectedCandidates.isEmpty && !hasTranscodeCandidates && hasExistingSubtitleCandidates)
    }

    private var usesCloudService: Bool {
        serviceMode == .cloudAI
    }

    private var needsCloudToken: Bool {
        usesCloudService && !accountStore.isActiveConfigured
    }

    private var shouldConfirmLongPaidTask: Bool {
        guard usesCloudService else { return false }
        return isTranslationOnlyMode ? totalDuration > 1800 : totalDuration > 900
    }

    private var estimatedCostDescription: String? {
        guard totalDuration > 0, accountStore.activeProfile.capabilities.supportsRichModelCatalog else { return nil }
        let providerID = accountStore.activeProviderID
        if isTranslationOnlyMode {
            return AIModelCatalog.estimatedCostText(
                slug: preferences.effectiveTranslationModelID(for: providerID),
                durationSeconds: totalDuration,
                in: modelCatalog
            )
        }
        return AIModelCatalog.estimatedMultimodalCostText(
            slug: preferences.effectiveMultimodalModelID(for: providerID),
            durationSeconds: totalDuration,
            in: modelCatalog
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                if needsCloudToken {
                    Section {
                        VStack(alignment: .leading, spacing: 10) {
                            Label("云端 AI 需要配置 \(accountStore.activeProfile.displayName) API Key",
                                  systemImage: "exclamationmark.triangle.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.orange)

                            Text("配置后可获得更准确的听译与中文润色效果，也可先切换为本地离线免费生成。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)

                            HStack(spacing: 10) {
                                Button("去配置 Key") {
                                    isShowingCredentials = true
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)

                                Button("改用本地离线") {
                                    serviceMode = .onDeviceOffline
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                if context.isBatchMode {
                    trackSelectionSection
                } else if let single = selectedCandidates.first {
                    Section(isTranslationOnlyMode ? "目标字幕" : "目标音轨") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(single.track.title)
                                .font(.subheadline.weight(.medium))
                                .fixedSize(horizontal: false, vertical: true)
                            if let duration = single.track.duration {
                                Text("时长 \(duration.formattedDuration) · \(effectiveMode(for: single).displayName)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                Text(effectiveMode(for: single).displayName)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section {
                    ForEach(AISubtitleServiceMode.allCases) { mode in
                        ServiceModeOptionRow(
                            mode: mode,
                            isTranslationOnly: isTranslationOnlyMode,
                            isSelected: serviceMode == mode,
                            estimatedCost: mode == .cloudAI ? estimatedCostDescription : nil
                        ) {
                            serviceMode = mode
                        }
                    }
                } header: {
                    Text(isTranslationOnlyMode ? "选择翻译方式" : "选择生成方式")
                } footer: {
                    if usesCloudService {
                        Text("当前预设：\(preferences.translationStyle.displayName) · 可在右上角「AI 设置」调整模型与高级参数。")
                    } else if isTranslationOnlyMode {
                        Text("需已在系统「设置 > 翻译」中下载对应语言包。")
                    }
                }

                if isTranslationOnlyMode {
                    Section("字幕语言") {
                        Picker("源字幕语言", selection: $sourceLanguage) {
                            ForEach(AISubtitleLanguage.allCases.filter { !$0.isChinese }) { lang in
                                Text(lang.displayName).tag(lang)
                            }
                        }
                    }
                } else {
                    Section("识别选项") {
                        Picker("原声语言", selection: $sourceLanguage) {
                            ForEach(AISubtitleLanguage.allCases) { lang in
                                Text(lang.displayName).tag(lang)
                            }
                        }

                        if !sourceLanguage.isChinese {
                            Toggle("同步生成中文双语", isOn: $translateToChinese)
                        }
                    }
                }

                Section {
                    if needsCloudToken {
                        Button {
                            isShowingCredentials = true
                        } label: {
                            Text("去配置 \(accountStore.activeProfile.displayName) Key")
                                .frame(maxWidth: .infinity)
                                .fontWeight(.semibold)
                        }
                        .buttonStyle(.borderedProminent)
                        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                        .listRowBackground(Color.clear)
                    } else {
                        Button {
                            if shouldConfirmLongPaidTask {
                                isConfirmingLongPaidTask = true
                            } else {
                                submitAndDismiss()
                            }
                        } label: {
                            Text(isTranslationOnlyMode ? "开始翻译" : "开始生成字幕")
                                .frame(maxWidth: .infinity)
                                .fontWeight(.semibold)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(selectedCandidates.isEmpty || isSubmitting)
                        .sensoryFeedback(.impact(weight: .light), trigger: isSubmitting)
                        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                        .listRowBackground(Color.clear)
                    }
                }
            }
            .navigationTitle(isTranslationOnlyMode ? "翻译字幕" : "AI 字幕")
            .navigationBarTitleDisplayMode(.inline)
            .task(id: "\(accountStore.activeProviderID.rawValue)|\(accountStore.credentialRevision)") {
                if !hasInitializedDefaults {
                    hasInitializedDefaults = true
                    sourceLanguage = Self.initialSourceLanguage(
                        isTranslationOnly: context.forcedMode == .translateExistingSubtitle,
                        candidates: context.candidates,
                        preselectedIDs: context.preselectedTrackIDs,
                        defaultLanguage: preferences.defaultSourceLanguage
                    )
                    translateToChinese = context.forcedMode == .translateExistingSubtitle ? true : preferences.defaultTranslateToChinese
                    serviceMode = preferences.defaultServiceMode
                }
                modelCatalog = await catalogService.loadModels(
                    for: accountStore.activeProfile,
                    apiKey: accountStore.activeAPIKeyOrNil()
                )
                await accountStore.refreshKeyInfoIfConfigured()
            }
            .navigationDestination(isPresented: $isShowingCredentials) {
                AIProviderCredentialsView(accountStore: accountStore) {
                    isShowingCredentials = false
                }
            }
            .navigationDestination(isPresented: $isShowingAdvancedSettings) {
                AISubtitleAdvancedSettingsView(
                    preferences: preferences,
                    catalog: modelCatalog,
                    accountStore: accountStore
                )
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("模型与参数", systemImage: "gearshape") {
                        isShowingAdvancedSettings = true
                    }
                }
            }
            .alert("确认批量使用 \(accountStore.activeProfile.displayName)？", isPresented: $isConfirmingLongPaidTask) {
                Button("取消", role: .cancel) {}
                Button("继续生成") { submitAndDismiss() }
            } message: {
                let providerID = accountStore.activeProviderID
                let modelID = isTranslationOnlyMode
                    ? preferences.effectiveTranslationModelID(for: providerID)
                    : preferences.effectiveMultimodalModelID(for: providerID)
                let modeLabel = isTranslationOnlyMode ? "翻译" : "云端听译"
                Text("本次共选中 \(selectedCandidates.count) 项（约 \(totalDuration.formattedDuration)），将通过你的 \(accountStore.activeProfile.displayName) 账户调用 \(modeLabel)（\(modelID)）。")
            }
        }
    }

    private var trackSelectionSection: some View {
        Section {
            ForEach(context.candidates) { candidate in
                let isSelected = selectedTrackIDs.contains(candidate.id)
                Button {
                    if isSelected {
                        selectedTrackIDs.remove(candidate.id)
                    } else {
                        selectedTrackIDs.insert(candidate.id)
                    }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                            .font(.title3)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(candidate.track.title)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)

                            HStack(spacing: 6) {
                                if candidate.track.duration != nil {
                                    Text(candidate.track.durationText)
                                }
                                Text(effectiveMode(for: candidate).displayName)
                                if let badge = candidate.statusBadgeText {
                                    Text("· \(badge)")
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        } header: {
            HStack {
                Text("选择音轨")
                Spacer()
                Button(selectedTrackIDs.count == context.candidates.count ? "全不选" : "全选") {
                    if selectedTrackIDs.count == context.candidates.count {
                        selectedTrackIDs.removeAll()
                    } else {
                        selectedTrackIDs = Set(context.candidates.map(\.id))
                    }
                }
                .font(.caption)
            }
        } footer: {
            let durationText = totalDuration > 0 ? totalDuration.formattedDuration : "未知"
            let unknownNote = hasUnknownDuration ? "（含部分未知时长）" : ""
            Text("已选 \(selectedCandidates.count) 条音轨 · 总时长约 \(durationText)\(unknownNote)")
                .monospacedDigit()
        }
    }

    private func effectiveMode(for candidate: AISubtitleCandidate) -> AISubtitleTaskMode {
        if let forced = context.forcedMode { return forced }
        return candidate.recommendedMode
    }

    private func submitAndDismiss() {
        guard !isSubmitting else { return }
        isSubmitting = true

        let items = selectedCandidates.map { candidate in
            AISubtitleRequestItem(
                localWorkID: context.localWorkID,
                workTitle: context.workTitle,
                track: candidate.track,
                existingSubtitleURL: candidate.existingSubtitleURL,
                mode: effectiveMode(for: candidate)
            )
        }
        let providerID = accountStore.activeProviderID
        store.enqueue(
            items: items,
            sourceLanguage: sourceLanguage,
            translateToChinese: isTranslationOnlyMode ? true : translateToChinese,
            asrEngine: serviceMode.asrEngine,
            multimodalOptions: preferences.multimodalOptions(for: providerID),
            translationEngine: serviceMode.translationEngine,
            translationOptions: preferences.translationOptions(for: providerID)
        )
        onSubmitted?()
        dismiss()
    }
}

private struct ServiceModeOptionRow: View {
    let mode: AISubtitleServiceMode
    let isTranslationOnly: Bool
    let isSelected: Bool
    let estimatedCost: String?
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(isTranslationOnly ? mode.translationTitle : mode.displayTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)

                        if let estimatedCost {
                            Text(estimatedCost)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }

                    Text(isTranslationOnly ? mode.translationDescription : mode.subtitleDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .contentShape(.rect)
            .padding(.vertical, 2)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
