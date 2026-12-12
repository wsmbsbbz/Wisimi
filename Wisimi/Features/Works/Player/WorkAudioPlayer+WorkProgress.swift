import Foundation
import WisimiCore

extension WorkAudioPlayer {
    var currentOnlineWorkID: Int? {
        currentQueueItem?.onlineWorkID ?? workReference?.onlineID
    }

    func savedWorkProgress(onlineWorkID: Int?, localWorkID: UUID?) -> WorkPlaybackProgress? {
        snapshotStore.workProgress(onlineWorkID: onlineWorkID, localWorkID: localWorkID)
    }

    func isActiveWork(onlineWorkID: Int?, localWorkID: UUID?) -> Bool {
        guard let workReference else { return false }
        if let localWorkID, workReference == .local(localWorkID) {
            return true
        }
        if let onlineWorkID {
            if workReference == .asmrOne(onlineWorkID) || currentOnlineWorkID == onlineWorkID {
                return true
            }
        }
        return false
    }

    func clearWorkProgress(onlineWorkID: Int?, localWorkID: UUID?) {
        snapshotStore.clearWorkProgress(onlineWorkID: onlineWorkID, localWorkID: localWorkID)
    }

    func flushCurrentWorkProgress() {
        guard let workReference, let currentTrack else { return }
        let resolvedDuration: TimeInterval? = {
            if duration.isFinite, duration > 0 { return duration }
            if let trackDuration = currentTrack.duration, trackDuration.isFinite, trackDuration > 0 {
                return trackDuration
            }
            return nil
        }()
        snapshotStore.saveWorkProgress(
            onlineWorkID: currentOnlineWorkID,
            localWorkID: workReference.localID,
            trackID: currentTrack.id,
            trackTitle: currentTrack.title,
            position: position,
            duration: resolvedDuration
        )
    }

    @discardableResult
    func clearWorkProgressIfFinishedInQueue() -> Bool {
        guard let workReference else { return false }
        let hasRemainingSameWork = queueItems
            .dropFirst(min(currentIndex + 1, queueItems.count))
            .contains { item in
                if item.workReference == workReference { return true }
                if let onlineID = currentOnlineWorkID, item.onlineWorkID == onlineID || item.workReference == .asmrOne(onlineID) {
                    return true
                }
                return false
            }
        guard !hasRemainingSameWork else { return false }
        snapshotStore.clearWorkProgress(onlineWorkID: currentOnlineWorkID, localWorkID: workReference.localID)
        return true
    }

    @discardableResult
    func resumeWork(
        tracks: [TrackNode],
        work: WorkPresentation,
        onlineWorkID: Int? = nil,
        progress: WorkPlaybackProgress
    ) -> Bool {
        guard let context = Self.resumePlaybackContext(for: progress, in: tracks) else {
            return false
        }
        let targetTrack = context.queue[context.index]
        guard targetTrack.playbackURL != nil else { return false }

        if sleepTimer == .endOfTrack { setSleepTimer(.off) }
        flushCurrentWorkProgress()

        let resolvedOnlineID = onlineWorkID ?? work.reference.onlineID
        let items = context.queue.map { item in
            PlaybackQueueItem(
                track: item,
                siblings: context.siblings,
                workReference: work.reference,
                workTitle: work.title,
                circleName: work.circle ?? "",
                coverURL: work.coverURL,
                onlineWorkID: resolvedOnlineID
            )
        }
        replaceQueue(items, currentIndex: context.index, syncContext: true)
        resetOpenRouterSession()
        loadCurrent(siblings: context.siblings, autoPlay: true, resumePosition: progress.position)
        return true
    }

    static func resumePlaybackContext(
        for progress: WorkPlaybackProgress,
        in nodes: [TrackNode]
    ) -> (queue: [TrackNode], siblings: [TrackNode], index: Int)? {
        if let exact = playbackContext(for: progress.trackID, in: nodes) {
            return exact
        }
        return playbackContext(matchingTitle: progress.trackTitle, in: nodes)
    }

    private static func playbackContext(
        matchingTitle title: String,
        in nodes: [TrackNode]
    ) -> (queue: [TrackNode], siblings: [TrackNode], index: Int)? {
        let queue = nodes.playableTracks
        if let index = queue.firstIndex(where: { $0.title == title }) {
            return (queue, nodes, index)
        }
        for node in nodes {
            if let children = node.children,
               let match = playbackContext(matchingTitle: title, in: children) {
                return match
            }
        }
        return nil
    }
}
