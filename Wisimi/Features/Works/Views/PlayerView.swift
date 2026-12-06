// swiftlint:disable file_length
// Phase 3 refactor target
import SwiftUI
import WisimiCore

struct PlayerView: View {
    @ObservedObject var player: WorkAudioPlayer
    let openWorkDetail: () -> Void
    @State private var isShowingSubtitles = false
    @State private var isShowingVideoFullscreen = false
    @State private var isAISettingsPresented = false
    @State private var isMissingSubtitleAlertPresented = false
    @State private var subtitleSheetContext: AISubtitleSheetContext?
    @State private var enableNarrationOnSubtitleSubmit = false
    @State private var aiSubtitles = AISubtitleStore.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if player.currentTrack?.isVideo == true && !isShowingSubtitles {
                    PlayerVideoContent(player: player, isFullscreen: isShowingVideoFullscreen) {
                        isShowingVideoFullscreen = true
                    }
                } else {
                    PlayerMainContent(
                        player: player,
                        isShowingSubtitles: $isShowingSubtitles,
                        openWorkDetail: openWorkDetail,
                        openSubtitleSheet: { mode in
                            openSubtitleSheet(forcedMode: mode, enableNarrationAfterSubmit: false)
                        }
                    )
                }
            }
                .frame(maxWidth: .infinity)
                .frame(maxHeight: .infinity)
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 12)

            PlayerTransport(
                player: player,
                onNarrationTap: handleNarrationButtonTap,
                openAISettings: { isAISettingsPresented = true },
                openSubtitleSheet: player.canGenerateSubtitles ? {
                    openSubtitleSheet(forcedMode: .transcribeAudio, enableNarrationAfterSubmit: false)
                } : nil
            )
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { player.stopIfSleepTimerExpired() }
        }
        .fullScreenCover(isPresented: $isShowingVideoFullscreen) {
            VideoFullscreenView(
                player: player,
                onNarrationTap: {
                    if !player.subtitles.isEmpty || player.isNarrationEnabled {
                        player.toggleNarration()
                    } else {
                        isShowingVideoFullscreen = false
                        handleNarrationButtonTap()
                    }
                },
                openAISettings: {
                    isShowingVideoFullscreen = false
                    isAISettingsPresented = true
                },
                openSubtitleSheet: player.canGenerateSubtitles ? {
                    isShowingVideoFullscreen = false
                    openSubtitleSheet(forcedMode: .transcribeAudio, enableNarrationAfterSubmit: false)
                } : nil
            )
        }
        .onChange(of: player.currentTrack?.isVideo) {
            if player.currentTrack?.isVideo != true { isShowingVideoFullscreen = false }
        }
        .sheet(item: $subtitleSheetContext) { context in
            AISubtitleSheet(context: context, store: aiSubtitles) {
                if enableNarrationOnSubtitleSubmit {
                    player.setNarrationEnabled(true)
                    isShowingSubtitles = true
                }
                enableNarrationOnSubtitleSubmit = false
            }
            .presentationDetents([.large])
        }
        .sheet(isPresented: $isAISettingsPresented) {
            AISettingsSheet(narrationSettings: player.narrationSettings)
                .presentationDetents([.large])
        }
        .alert("当前音轨暂无字幕", isPresented: $isMissingSubtitleAlertPresented) {
            if player.canGenerateSubtitles {
                Button("生成 AI 字幕并开启旁白") {
                    openSubtitleSheet(forcedMode: .transcribeAudio, enableNarrationAfterSubmit: true)
                }
                Button("取消", role: .cancel) {}
            } else {
                Button("前往作品详情", action: openWorkDetail)
                Button("好", role: .cancel) {}
            }
        } message: {
            if player.canGenerateSubtitles {
                Text("AI 语音旁白需要字幕内容。是否为当前音轨生成 AI 字幕？")
            } else {
                Text("在线音轨未提供内置字幕，下载至「本地」后即可生成 AI 字幕并开启语音旁白。")
            }
        }
        .navigationTitle("播放器")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            #if DEBUG
            let screen = ProcessInfo.processInfo.environment["WISIMI_DEBUG_SCREEN"]
            if screen == "narration" || screen == "ai-subtitle" { isShowingSubtitles = true }
            #endif
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    isShowingSubtitles.toggle()
                } label: {
                    Label(isShowingSubtitles ? "返回画面" : "字幕", systemImage: isShowingSubtitles ? "rectangle.on.rectangle" : "captions.bubble")
                }
                .accessibilityIdentifier("player-subtitles")
            }
            ToolbarItem(placement: .topBarTrailing) {
                SleepTimerMenu(player: player)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: openWorkDetail) {
                    Label("作品详情", systemImage: "info.circle")
                }
            }
        }
    }

    private func handleNarrationButtonTap() {
        if player.isNarrationEnabled {
            player.setNarrationEnabled(false)
            return
        }
        if !player.subtitles.isEmpty {
            player.setNarrationEnabled(true)
            return
        }
        if let localWorkID = player.workReference?.localID,
           let track = player.currentTrack,
           aiSubtitles.activeJob(localWorkID: localWorkID, track: track) != nil {
            withAnimation(.easeOut(duration: 0.2)) {
                isShowingSubtitles = true
            }
            return
        }
        isMissingSubtitleAlertPresented = true
    }

    private func openSubtitleSheet(forcedMode: AISubtitleTaskMode, enableNarrationAfterSubmit: Bool) {
        guard let localWorkID = player.workReference?.localID,
              let track = player.currentTrack,
              track.playbackURL != nil else { return }
        enableNarrationOnSubtitleSubmit = enableNarrationAfterSubmit
        let candidate = AISubtitleCandidate(
            track: track,
            existingSubtitleURL: player.currentTrackMatchingSubtitleURL,
            aiRecord: aiSubtitles.record(localWorkID: localWorkID, track: track)
        )
        subtitleSheetContext = AISubtitleSheetContext(
            localWorkID: localWorkID,
            workTitle: player.workTitle,
            candidates: [candidate],
            preselectedTrackIDs: [track.id],
            isBatchMode: false,
            forcedMode: forcedMode
        )
    }
}

