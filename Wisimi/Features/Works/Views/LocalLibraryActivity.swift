import SwiftUI
import WisimiCore

struct LocalLibraryActivity: View {
    let downloads: DownloadStore
    let aiSubtitles: AISubtitleStore
    let showQueue: () -> Void

    var body: some View {
        let globalSummary = DownloadSummary(entries: downloads.entries)
        let aiSummary = aiSubtitles.summary()
        if globalSummary.hasUnfinished {
            LocalDownloadStatusCard(summary: globalSummary, downloads: downloads)
        }

        if aiSummary.hasVisibleActivity {
            AISubtitleCompactBanner(summary: aiSummary, store: aiSubtitles) {
                showQueue()
            }
        }

        if let aiNotice = aiSubtitles.noticeMessage {
            DismissibleNoticeCard(message: aiNotice, autoDismissSeconds: 4) {
                aiSubtitles.noticeMessage = nil
            }
        }

        if let downloadMessage = downloads.message {
            DismissibleNoticeCard(message: downloadMessage, isError: true) {
                downloads.message = nil
            }
        }
    }
}
