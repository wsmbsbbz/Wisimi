import SwiftUI
import WisimiCore

struct PlayerMainContent: View {
    let player: WorkAudioPlayer
    @Binding var isShowingSubtitles: Bool
    var palette: AmbientPalette = .duskFallback
    var onImageLoaded: ((URL, UIImage) -> Void)?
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
                PlayerCoverContent(
                    player: player,
                    isShowingSubtitles: $isShowingSubtitles,
                    palette: palette,
                    onImageLoaded: onImageLoaded
                )
            }
        }
    }
}

struct PlayerCoverContent: View {
    let player: WorkAudioPlayer
    @Binding var isShowingSubtitles: Bool
    var palette: AmbientPalette = .duskFallback
    var onImageLoaded: ((URL, UIImage) -> Void)?

    private var subtitleChipLabel: String? {
        guard !player.subtitles.isEmpty else { return nil }
        if player.activeSubtitleSource == .aiGenerated {
            return player.hasBilingualSubtitles ? "AI 双语字幕" : "AI 字幕"
        }
        return player.hasBilingualSubtitles ? "双语字幕" : "内嵌字幕"
    }

    var body: some View {
        GeometryReader { proxy in
            let inset: CGFloat = 8
            let coverWidth = min(max(proxy.size.width - inset * 2, 0), max(proxy.size.height - 136, 0) * 4 / 3, 420)
            let coverSize = CGSize(width: coverWidth, height: coverWidth * 3 / 4)

            VStack(spacing: 20) {
                Spacer(minLength: 0)

                Button {
                    withAnimation(.easeOut(duration: 0.2)) { isShowingSubtitles = true }
                } label: {
                    CoverImage(url: player.coverURL, cornerRadius: 22, size: coverSize, onImageLoaded: onImageLoaded)
                        .shadow(color: .black.opacity(0.45), radius: 28, y: 14)
                }
                .buttonStyle(.plain)

                VStack(alignment: .leading, spacing: 6) {
                    Text(player.currentTrack?.title ?? "未播放")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(Color(RGBColor.foregroundLight))
                        .multilineTextAlignment(.leading)
                        .lineLimit(3)
                        .copyContextMenu(player.currentTrack?.title ?? "未播放", label: "文件名")
                    if !player.circleName.isEmpty {
                        Text(player.circleName)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Color.white.opacity(0.62))
                            .lineLimit(1)
                            .copyContextMenu(player.circleName, label: "社团名称")
                    }
                    if subtitleChipLabel != nil || player.queueItems.count > 1 {
                        HStack(spacing: 8) {
                            if let label = subtitleChipLabel {
                                Button {
                                    withAnimation(.easeOut(duration: 0.2)) { isShowingSubtitles = true }
                                } label: {
                                    Label(label, systemImage: "captions.bubble")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(Color(palette.accent))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(Color(palette.accent).opacity(0.14), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                            if player.queueItems.count > 1 {
                                Text("第 \(player.currentIndex + 1)/\(player.queueItems.count) 轨")
                                    .font(.caption2.weight(.medium)).monospacedDigit()
                                    .foregroundStyle(Color.white.opacity(0.68))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color.white.opacity(0.08), in: Capsule())
                            }
                        }
                        .padding(.top, 2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, inset)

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
    @State private var isUserScrolling = false
    @State private var lastScrollEndedAt = Date.distantPast
    @State private var isFollowingCurrentSubtitle = true
    @State private var returnToCurrentFeedbackToken = 0
    @State private var subtitleFrames: [UUID: CGRect] = [:]
    @State private var emptyActionFrame: CGRect = .null

    private var showsReturnToCurrentButton: Bool {
        SubtitleScrollPolicy.shouldShowReturnToCurrentButton(
            isFollowing: isFollowingCurrentSubtitle,
            isSubtitleListEmpty: player.subtitles.isEmpty
        )
    }

    private var localTrackJob: AISubtitleJob? {
        guard let localWorkID = player.workReference?.localID,
              let track = player.currentTrack else { return nil }
        return aiSubtitles.matchingUnfinishedJob(localWorkID: localWorkID, track: track)
    }

    private var showsToolbar: Bool {
        SubtitleToolbarView.shouldShow(for: player, hasActiveJob: localTrackJob != nil)
    }

    private var showsGenerationStrip: Bool {
        localTrackJob != nil && !player.subtitles.isEmpty
    }

    var body: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                SubtitleToolbarView(
                    availableSources: player.availableSubtitleSources,
                    activeSource: player.activeSubtitleSource,
                    header: player.activeSubtitleHeader,
                    canTranslateOriginal: !player.hasBilingualSubtitles
                        && player.activeSubtitleSource == .original
                        && localTrackJob == nil,
                    isVisible: showsToolbar,
                    onSelectSource: { source in
                        player.selectSubtitleSource(source)
                    },
                    onTranslate: {
                        openSubtitleSheet(.translateExistingSubtitle)
                    }
                )

                if let job = localTrackJob, showsGenerationStrip {
                    let matchingPreview = player.activeSubtitlePreview?.jobID == job.id
                        ? player.activeSubtitlePreview
                        : nil
                    SubtitleGenerationStrip(
                        job: job,
                        preview: matchingPreview,
                        isDisplayingPreview: player.isDisplayingActivePreview && matchingPreview != nil,
                        position: player.position,
                        onPause: { aiSubtitles.pause(jobID: job.id) },
                        onResume: { aiSubtitles.resume(jobID: job.id) },
                        onSkip: { aiSubtitles.skipFailedSegmentAndResume(jobID: job.id) },
                        onCancel: { aiSubtitles.cancel(jobID: job.id) }
                    )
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
                                }

                                if let job = localTrackJob,
                                   player.isDisplayingActivePreview,
                                   let preview = player.activeSubtitlePreview,
                                   preview.jobID == job.id {
                                    SubtitleFrontierFooterRow(
                                        job: job,
                                        preview: preview,
                                        position: player.position
                                    )
                                }
                            }
                            .padding(.top, 18)
                            .padding(.bottom, showsReturnToCurrentButton ? 52 : 18)
                        }
                        .id(player.activeSubtitleSource)
                        .transition(.opacity)
                        .mask {
                            VStack(spacing: 0) {
                                if showsToolbar || showsGenerationStrip {
                                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                                        .frame(height: 12)
                                }
                                Color.black
                                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                                    .frame(height: 12)
                            }
                        }
                        .onScrollPhaseChange { oldPhase, newPhase in
                            let phase = Self.mapScrollPhase(newPhase)
                            isUserScrolling = SubtitleScrollPolicy.nextIsUserScrolling(
                                wasUserScrolling: isUserScrolling,
                                newPhase: phase
                            )
                            isFollowingCurrentSubtitle = SubtitleScrollPolicy.nextIsFollowing(
                                isFollowing: isFollowingCurrentSubtitle,
                                newPhase: phase
                            )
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
                            guard !isUserScrolling,
                                  Date().timeIntervalSince(lastScrollEndedAt) > 0.15,
                                  !emptyActionFrame.contains(value.location),
                                  !subtitleFrames.values.contains(where: { $0.contains(value.location) }) else { return }
                            hideSubtitles()
                        }
                )
                .overlay(alignment: .bottom) {
                    if showsReturnToCurrentButton {
                        Button {
                            isFollowingCurrentSubtitle = true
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
            .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.35, dampingFraction: 1.0), value: showsReturnToCurrentButton)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: player.activeSubtitleSource)
            .background(.thinMaterial, in: .rect(cornerRadius: 20))
            .overlay {
                RoundedRectangle(cornerRadius: 20)
                    .stroke(.quaternary, lineWidth: 1)
            }
            .clipShape(.rect(cornerRadius: 20))
            .task {
                isFollowingCurrentSubtitle = true
                await Task.yield()
                scrollToCurrentSubtitle(with: proxy, animated: false)
            }
            .onChange(of: player.currentTrack?.id) {
                isFollowingCurrentSubtitle = true
                subtitleFrames.removeAll()
                isUserScrolling = false
                Task { @MainActor in
                    await Task.yield()
                    scrollToCurrentSubtitle(with: proxy, animated: false)
                }
            }
            .onChange(of: player.activeSubtitleSource) {
                isFollowingCurrentSubtitle = true
                subtitleFrames.removeAll()
                isUserScrolling = false
                Task { @MainActor in
                    await Task.yield()
                    scrollToCurrentSubtitle(with: proxy, animated: false)
                }
            }
            .onChange(of: player.subtitles.isEmpty) { wasEmpty, isEmpty in
                guard wasEmpty, !isEmpty else { return }
                isFollowingCurrentSubtitle = true
                Task { @MainActor in
                    await Task.yield()
                    scrollToCurrentSubtitle(with: proxy, animated: false)
                }
            }
            .onChange(of: player.currentSubtitleIndex) {
                guard isFollowingCurrentSubtitle else { return }
                scrollToCurrentSubtitle(with: proxy)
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
                    if let stageDetail = job.activeStageDetail {
                        Text(stageDetail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .multilineTextAlignment(.center)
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
                        if job.status == .failed, job.canSkipFailedUnit {
                            Button(job.skipFailedUnitTitle) {
                                aiSubtitles.skipFailedSegmentAndResume(jobID: job.id)
                            }
                            .buttonStyle(.bordered)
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

    private func scrollToCurrentSubtitle(with proxy: ScrollViewProxy, animated: Bool = true) {
        guard let targetID = player.currentSubtitle?.id
            ?? SubtitleScrollPolicy.returnID(at: player.position, in: player.subtitles) else { return }
        if animated {
            withAnimation(.easeOut(duration: 0.25)) {
                proxy.scrollTo(targetID, anchor: .center)
            }
        } else {
            proxy.scrollTo(targetID, anchor: .center)
        }
    }
}

struct SubtitleToolbarView: View {
    let availableSources: [SubtitleSourceKind]
    let activeSource: SubtitleSourceKind
    let header: AISubtitleVTTHeader?
    let canTranslateOriginal: Bool
    let isVisible: Bool
    let onSelectSource: (SubtitleSourceKind) -> Void
    let onTranslate: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var sourceIndicatorNamespace

    static func shouldShow(for player: WorkAudioPlayer, hasActiveJob: Bool = false) -> Bool {
        guard player.workReference?.localID != nil, !player.subtitles.isEmpty else { return false }
        return player.availableSubtitleSources.count > 1
            || player.activeSubtitleHeader != nil
            || (!hasActiveJob && !player.hasBilingualSubtitles && player.activeSubtitleSource == .original)
    }

    var body: some View {
        if isVisible {
            HStack(spacing: 8) {
                sourceControls
                Spacer(minLength: 4)
                if let header {
                    Text(header.badgeSummary)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .accessibilityIdentifier("subtitle-vtt-metadata")
                }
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
