import SwiftUI
import WisimiCore

struct PlayerMainContent: View {
    let player: WorkAudioPlayer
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

struct PlayerCoverContent: View {
    let player: WorkAudioPlayer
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
                    CoverImage(
                        url: player.coverURL,
                        cornerRadius: 20,
                        size: coverSize,
                        placeholderWhenMissing: player.workReference?.localID != nil
                    )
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

struct SubtitleListView: View {
    let player: WorkAudioPlayer
    let hideSubtitles: () -> Void
    let openWorkDetail: () -> Void
    let openSubtitleSheet: (AISubtitleTaskMode) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var aiSubtitles = AISubtitleStore.shared
    @State private var scrollPhase: ScrollPhase = .idle
    @State private var isUserScrolling = false
    @State private var lastScrollEndedAt = Date.distantPast
    @State private var subtitleAutoScrollResumeAt = Date.distantPast
    @State private var subtitleInteractionToken = 0
    @State private var hasScrolledAway = false
    @State private var returnToCurrentFeedbackToken = 0
    @State private var subtitleFrames: [UUID: CGRect] = [:]
    @State private var scrollViewportFrame: CGRect = .null
    @State private var emptyActionFrame: CGRect = .null

    private var isInteractingWithScrollView: Bool {
        isUserScrolling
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
                SubtitleToolbarView(
                    availableSources: player.availableSubtitleSources,
                    activeSource: player.activeSubtitleSource,
                    canTranslateOriginal: !player.hasBilingualSubtitles && player.activeSubtitleSource == .original,
                    isVisible: showsToolbar,
                    onSelectSource: { source in
                        player.selectSubtitleSource(source)
                    },
                    onTranslate: {
                        openSubtitleSheet(.translateExistingSubtitle)
                    }
                )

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
                        .id(player.activeSubtitleSource)
                        .transition(.opacity)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("subtitle-list")) } action: { frame in
                            scrollViewportFrame = frame.isNull ? .null : frame
                            refreshScrolledAwayState()
                        }
                        .mask {
                            VStack(spacing: 0) {
                                if showsToolbar {
                                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                                        .frame(height: 12)
                                }
                                Color.black
                                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                                    .frame(height: 12)
                            }
                        }
                        .onScrollPhaseChange { oldPhase, newPhase in
                            scrollPhase = newPhase
                            let wasUserScrolling = isUserScrolling
                            isUserScrolling = SubtitleScrollPolicy.nextIsUserScrolling(
                                wasUserScrolling: wasUserScrolling,
                                newPhase: Self.mapScrollPhase(newPhase)
                            )
                            if oldPhase != .idle && newPhase == .idle {
                                lastScrollEndedAt = Date()
                            }
                            if isUserScrolling || wasUserScrolling {
                                delaySubtitleAutoScroll()
                            }
                            refreshScrolledAwayState()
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
                .overlay(alignment: .bottom) {
                    if hasScrolledAway, player.currentSubtitleIndex != nil, !player.subtitles.isEmpty {
                        Button {
                            hasScrolledAway = false
                            subtitleAutoScrollResumeAt = .distantPast
                            returnToCurrentFeedbackToken += 1
                            scrollToCurrentSubtitle(with: proxy)
                        } label: {
                            Label("回到当前句", systemImage: "scope")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(.regularMaterial, in: Capsule())
                                .overlay {
                                    Capsule()
                                        .stroke(.quaternary, lineWidth: 1)
                                }
                                .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("player-return-to-current")
                        .padding(.bottom, 14)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
                        .sensoryFeedback(.selection, trigger: returnToCurrentFeedbackToken)
                    }
                }
            }
            .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.35, dampingFraction: 1.0), value: hasScrolledAway)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: player.activeSubtitleSource)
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
            .onChange(of: player.activeSubtitleSource) {
                subtitleFrames.removeAll()
                hasScrolledAway = false
                isUserScrolling = false
                subtitleAutoScrollResumeAt = .distantPast
                Task { @MainActor in
                    await Task.yield()
                    scrollToCurrentSubtitle(with: proxy, animated: false)
                }
            }
            .onChange(of: player.currentSubtitleIndex) {
                refreshScrolledAwayState()
                guard canAutoScrollToCurrentSubtitle else { return }
                scrollToCurrentSubtitle(with: proxy)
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
                    let display = job.displayState
                    Label(display.shortStatusText, systemImage: "captions.bubble")
                        .font(.subheadline.weight(.medium))
                    if job.status.isActive {
                        ProgressView(value: job.progress)
                            .frame(maxWidth: 220)
                    }
                    if let error = display.detailMessage {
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

    private static func mapScrollPhase(_ phase: ScrollPhase) -> SubtitleScrollPhaseKind {
        switch phase {
        case .idle: .idle
        case .interacting: .interacting
        case .decelerating: .decelerating
        case .animating, .tracking: .animating
        @unknown default: .animating
        }
    }

    private func refreshScrolledAwayState() {
        let currentIndex = player.currentSubtitleIndex
        let currentFrame: CGRect? = if let currentIndex, player.subtitles.indices.contains(currentIndex) {
            subtitleFrames[player.subtitles[currentIndex].id]
        } else {
            nil
        }
        let isVisible = SubtitleScrollPolicy.isCurrentSubtitleVisible(
            rowMinY: currentFrame.map { Double($0.minY) },
            rowHeight: currentFrame.map { Double($0.height) },
            viewportMinY: Double(scrollViewportFrame.isNull ? 0 : scrollViewportFrame.minY),
            viewportHeight: Double(scrollViewportFrame.isNull ? 0 : scrollViewportFrame.height)
        )
        hasScrolledAway = SubtitleScrollPolicy.shouldShowReturnToCurrentButton(
            hasCurrentSubtitle: currentIndex != nil,
            isSubtitleListEmpty: player.subtitles.isEmpty,
            isUserScrolling: isUserScrolling,
            isCurrentSubtitleVisible: isVisible,
            currentlyShowing: hasScrolledAway
        )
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
        hasScrolledAway = false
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

struct SubtitleToolbarView: View {
    let availableSources: [SubtitleSourceKind]
    let activeSource: SubtitleSourceKind
    let canTranslateOriginal: Bool
    let isVisible: Bool
    let onSelectSource: (SubtitleSourceKind) -> Void
    let onTranslate: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var sourceIndicatorNamespace

    static func shouldShow(for player: WorkAudioPlayer) -> Bool {
        guard player.workReference?.localID != nil, !player.subtitles.isEmpty else { return false }
        return player.availableSubtitleSources.count > 1
            || (!player.hasBilingualSubtitles && player.activeSubtitleSource == .original)
    }

    var body: some View {
        if isVisible {
            HStack(spacing: 10) {
                sourceControls
                Spacer(minLength: 4)
                modeOrTranslateControls
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 6)
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private var sourceControls: some View {
        if availableSources.count > 1 {
            HStack(spacing: 2) {
                ForEach(availableSources, id: \.self) { source in
                    let isSelected = activeSource == source
                    Button {
                        withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.35, dampingFraction: 1.0)) {
                            onSelectSource(source)
                        }
                    } label: {
                        Text(source.displayName)
                            .font(.caption.weight(isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? .primary : .secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background {
                                if isSelected {
                                    Capsule()
                                        .fill(.background)
                                        .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
                                        .matchedGeometryEffect(id: "subtitle-source-pill", in: sourceIndicatorNamespace)
                                }
                            }
                            .contentShape(.capsule)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(3)
            .background(.quaternary.opacity(0.6), in: Capsule())
            .sensoryFeedback(.selection, trigger: activeSource)
        } else {
            Text("原配字幕")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var modeOrTranslateControls: some View {
        if canTranslateOriginal {
            Button("译为中文", systemImage: "character.bubble", action: onTranslate)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .buttonStyle(.bordered)
                .frame(minHeight: 32)
        }
    }
}

struct SubtitleRow: View {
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
