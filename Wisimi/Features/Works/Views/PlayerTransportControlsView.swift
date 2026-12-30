import SwiftUI
import WisimiCore

private enum TransportPalette {
    static let coral = Color(RGBColor(r: 1, g: 142.0 / 255.0, b: 130.0 / 255.0))
    static let coralButtonText = Color(RGBColor(r: 18.0 / 255.0, g: 32.0 / 255.0, b: 42.0 / 255.0))
    static let warmWhite = Color(RGBColor.foregroundLight)
}

struct PlayerTransport: View {
    let player: WorkAudioPlayer
    var palette: AmbientPalette = .duskFallback
    let onNarrationTap: () -> Void
    let openAISettings: () -> Void
    let openSubtitleSheet: (() -> Void)?
    let openQueueSheet: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var showsStatusCapsules: Bool {
        player.sleepTimer != .off || player.repeatMode == .singleTrack
    }

    var body: some View {
        VStack(spacing: 14) {
            if let message = player.playbackError {
                InlineRetryView(message: message, retry: player.retryPlayback)
            } else if player.playbackState == .preparing {
                HStack(spacing: 8) {
                    ProgressView()
                        .tint(Color(palette.accent))
                    Text("正在准备播放…")
                        .font(.caption)
                        .foregroundStyle(Color.white.opacity(0.72))
                }
                .accessibilityElement(children: .combine)
            }
            NarrationStatusStrip(
                state: player.narrationState,
                palette: palette,
                retry: player.retryNarration,
                openSettings: openAISettings
            )
            if showsStatusCapsules {
                HStack(spacing: 8) {
                    if player.repeatMode == .singleTrack {
                        Button {
                            player.cycleRepeatMode()
                        } label: {
                            Label("单曲循环", systemImage: "repeat.1")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Color(palette.accent))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Color.white.opacity(0.10), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .sensoryFeedback(.selection, trigger: player.repeatMode)
                    }

                    if player.sleepTimer != .off {
                        sleepTimerCapsule
                    }
                }
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96)))
            }
            PlayerProgress(player: player)
            PlayerControls(
                player: player,
                palette: palette,
                onNarrationTap: onNarrationTap,
                openAISettings: openAISettings,
                openSubtitleSheet: openSubtitleSheet,
                openQueueSheet: openQueueSheet
            )
        }
        .animation(
            reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.35, bounce: 0),
            value: player.narrationState
        )
        .animation(
            reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.35, bounce: 0),
            value: showsStatusCapsules
        )
        .animation(
            reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.35, bounce: 0),
            value: player.sleepTimer
        )
    }

    @ViewBuilder
    private var sleepTimerCapsule: some View {
        switch player.sleepTimer {
        case .off:
            EmptyView()
        case .endOfTrack:
            Label("本曲结束时停止", systemImage: "moon.zzz.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(Color(palette.accent))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.10), in: Capsule())
        case .deadline(let deadline):
            HStack(spacing: 4) {
                Image(systemName: "moon.zzz.fill")
                Text(timerInterval: Date.now...max(Date.now, deadline), countsDown: true)
                    .monospacedDigit().fixedSize()
                Text("后停止")
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(Color(palette.accent))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.10), in: Capsule())
            .accessibilityElement(children: .combine)
        }
    }
}

struct PlayerProgress: View {
    let player: WorkAudioPlayer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragPosition: TimeInterval?
    @State private var lockedSeekPosition: TimeInterval = 0
    @State private var seekLockUntil = Date.distantPast
    @GestureState private var isDraggingGesture = false

    private static let trackHeight: CGFloat = 5
    private static let restThumbDiameter: CGFloat = 14
    private static let activeThumbDiameter: CGFloat = 17

    private var safeDuration: TimeInterval {
        player.duration.isFinite && player.duration > 0 ? player.duration : 0
    }

    private var canScrub: Bool {
        player.currentTrack != nil && safeDuration > 0
    }

