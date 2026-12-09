import SwiftUI
import WisimiCore

struct PlayerTransport: View {
    let player: WorkAudioPlayer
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
                    Text("正在准备播放…").font(.caption).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
            NarrationStatusStrip(
                state: player.narrationState,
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
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(.quaternary.opacity(0.6), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.accentColor)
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
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.quaternary.opacity(0.6), in: Capsule())
        case .deadline(let deadline):
            HStack(spacing: 4) {
                Image(systemName: "moon.zzz.fill")
                Text(timerInterval: Date.now...max(Date.now, deadline), countsDown: true)
                    .monospacedDigit().fixedSize()
                Text("后停止")
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.quaternary.opacity(0.6), in: Capsule())
            .accessibilityElement(children: .combine)
        }
    }
}

struct PlayerProgress: View {
    let player: WorkAudioPlayer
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

struct PlayerControls: View {
    let player: WorkAudioPlayer
    let onNarrationTap: () -> Void
    let openAISettings: () -> Void
    let openSubtitleSheet: (() -> Void)?
    let openQueueSheet: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 16) {
                Button {
                    player.previous()
                } label: {
                    Image(systemName: "backward.fill")
                        .font(.title3)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .accessibilityLabel("上一曲")

                Button {
                    player.skipBackward(seconds: 15)
                } label: {
                    Image(systemName: "gobackward.15")
                        .font(.title3)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .disabled(player.currentTrack == nil)
                .accessibilityLabel("快退 15 秒")

                PlaybackToggleButton(state: player.playbackState, action: player.togglePlayback)
                    .disabled(player.currentTrack == nil)

                Button {
                    player.skipForward(seconds: 15)
                } label: {
                    Image(systemName: "goforward.15")
                        .font(.title3)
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
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .accessibilityLabel("下一曲")
            }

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
                        .frame(width: 64, height: 44)
                        .contentShape(.rect)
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
                } else {
                    Color.clear
                        .frame(width: 64, height: 44)
                }

                Spacer(minLength: 4)

                Button(action: openQueueSheet) {
                    VStack(spacing: 2) {
                        Image(systemName: "list.bullet")
                            .font(.callout.weight(.semibold))
                        Text(player.queueItems.isEmpty ? "列表" : "列表 \(player.queueItems.count)")
                            .font(.caption2.weight(.semibold))
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    .foregroundStyle(.secondary)
                    .frame(width: 64, height: 44)
                    .contentShape(.rect)
                }
                .accessibilityLabel("播放列表")
                .accessibilityIdentifier("player-queue-button")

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
                        .frame(width: 64, height: 44)
                        .contentShape(.rect)
                    }
                    .accessibilityLabel("切换字幕语言，当前\(player.subtitleDisplayMode.displayName)")
                    .accessibilityIdentifier("player-subtitle-cycle")
                    .sensoryFeedback(.selection, trigger: player.subtitleDisplayMode)
                } else {
                    Color.clear
                        .frame(width: 64, height: 44)
                }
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

struct NarrationStatusStrip: View {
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