private struct PlayerTransport: View {
    @ObservedObject var player: WorkAudioPlayer
    let onNarrationTap: () -> Void
    let openAISettings: () -> Void
    let openSubtitleSheet: (() -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 14) {
            if let message = player.playbackError {
                InlineRetryView(message: message, retry: player.retryPlayback)
            } else if player.playbackState == .preparing {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在准备播放…").font(.caption).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
            NarrationStatusStrip(
                state: player.narrationState,
                retry: player.retryNarration,
                openSettings: openAISettings
            )
            switch player.sleepTimer {
            case .off:
                EmptyView()
            case .endOfTrack:
                Label("本曲结束时停止", systemImage: "moon.zzz.fill")
                    .font(.caption).foregroundStyle(.secondary)
            case .deadline(let deadline):
                HStack(spacing: 4) {
                    Image(systemName: "moon.zzz.fill")
                    Text(timerInterval: Date.now...max(Date.now, deadline), countsDown: true)
                        .monospacedDigit().fixedSize()
                    Text("后停止")
                }
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityElement(children: .combine)
            }
            PlayerProgress(player: player)
            PlayerControls(
                player: player,
                onNarrationTap: onNarrationTap,
                openAISettings: openAISettings,
                openSubtitleSheet: openSubtitleSheet
            )
        }
        .animation(
            reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.35, bounce: 0),
            value: player.narrationState
        )
    }
}

private struct PlayerVideoContent: View {
    @ObservedObject var player: WorkAudioPlayer
    let isFullscreen: Bool
    let openFullscreen: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Group {
                if isFullscreen {
                    Color.black
                } else {
                    VideoSurface(player: player.videoPlayer)
                }
            }
            .clipShape(.rect(cornerRadius: 16))
            .overlay(alignment: .bottom) {
                VideoSubtitleOverlay(player: player)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 58)
            }
            .overlay(alignment: .bottomTrailing) {
                Button(action: openFullscreen) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .padding(12)
                        .background(.ultraThinMaterial, in: .circle)
                }
                .buttonStyle(.plain)
                .padding(12)
                .accessibilityLabel("全屏观看")
                .accessibilityIdentifier("video-fullscreen")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Text(player.currentTrack?.title ?? "")
                .font(.headline)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .copyContextMenu(player.currentTrack?.title ?? "", label: "文件名")
        }
    }
}

