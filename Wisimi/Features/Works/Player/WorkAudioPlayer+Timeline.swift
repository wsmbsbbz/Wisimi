import AVFoundation
import UIKit
import WisimiCore

struct PlaybackTimeline {
    static let build: String = {
        guard let url = Bundle.main.url(forResource: "BuildRevision", withExtension: "txt") else { return "unknown" }
        do {
            let revision = try String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            return revision.count == 40 && revision.allSatisfy(\.isHexDigit) ? revision : "invalid"
        } catch {
            return "unreadable"
        }
    }()

    let runID = UUID()
    var sequence: UInt64 = 0
    var lastAdvance: TimeInterval?
    var lastSnapshot = ProcessInfo.processInfo.systemUptime
    var previousStatus: AVPlayer.TimeControlStatus?

    mutating func replaceItem() {
        lastAdvance = nil
        previousStatus = nil
    }
}

extension WorkAudioPlayer {
    func recordTransport(advanced: Bool, periodic: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        let first = advanced && timeline.lastAdvance == nil
        if advanced { timeline.lastAdvance = now }
        if timeline.previousStatus != player.timeControlStatus {
            timeline.previousStatus = player.timeControlStatus
            logPlayback(.info, "transport")
        }
        if first {
            logPlayback(.info, "firstProgress")
        } else if periodic, now - timeline.lastSnapshot >= 60 {
            timeline.lastSnapshot = now
            logPlayback(.info, "snapshot")
        }
    }

    func diagnosticSnapshot() -> String {
        timeline.sequence &+= 1
        let now = ProcessInfo.processInfo.systemUptime
        let gap = timeline.lastAdvance.map { String(Int(now - $0)) } ?? "none"
        let source = currentTrack?.playbackURL.map { $0.isFileURL ? "local" : "online" } ?? "none"
        let timer = switch sleepTimer {
        case .off: "off"
        case .deadline: "deadline"
        case .endOfTrack: "end"
        }
        let queueID = currentQueueItem.map { String($0.id.uuidString.prefix(8)) } ?? "none"
        let item = player.currentItem?.status.rawValue ?? -1
        let waiting = player.reasonForWaitingToPlay?.rawValue ?? "none"
        return "run=\(timeline.runID) seq=\(timeline.sequence) uptime=\(now) queue=\(queueID) item=\(machine.itemID) source=\(source)"
            + " index=\(currentIndex)/\(queueItems.count) mode=\(repeatMode.rawValue) pos=\(position) dur=\(duration) gap=\(gap)"
            + " rate=\(player.rate) transport=\(player.timeControlStatus.rawValue) wait=\(waiting) status=\(item)/\(player.status.rawValue)"
            + " state=\(playbackState) block=\(machine.block.map { String(describing: $0) } ?? "none") session=\(machine.session == .active) activating=\(machine.activating) activation=\(machine.activationID)"
            + " seek=\(machine.seekID)/\(machine.seeking) route=\(outputRoute()) scene=\(UIApplication.shared.applicationState.rawValue)"
            + " timer=\(timer) attempts=\(machine.backgroundAttempts)/\(machine.stallAttempts) task=\(keepAliveHandle != nil)"
    }

    static func diagnosticError(_ error: NSError?) -> String {
        let known = [NSURLErrorDomain, AVFoundationErrorDomain, NSCocoaErrorDomain, NSOSStatusErrorDomain, NSPOSIXErrorDomain]
        let domain = error.map { known.contains($0.domain) ? $0.domain : "other" } ?? "none"
        return "domain=\(domain) code=\(error?.code ?? 0)"
    }
}
