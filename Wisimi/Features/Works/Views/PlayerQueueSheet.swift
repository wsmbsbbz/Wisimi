import SwiftUI
import WisimiCore

struct PlayerQueueSheet: View {
    let player: WorkAudioPlayer
    @Environment(\.dismiss) private var dismiss
    @State private var editMode: EditMode = .inactive

    var body: some View {
        NavigationStack {
            Group {
                if player.queueItems.isEmpty {
                    ContentUnavailableView(
                        "播放列表为空",
                        systemImage: "list.bullet",
                        description: Text("长按任意作品中的音轨或文件夹，可选择「下一首播放」或「加入播放列表」。")
                    )
                } else {
                    List {
                        ForEach(Array(player.queueItems.enumerated()), id: \.element.id) { index, item in
                            let isCurrent = index == player.currentIndex
                            Button {
                                player.jumpToQueueItem(id: item.id)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: isCurrent ? "waveform" : "music.note")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(isCurrent ? Color.accentColor : Color.secondary)
                                        .frame(width: 20)

                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.track.title)
                                            .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                                            .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                                            .lineLimit(2)
                                        Text(item.workTitle)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }

                                    Spacer(minLength: 8)

                                    if item.track.duration != nil {
                                        Text(item.track.durationText)
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                        }
                        .onMove { offsets, destination in
                            player.moveQueueItems(fromOffsets: offsets, toOffset: destination)
                        }
                        .onDelete { offsets in
                            let ids = offsets.map { player.queueItems[$0].id }
                            for id in ids {
                                player.removeQueueItem(id: id)
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("播放列表（\(player.queueItems.count)）")
            .navigationBarTitleDisplayMode(.inline)
            .environment(\.editMode, $editMode)
            .onChange(of: player.queueItems.isEmpty) { _, isEmpty in
                if isEmpty {
                    editMode = .inactive
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !player.queueItems.isEmpty {
                        Button(editMode.isEditing ? "完成" : "编辑") {
                            withAnimation {
                                editMode = editMode.isEditing ? .inactive : .active
                            }
                        }
                    }
                }
                if !editMode.isEditing {
                    ToolbarItem(placement: .topBarTrailing) {
                        HStack(spacing: 12) {
                            Button {
                                player.cycleRepeatMode()
                            } label: {
                                Image(systemName: player.repeatMode.systemImageName)
                                    .foregroundStyle(player.repeatMode == .singleTrack ? Color.accentColor : .primary)
                            }
                            .accessibilityLabel("循环模式：\(player.repeatMode.displayName)")

                            Button("完成") { dismiss() }
                        }
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
