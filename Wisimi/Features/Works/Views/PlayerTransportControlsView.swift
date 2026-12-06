import SwiftUI
import WisimiCore

struct PlayerTransport: View {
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

struct PlayerProgress: View {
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

struct PlayerControls: View {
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

struct SleepTimerMenu: View {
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
