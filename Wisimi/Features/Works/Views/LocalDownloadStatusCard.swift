import SwiftUI
import WisimiCore

struct LocalDownloadStatusCard: View {
    let summary: DownloadSummary
    let downloads: DownloadStore
    var localWorkID: UUID?

    private var isWorkScoped: Bool { localWorkID != nil }

    var body: some View {
        InfoCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Label(isWorkScoped ? "文件下载" : "后台下载", systemImage: "arrow.down.circle")
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 8)
                    Text(isWorkScoped ? summary.completionText : "\(summary.unfinishedWorkCount) 部未完成")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                if !summary.statusText.isEmpty {
                    Text(summary.statusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let progress = summary.progress {
                    ProgressView(value: progress)
                        .accessibilityLabel("\(isWorkScoped ? "作品下载进度" : "总下载进度") \(Int((progress * 100).rounded()))%")
                } else if summary.count(.downloading) > 0 {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("部分文件大小未知")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                ChipFlowLayout(spacing: 8) {
                    if summary.count(.downloading) > 0 {
                        Button(isWorkScoped ? "暂停全部" : "全部暂停", systemImage: "pause") {
                            downloads.pauseAll(localWorkID: localWorkID)
                        }
                        .buttonStyle(.bordered)
                        .frame(minHeight: 44)
                    }
                    if summary.count(.paused) > 0 {
                        Button(isWorkScoped ? "继续全部" : "全部继续", systemImage: "play") {
                            downloads.resumeAll(localWorkID: localWorkID)
                        }
                        .buttonStyle(.bordered)
                        .frame(minHeight: 44)
                    }
                    if summary.count(.failed) > 0 {
                        Button(isWorkScoped ? "重试失败项" : "重试失败", systemImage: "arrow.clockwise") {
                            downloads.retryFailed(localWorkID: localWorkID)
                        }
                        .buttonStyle(.bordered)
                        .frame(minHeight: 44)
                    }
                }
                .disabled(!downloads.isReady)
            }
        }
    }
}