    private var displayedPosition: TimeInterval {
        let playbackPosition = player.position
        if let dragPosition { return dragPosition }
        if Date() < seekLockUntil { return lockedSeekPosition }
        return playbackPosition
    }

    private var progressFraction: Double {
        guard safeDuration > 0, displayedPosition.isFinite else { return 0 }
        return min(max(displayedPosition / safeDuration, 0), 1)
    }

    private var isDragging: Bool {
        dragPosition != nil
    }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { proxy in
                let width = max(proxy.size.width, 1)
                let restRadius = Self.restThumbDiameter / 2
                let travel = max(width - Self.restThumbDiameter, 0)
                let thumbCenterX = restRadius + travel * CGFloat(progressFraction)
                let fillWidth: CGFloat = if progressFraction <= 0 {
                    0
                } else if progressFraction >= 1 {
                    width
                } else {
                    thumbCenterX
                }
                let thumbDiameter = isDragging ? Self.activeThumbDiameter : Self.restThumbDiameter

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.20))
                        .frame(height: Self.trackHeight)

                    Capsule()
                        .fill(Color.white.opacity(0.92))
                        .frame(width: fillWidth, height: Self.trackHeight)

                    Circle()
                        .fill(TransportPalette.warmWhite)
                        .frame(width: thumbDiameter, height: thumbDiameter)
                        .shadow(color: .black.opacity(0.32), radius: isDragging ? 8 : 5, y: 2)
                        .position(x: thumbCenterX, y: proxy.size.height / 2)
                        .animation(
                            reduceMotion ? nil : .spring(duration: 0.2, bounce: 0.15),
                            value: isDragging
                        )
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(.rect)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .updating($isDraggingGesture) { _, state, _ in
                            state = true
                        }
                        .onChanged { value in
                            guard canScrub else { return }
                            dragPosition = seekPosition(for: value.location.x, width: width)
                        }
                        .onEnded { value in
                            guard canScrub else {
                                dragPosition = nil
                                return
                            }
                            let target = seekPosition(for: value.location.x, width: width)
                            commitSeek(to: target)
                        }
                )
            }
            .frame(height: 44)
            .onChange(of: isDraggingGesture) { wasDragging, nowDragging in
                if wasDragging, !nowDragging, dragPosition != nil {
                    dragPosition = nil
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("播放进度")
            .accessibilityValue(
                "\(PlayerTimelineIndex.formatPlaybackTime(displayedPosition)) / \(PlayerTimelineIndex.formatPlaybackTime(player.duration))"
            )
            .accessibilityAdjustableAction { direction in
                guard canScrub else { return }
                let step = max(5, min(30, safeDuration * 0.05))
                let delta = direction == .increment ? step : -step
                let target = PlayerTimelineIndex.skipTarget(
                    from: displayedPosition,
                    delta: delta,
                    duration: safeDuration
                )
                commitSeek(to: target)
            }

            HStack {
                Text(PlayerTimelineIndex.formatPlaybackTime(displayedPosition))
                Spacer()
                Text(PlayerTimelineIndex.formatPlaybackTime(player.duration))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(Color.white.opacity(0.62))
        }
    }

    private func seekPosition(for x: CGFloat, width: CGFloat) -> TimeInterval {
        let restRadius = Self.restThumbDiameter / 2
        let travel = max(width - Self.restThumbDiameter, 1)
        let clampedX = min(max(x - restRadius, 0), travel)
        let fraction = Double(clampedX / travel)
        return PlayerTimelineIndex.clampedSeekTarget(fraction * safeDuration, duration: safeDuration)
    }

    private func commitSeek(to target: TimeInterval) {
        lockedSeekPosition = target
        seekLockUntil = Date().addingTimeInterval(0.25)
        dragPosition = nil
        player.seek(to: target)
    }
}