private struct VideoFullscreenView: View {
    @ObservedObject var player: WorkAudioPlayer
    let onNarrationTap: () -> Void
    let openAISettings: () -> Void
    let openSubtitleSheet: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var isShowingControls = true

    var body: some View {
        ZStack {
            Button {
                withAnimation(.easeOut(duration: 0.2)) { isShowingControls.toggle() }
            } label: {
                VideoSurface(player: player.videoPlayer)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .ignoresSafeArea()
            .accessibilityLabel(isShowingControls ? "隐藏播放控制" : "显示播放控制")

            VStack(spacing: 12) {
                HStack {
                    if isShowingControls {
                        Text(player.currentTrack?.title ?? "视频")
                            .font(.headline)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button("完成", systemImage: "xmark") { dismiss() }
                        .labelStyle(.iconOnly)
                        .frame(width: 44, height: 44)
                        .accessibilityIdentifier("video-close-fullscreen")
                }
                .padding(.horizontal, 16)
                .background(isShowingControls ? .black.opacity(0.65) : .clear)
                Spacer(minLength: 0)
                VStack(spacing: 12) {
                    VideoSubtitleOverlay(player: player)
                    if isShowingControls {
                        PlayerTransport(
                            player: player,
                            onNarrationTap: onNarrationTap,
                            openAISettings: openAISettings,
                            openSubtitleSheet: openSubtitleSheet
                        )
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(isShowingControls ? .black.opacity(0.65) : .clear)
            }
        }
        .background(.black)
        .preferredColorScheme(.dark)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { player.stopIfSleepTimerExpired() }
        }
    }
}

private struct VideoSubtitleOverlay: View {
    @ObservedObject var player: WorkAudioPlayer

    var body: some View {
        if let subtitle = player.currentSubtitle, player.position < subtitle.end {
            Text(subtitle.displayText(for: player.subtitleDisplayMode))
                .font(.subheadline)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.black.opacity(0.72), in: .rect(cornerRadius: 8))
        }
    }
}

private struct PlayerMainContent: View {
    @ObservedObject var player: WorkAudioPlayer
    @Binding var isShowingSubtitles: Bool
    let openWorkDetail: () -> Void
    let openSubtitleSheet: (AISubtitleTaskMode) -> Void

    var body: some View {
        Group {
            if isShowingSubtitles {
                SubtitleListView(
                    player: player,
                    hideSubtitles: {
                        withAnimation(.easeOut(duration: 0.2)) {
                            isShowingSubtitles = false
                        }
                    },
                    openWorkDetail: openWorkDetail,
                    openSubtitleSheet: openSubtitleSheet
                )
            } else {
                PlayerCoverContent(player: player, isShowingSubtitles: $isShowingSubtitles)
            }
        }
    }
}

private struct PlayerCoverContent: View {
    @ObservedObject var player: WorkAudioPlayer
    @Binding var isShowingSubtitles: Bool

    var body: some View {
        GeometryReader { proxy in
            let coverWidth = min(max(proxy.size.width - 32, 0), max(proxy.size.height - 112, 0) * 4 / 3, 420)
            let coverSize = CGSize(width: coverWidth, height: coverWidth * 3 / 4)

            VStack(spacing: 18) {
                Spacer(minLength: 0)

                Button {
                    withAnimation(.easeOut(duration: 0.2)) {
                        isShowingSubtitles = true
                    }
                } label: {
                    CoverImage(url: player.coverURL, cornerRadius: 20, size: coverSize,
                               placeholderWhenMissing: player.workReference?.localID != nil)
                        .shadow(color: .black.opacity(0.14), radius: 18, y: 8)
                }
                .buttonStyle(.plain)

                VStack(spacing: 6) {
                    Text(player.currentTrack?.title ?? "未播放")
                        .font(.title3.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .copyContextMenu(player.currentTrack?.title ?? "未播放", label: "文件名")
                    Text(player.circleName)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .copyContextMenu(player.circleName, label: "社团名称")
                }

                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct PlayerProgress: View {
    @ObservedObject var player: WorkAudioPlayer
    @State private var dragPosition: TimeInterval?
    @State private var lockedSeekPosition: TimeInterval = 0
    @State private var seekLockUntil = Date.distantPast

    private var displayedPosition: TimeInterval {
        if let dragPosition { return dragPosition }
        if Date() < seekLockUntil { return lockedSeekPosition }
        return player.position
    }

    private var value: Binding<Double> {
        Binding {
            displayedPosition
        } set: { newValue in
            dragPosition = newValue
        }
    }

    var body: some View {
        VStack(spacing: 6) {
            Slider(value: value, in: 0...max(player.duration, 1)) { editing in
                if editing {
                    if dragPosition == nil {
                        dragPosition = displayedPosition
                    }
                } else {
                    let target = dragPosition ?? player.position
                    lockedSeekPosition = target
                    seekLockUntil = Date().addingTimeInterval(0.25)
                    dragPosition = nil
                    player.seek(to: target)
                }
            }

            HStack {
                Text(displayedPosition.formattedDuration)
                Spacer()
                Text(player.duration.formattedDuration)
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }
}

private struct PlayerControls: View {
    @ObservedObject var player: WorkAudioPlayer
    let onNarrationTap: () -> Void
    let openAISettings: () -> Void
    let openSubtitleSheet: (() -> Void)?

    var body: some View {
        HStack(spacing: 0) {
            if player.currentTrack != nil {
                Button(action: onNarrationTap) {
                    VStack(spacing: 2) {
                        Image(systemName: narrationIconName)
                            .font(.callout.weight(.semibold))
                        Text("旁白")
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(narrationTint)
                    .frame(width: 56, height: 44)
                    .contentShape(.rect)
                }
                .accessibilityLabel("AI 语音旁白")
                .accessibilityValue(narrationAccessibilityValue)
                .accessibilityIdentifier("player-narration-toggle")
                .sensoryFeedback(.selection, trigger: player.isNarrationEnabled)
                .contextMenu {
                    if !player.subtitles.isEmpty || player.isNarrationEnabled {
                        Button(player.isNarrationEnabled ? "关闭 AI 语音旁白" : "开启 AI 语音旁白",
                               systemImage: "waveform",
                               action: onNarrationTap)
                    }
                    if let openSubtitleSheet {
                        Button("生成 / 管理 AI 字幕", systemImage: "captions.bubble", action: openSubtitleSheet)
                    }
                    Button("AI 设置", systemImage: "sparkles", action: openAISettings)
                }
            } else {
                Color.clear
                    .frame(width: 56, height: 44)
            }

            Spacer(minLength: 4)

            HStack(spacing: 24) {
                Button {
                    player.previous()
                } label: {
                    Image(systemName: "backward.fill")
                        .font(.title2)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }

                PlaybackToggleButton(state: player.playbackState, action: player.togglePlayback)
                    .disabled(player.currentTrack == nil)

                Button {
                    player.next()
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.title2)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
            }

            Spacer(minLength: 4)

            if player.hasBilingualSubtitles {
                Button {
                    player.cycleSubtitleDisplayMode()
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "captions.bubble")
                            .font(.callout.weight(.semibold))
                        Text(player.subtitleDisplayMode.shortLabel)
                            .font(.caption2.weight(.semibold))
                    }
                    .frame(width: 56, height: 44)
                    .contentShape(.rect)
                }
                .accessibilityLabel("切换字幕语言，当前\(player.subtitleDisplayMode.displayName)")
                .accessibilityIdentifier("player-subtitle-cycle")
                .sensoryFeedback(.selection, trigger: player.subtitleDisplayMode)
            } else {
                Color.clear
                    .frame(width: 56, height: 44)
            }
        }
        .buttonStyle(PressFeedbackButtonStyle())
    }

    private var narrationIconName: String {
        switch player.narrationState {
        case .failed: "waveform.badge.exclamationmark"
        case .off, .enabled, .preparing, .fallback: "waveform"
        }
    }

    private var narrationTint: Color {
        if player.subtitles.isEmpty && !player.isNarrationEnabled {
            return .secondary
        }
        switch player.narrationState {
        case .off: return .primary
        case .enabled, .preparing: return .accentColor
        case .fallback: return .orange
        case .failed: return .red
        }
    }

    private var narrationAccessibilityValue: String {
        if player.subtitles.isEmpty {
            return player.isNarrationEnabled ? "已开启，等待字幕" : "无字幕"
        }
        switch player.narrationState {
        case .off: return "已关闭"
        case .enabled: return "已开启"
        case .preparing: return "正在准备"
        case .fallback: return "已回退免费旁白"
        case .failed: return "暂不可用"
        }
    }
}

private struct SubtitleListView: View {
    @ObservedObject var player: WorkAudioPlayer
    let hideSubtitles: () -> Void
    let openWorkDetail: () -> Void
    let openSubtitleSheet: (AISubtitleTaskMode) -> Void
    @State private var aiSubtitles = AISubtitleStore.shared
    @State private var scrollPhase: ScrollPhase = .idle
    @State private var lastScrollEndedAt = Date.distantPast
    @State private var subtitleAutoScrollResumeAt = Date.distantPast
    @State private var subtitleInteractionToken = 0
    @State private var subtitleFrames: [UUID: CGRect] = [:]
    @State private var emptyActionFrame: CGRect = .null

    private var isInteractingWithScrollView: Bool {
        scrollPhase != .idle
    }

    private var localTrackJob: AISubtitleJob? {
        guard let localWorkID = player.workReference?.localID,
              let track = player.currentTrack else { return nil }
        return aiSubtitles.activeJob(localWorkID: localWorkID, track: track)
    }

    private var showsToolbar: Bool {
        SubtitleToolbarView.shouldShow(for: player)
    }

    var body: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                SubtitleToolbarView(player: player) {
                    openSubtitleSheet(.translateExistingSubtitle)
                }

                ZStack {
                    Color.clear

                    if player.subtitles.isEmpty {
                        emptySubtitleContent
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 10) {
                                ForEach(Array(player.subtitles.enumerated()), id: \.element.id) { index, subtitle in
                                    SubtitleRow(
                                        subtitle: subtitle,
                                        displayMode: player.subtitleDisplayMode,
                                        isCurrent: index == player.currentSubtitleIndex,
                                        frameChanged: { frame in
                                            subtitleFrames[subtitle.id] = frame.isNull ? nil : frame
                                        }
                                    ) {
                                        player.seek(to: subtitle)
                                    }
                                    .id(index)
                                }
                            }
                            .padding(.vertical, 18)
                        }
                        .mask {
                            VStack(spacing: 0) {
                                if showsToolbar {
                                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                                        .frame(height: 12)
                                }
                                Color.black
                            }
                        }
                        .onScrollPhaseChange { oldPhase, newPhase in
                            scrollPhase = newPhase
                            if oldPhase != .idle && newPhase == .idle {
                                lastScrollEndedAt = Date()
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(.rect)
                .coordinateSpace(.named("subtitle-list"))
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.35)
                        .exclusively(before: SpatialTapGesture())
                        .onEnded { result in
                            guard case .second(let value) = result else { return }
                            guard !isInteractingWithScrollView,
                                  Date().timeIntervalSince(lastScrollEndedAt) > 0.15,
                                  !emptyActionFrame.contains(value.location),
                                  !subtitleFrames.values.contains(where: { $0.contains(value.location) }) else { return }
                            hideSubtitles()
                        }
                )
            }
            .background(.thinMaterial, in: .rect(cornerRadius: 20))
            .overlay {
                RoundedRectangle(cornerRadius: 20)
                    .stroke(.quaternary, lineWidth: 1)
            }
            .clipShape(.rect(cornerRadius: 20))
            .task {
                await Task.yield()
                scrollToCurrentSubtitle(with: proxy, animated: false)
            }
            .onChange(of: player.currentSubtitleIndex) {
                guard canAutoScrollToCurrentSubtitle else { return }
                scrollToCurrentSubtitle(with: proxy)
            }
            .onChange(of: isInteractingWithScrollView) {
                delaySubtitleAutoScroll()
            }
            .task(id: subtitleInteractionToken) {
                await scrollToCurrentSubtitleAfterIdle(with: proxy)
            }
        }
    }

    @ViewBuilder
    private var emptySubtitleContent: some View {
        if player.workReference?.localID != nil,
           let track = player.currentTrack,
           track.playbackURL != nil {
            VStack(spacing: 12) {
                if let job = localTrackJob {
                    Label(job.statusLine, systemImage: "captions.bubble")
                        .font(.subheadline.weight(.medium))
                    if job.status.isActive {
                        ProgressView(value: job.progress)
                            .frame(maxWidth: 220)
                    }
                    if let error = job.errorMessage {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                    }
                    HStack(spacing: 10) {
                        if job.status.isActive {
                            Button("暂停") { aiSubtitles.pause(jobID: job.id) }
                                .buttonStyle(.bordered)
                                .frame(minHeight: 44)
                        } else if job.status == .paused || job.status == .failed {
                            Button(job.status == .failed ? "重试" : "继续") {
                                aiSubtitles.resume(jobID: job.id)
                            }
                            .buttonStyle(.borderedProminent)
                            .frame(minHeight: 44)
                        }
                        Button("取消", role: .destructive) { aiSubtitles.cancel(jobID: job.id) }
                            .buttonStyle(.bordered)
                            .frame(minHeight: 44)
                    }
                } else {
                    Text(player.isNarrationEnabled ? "暂无字幕，生成后将自动开启 AI 语音旁白" : "暂无字幕")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("AI 生成字幕", systemImage: "captions.bubble") {
                        openSubtitleSheet(.transcribeAudio)
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(minHeight: 44)
                }
            }
            .padding(20)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("subtitle-list")) } action: { emptyActionFrame = $0 }
            .onDisappear { emptyActionFrame = .null }
        } else {
            VStack(spacing: 12) {
                Text(player.isNarrationEnabled ? "暂无字幕，下载至本地后可生成 AI 字幕与旁白" : "暂无字幕")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("前往作品详情", systemImage: "arrow.down.circle", action: openWorkDetail)
                    .buttonStyle(.bordered)
                    .frame(minHeight: 44)
            }
            .padding(20)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("subtitle-list")) } action: { emptyActionFrame = $0 }
            .onDisappear { emptyActionFrame = .null }
        }
    }

    private var canAutoScrollToCurrentSubtitle: Bool {
        !isInteractingWithScrollView && Date() >= subtitleAutoScrollResumeAt
    }

    private func delaySubtitleAutoScroll() {
        subtitleAutoScrollResumeAt = Date().addingTimeInterval(3)
        subtitleInteractionToken += 1
    }

    private func scrollToCurrentSubtitleAfterIdle(with proxy: ScrollViewProxy) async {
        guard subtitleInteractionToken > 0 else { return }
        let delay = max(subtitleAutoScrollResumeAt.timeIntervalSinceNow, 0)
        if delay > 0 {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
        guard !Task.isCancelled, canAutoScrollToCurrentSubtitle else { return }
        scrollToCurrentSubtitle(with: proxy)
    }

    private func scrollToCurrentSubtitle(with proxy: ScrollViewProxy, animated: Bool = true) {
        guard let index = player.currentSubtitleIndex else { return }
        if animated {
            withAnimation(.easeOut(duration: 0.25)) {
                proxy.scrollTo(index, anchor: .center)
            }
        } else {
            proxy.scrollTo(index, anchor: .center)
        }
    }
}

private struct SubtitleToolbarView: View {
    @ObservedObject var player: WorkAudioPlayer
    let translateCurrent: () -> Void

    static func shouldShow(for player: WorkAudioPlayer) -> Bool {
        guard player.workReference?.localID != nil, !player.subtitles.isEmpty else { return false }
        return player.availableSubtitleSources.count > 1
            || (!player.hasBilingualSubtitles && player.activeSubtitleSource == .original)
    }

    var body: some View {
        if Self.shouldShow(for: player) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    sourceControls
                    Spacer(minLength: 4)
                    modeOrTranslateControls
                }
                VStack(alignment: .leading, spacing: 8) {
                    sourceControls
                    modeOrTranslateControls
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 6)
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private var sourceControls: some View {
        if player.availableSubtitleSources.count > 1 {
            Picker("字幕来源", selection: Binding(
                get: { player.activeSubtitleSource },
                set: { player.selectSubtitleSource($0) }
            )) {
                ForEach(player.availableSubtitleSources, id: \.self) { source in
                    Text(source.displayName).tag(source)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 150)
        } else {
            Text("原配字幕")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var modeOrTranslateControls: some View {
        if !player.hasBilingualSubtitles && player.activeSubtitleSource == .original {
            Button("译为中文", systemImage: "character.bubble", action: translateCurrent)
                .font(.caption.weight(.medium))
                .buttonStyle(.bordered)
                .frame(minHeight: 32)
        }
    }
}

private struct SubtitleRow: View {
    let subtitle: SubtitleLine
    let displayMode: SubtitleDisplayMode
    let isCurrent: Bool
    let frameChanged: (CGRect) -> Void
    let seek: () -> Void

    var body: some View {
        Button(action: seek) {
            Group {
                if displayMode == .bilingual, let translated = subtitle.translatedText, !translated.isEmpty {
                    VStack(spacing: 4) {
                        Text(translated)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isCurrent ? .primary : .secondary)
                        Text(subtitle.originalText)
                            .font(.footnote)
                            .foregroundStyle(isCurrent ? .secondary : .tertiary)
                    }
                } else {
                    Text(subtitle.displayText(for: displayMode))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(isCurrent ? .primary : .secondary)
                }
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .copyContextMenu(subtitle.displayText(for: displayMode), label: "字幕")
        .accessibilityValue(isCurrent ? "当前字幕" : "")
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("subtitle-list")) } action: { frameChanged($0) }
        .onDisappear { frameChanged(.null) }
        .frame(maxWidth: .infinity)
    }
}

private struct NarrationStatusStrip: View {
    let state: NarrationState
    let retry: () -> Void
    let openSettings: () -> Void
    @State private var showPreparing = false

    var body: some View {
        Group {
            switch state {
            case .off, .enabled:
                EmptyView()
            case .preparing:
                if showPreparing {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("正在准备旁白…")
                    }
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
                }
            case .fallback:
                Button(action: openSettings) {
                    Label("已回退免费旁白 · 查看设置", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                .buttonStyle(.plain)
                .transition(.opacity)
            case .failed(let message):
                HStack(spacing: 10) {
                    Label("旁白暂不可用", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.red)
                        .accessibilityLabel("旁白暂不可用：\(message)")
                    Button("重试", action: retry)
                    Button("设置", action: openSettings)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .transition(.opacity)
            }
        }
        .font(.caption)
        .accessibilityIdentifier("narration-status")
        .task(id: state == .preparing) {
            guard state == .preparing else {
                showPreparing = false
                return
            }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            showPreparing = true
        }
    }
}

private struct SleepTimerMenu: View {
    @ObservedObject var player: WorkAudioPlayer

    var body: some View {
        Menu {
            ForEach([15, 30, 60], id: \.self) { minutes in
                Button("\(minutes) 分钟后停止") {
                    player.setSleepTimer(.deadline(.now.addingTimeInterval(Double(minutes) * 60)))
                }
            }
            Button("本曲结束时停止") { player.setSleepTimer(.endOfTrack) }
            if player.sleepTimer != .off {
                Divider()
                Button("取消定时", role: .destructive) { player.setSleepTimer(.off) }
            }
        } label: {
            Image(systemName: player.sleepTimer == .off ? "moon.zzz" : "moon.zzz.fill")
        }
        .accessibilityLabel("睡眠定时器")
        .accessibilityValue(status)
        .disabled(player.currentTrack == nil)
    }

    private var status: String {
        switch player.sleepTimer {
        case .off: "未启用"
        case .endOfTrack: "本曲结束时停止"
        case .deadline(let deadline): "将在 \(deadline.formatted(date: .omitted, time: .shortened)) 停止"
        }
    }
}