struct PlayerControls: View {
    let player: WorkAudioPlayer
    var palette: AmbientPalette = .duskFallback
    let onNarrationTap: () -> Void
    let openAISettings: () -> Void
    let openSubtitleSheet: (() -> Void)?
    let openQueueSheet: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 16) {
                Button {
                    player.previous()
                } label: {
                    Image(systemName: "backward.fill")
                        .font(.title3)
                        .foregroundStyle(Color.white.opacity(player.currentTrack == nil ? 0.30 : 0.72))
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .disabled(player.currentTrack == nil)
                .accessibilityLabel("上一曲")

                Button {
                    player.skipBackward(seconds: 15)
                } label: {
                    Image(systemName: "gobackward.15")
                        .font(.title2)
                        .foregroundStyle(Color.white.opacity(player.currentTrack == nil ? 0.35 : 0.92))
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .disabled(player.currentTrack == nil)
                .accessibilityLabel("快退 15 秒")

                PlaybackToggleButton(state: player.playbackState, action: player.togglePlayback)
                    .disabled(player.currentTrack == nil)
                    .opacity(player.currentTrack == nil ? 0.45 : 1)

                Button {
                    player.skipForward(seconds: 15)
                } label: {
                    Image(systemName: "goforward.15")
                        .font(.title2)
                        .foregroundStyle(Color.white.opacity(player.currentTrack == nil ? 0.35 : 0.92))
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .disabled(player.currentTrack == nil)
                .accessibilityLabel("快进 15 秒")

                Button {
                    player.next()
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.title3)
                        .foregroundStyle(Color.white.opacity(player.currentTrack == nil ? 0.30 : 0.72))
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .disabled(player.currentTrack == nil)
                .accessibilityLabel("下一曲")
            }

            HStack(spacing: 12) {
                if player.currentTrack != nil {
                    Button(action: onNarrationTap) {
                        dockCapsule(
                            icon: narrationIconName,
                            title: "旁白",
                            foreground: narrationTint,
                            background: narrationPillBackground
                        )
                    }
                    .accessibilityLabel("AI 语音旁白")
                    .accessibilityValue(narrationAccessibilityValue)
                    .accessibilityIdentifier("player-narration-toggle")
                    .sensoryFeedback(.selection, trigger: player.isNarrationEnabled)
                    .contextMenu {
                        if !player.subtitles.isEmpty || player.isNarrationEnabled {
                            Button(
                                player.isNarrationEnabled ? "关闭 AI 语音旁白" : "开启 AI 语音旁白",
                                systemImage: "waveform",
                                action: onNarrationTap
                            )
                        }
                        if let openSubtitleSheet {
                            Button("生成 / 管理 AI 字幕", systemImage: "captions.bubble", action: openSubtitleSheet)
                        }
                        Button("AI 设置", systemImage: "sparkles", action: openAISettings)
                    }
                }

                Button(action: openQueueSheet) {
                    dockCapsule(
                        icon: "list.bullet",
                        title: player.queueItems.isEmpty ? "列表" : "列表 \(player.queueItems.count)",
                        foreground: Color.white.opacity(0.65),
                        background: Color.white.opacity(0.08)
                    )
                }
                .accessibilityLabel("播放列表")
                .accessibilityIdentifier("player-queue-button")

                if player.hasBilingualSubtitles {
                    Button {
                        player.cycleSubtitleDisplayMode()
                    } label: {
                        dockCapsule(
                            icon: "captions.bubble",
                            title: player.subtitleDisplayMode.shortLabel,
                            foreground: Color.white.opacity(0.65),
                            background: Color.white.opacity(0.08)
                        )
                    }
                    .accessibilityLabel("切换字幕语言，当前\(player.subtitleDisplayMode.displayName)")
                    .accessibilityIdentifier("player-subtitle-cycle")
                    .sensoryFeedback(.selection, trigger: player.subtitleDisplayMode)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(PressFeedbackButtonStyle())
    }

    private func dockCapsule(
        icon: String,
        title: String,
        foreground: Color,
        background: Color
    ) -> some View {
        VStack(spacing: 3) {
            Image(systemName: icon)
                .font(.callout.weight(.semibold))
            Text(title)
                .font(.caption2.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 12)
        .frame(minWidth: 72, minHeight: 48)
        .background(background, in: .rect(cornerRadius: 14))
        .contentShape(.rect(cornerRadius: 14))
    }

    private var narrationIconName: String {
        switch player.narrationState {
        case .failed: "waveform.badge.exclamationmark"
        case .off, .enabled, .preparing: "waveform"
        }
    }

    private var narrationTint: Color {
        if player.subtitles.isEmpty && !player.isNarrationEnabled {
            return Color.white.opacity(0.45)
        }
        switch player.narrationState {
        case .off: return Color.white.opacity(0.65)
        case .enabled, .preparing: return Color(palette.accent)
        case .failed: return TransportPalette.coral
        }
    }

    private var narrationPillBackground: Color {
        switch player.narrationState {
        case .off: return Color.white.opacity(0.08)
        case .enabled, .preparing: return Color(palette.accent).opacity(0.18)
        case .failed: return TransportPalette.coral.opacity(0.20)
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
        case .failed: return "暂不可用"
        }
    }
}

struct NarrationStatusStrip: View {
    let state: NarrationState
    var palette: AmbientPalette = .duskFallback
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
                        ProgressView()
                            .controlSize(.small)
                            .tint(Color(palette.accent))
                        Text("正在准备旁白…")
                    }
                    .foregroundStyle(Color.white.opacity(0.72))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.white.opacity(0.08), in: Capsule())
                    .transition(.opacity)
                }
            case .failed(let message):
                HStack(spacing: 10) {
                    Label("旁白暂不可用", systemImage: "exclamationmark.circle")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(TransportPalette.coral)
                        .lineLimit(1)
                        .accessibilityLabel("旁白暂不可用：\(message)")

                    Spacer(minLength: 4)

                    HStack(spacing: 6) {
                        Button(action: retry) {
                            Text("重试")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(TransportPalette.coralButtonText)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(TransportPalette.coral, in: Capsule())
                        }

                        Button(action: openSettings) {
                            Text("设置")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(TransportPalette.warmWhite)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Color.white.opacity(0.14), in: Capsule())
                        }
                    }
                    .buttonStyle(PressFeedbackButtonStyle())
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(TransportPalette.coral.opacity(0.20), in: .rect(cornerRadius: 14))
                .overlay {
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(TransportPalette.coral.opacity(0.28), lineWidth: 1)
                }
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

struct PlaybackOptionsMenu: View {
    let player: WorkAudioPlayer

    var body: some View {
        Menu {
            Section("循环模式") {
                ForEach(PlaybackRepeatMode.allCases) { mode in
                    Button {
                        player.setRepeatMode(mode)
                    } label: {
                        if player.repeatMode == mode {
                            Label(mode.displayName, systemImage: "checkmark")
                        } else {
                            Label(mode.displayName, systemImage: mode.systemImageName)
                        }
                    }
                }
            }

            Section("睡眠定时器") {
                ForEach([15, 30, 60], id: \.self) { minutes in
                    Button("\(minutes) 分钟后停止") {
                        player.setSleepTimer(.deadline(.now.addingTimeInterval(Double(minutes) * 60)))
                    }
                }
                Button("本曲结束时停止") { player.setSleepTimer(.endOfTrack) }
                if player.sleepTimer != .off {
                    Button("取消定时", role: .destructive) { player.setSleepTimer(.off) }
                }
            }
        } label: {
            Image(systemName: menuIconName)
        }
        .accessibilityLabel("播放选项")
        .accessibilityValue(status)
        .disabled(player.currentTrack == nil)
    }

    private var menuIconName: String {
        if player.sleepTimer != .off { return "moon.zzz.fill" }
        if player.repeatMode == .singleTrack { return "repeat.1" }
        return "moon.zzz"
    }

    private var status: String {
        let timerDesc = switch player.sleepTimer {
        case .off: "未定时"
        case .endOfTrack: "本曲结束时停止"
        case .deadline(let deadline): "将在 \(deadline.formatted(date: .omitted, time: .shortened)) 停止"
        }
        return "\(player.repeatMode.displayName)，\(timerDesc)"
    }
}
