import Foundation

struct PlaybackQueueItem: Identifiable, Sendable {
    let id: UUID
    let track: TrackNode
    let siblings: [TrackNode]
    let workReference: WorkReference?
    let workTitle: String
    let circleName: String
    let coverURL: URL?

    init(
        id: UUID = UUID(),
        track: TrackNode,
        siblings: [TrackNode],
        workReference: WorkReference?,
        workTitle: String,
        circleName: String,
        coverURL: URL?
    ) {
        self.id = id
        self.track = track
        self.siblings = siblings
        self.workReference = workReference
        self.workTitle = workTitle
        self.circleName = circleName
        self.coverURL = coverURL
    }

    static func makeItems(
        tracks: [TrackNode],
        siblings: [TrackNode],
        work: WorkPresentation
    ) -> [PlaybackQueueItem] {
        tracks.compactMap { track in
            guard track.isPlayable, track.playbackURL != nil else { return nil }
            return PlaybackQueueItem(
                track: track,
                siblings: siblings,
                workReference: work.reference,
                workTitle: work.title,
                circleName: work.circle ?? "",
                coverURL: work.coverURL
            )
        }
    }

    static func collectItems(
        from nodes: [TrackNode],
        siblings: [TrackNode],
        work: WorkPresentation
    ) -> [PlaybackQueueItem] {
        var result: [PlaybackQueueItem] = []
        for node in nodes {
            if let children = node.children {
                result.append(contentsOf: collectItems(from: children, siblings: children, work: work))
            } else if node.isPlayable, node.playbackURL != nil {
                result.append(PlaybackQueueItem(
                    track: node,
                    siblings: siblings,
                    workReference: work.reference,
                    workTitle: work.title,
                    circleName: work.circle ?? "",
                    coverURL: work.coverURL
                ))
            }
        }
        return result
    }
}

extension WorkAudioPlayer {
    func enqueueNext(nodes: [TrackNode], siblings: [TrackNode], work: WorkPresentation) {
        let items = PlaybackQueueItem.collectItems(from: nodes, siblings: siblings, work: work)
        insertItemsAfterCurrent(items)
    }

    func appendToQueue(nodes: [TrackNode], siblings: [TrackNode], work: WorkPresentation) {
        let items = PlaybackQueueItem.collectItems(from: nodes, siblings: siblings, work: work)
        appendItemsToEnd(items)
    }

    func jumpToQueueItem(id: UUID) {
        guard let index = queueItems.firstIndex(where: { $0.id == id }) else { return }
        if sleepTimer == .endOfTrack { setSleepTimer(.off) }
        replaceQueue(queueItems, currentIndex: index, syncContext: true)
        resetOpenRouterSession()
        loadCurrent(siblings: siblings, autoPlay: true)
    }

    func moveQueueItems(fromOffsets: IndexSet, toOffset: Int) {
        guard !queueItems.isEmpty else { return }
        let currentItemID = currentQueueItem?.id
        var updated = queueItems
        let moving = fromOffsets.sorted().map { updated[$0] }
        for index in fromOffsets.sorted(by: >) {
            updated.remove(at: index)
        }
        let removedBeforeDestination = fromOffsets.filter { $0 < toOffset }.count
        let destination = max(0, min(toOffset - removedBeforeDestination, updated.count))
        updated.insert(contentsOf: moving, at: destination)
        let nextIndex = currentItemID.flatMap { id in updated.firstIndex(where: { $0.id == id }) } ?? currentIndex
        replaceQueue(updated, currentIndex: nextIndex)
    }

    func removeQueueItem(id: UUID) {
        guard let removeIndex = queueItems.firstIndex(where: { $0.id == id }) else { return }
        if removeIndex == currentIndex {
            var updated = queueItems
            updated.remove(at: removeIndex)
            if updated.isEmpty {
                clearCurrentPlaybackState()
                return
            }
            replaceQueue(updated, currentIndex: min(removeIndex, updated.count - 1), syncContext: true)
            resetOpenRouterSession()
            loadCurrent(siblings: siblings, autoPlay: playbackState.wantsPlayback)
            return
        }

        let currentItemID = currentQueueItem?.id
        var updated = queueItems
        updated.remove(at: removeIndex)
        let nextIndex = currentItemID.flatMap { id in updated.firstIndex(where: { $0.id == id }) } ?? currentIndex
        replaceQueue(updated, currentIndex: nextIndex)
    }

    func clearUpcomingQueue() {
        guard queueItems.indices.contains(currentIndex) else { return }
        replaceQueue([queueItems[currentIndex]], currentIndex: 0)
    }

    private func insertItemsAfterCurrent(_ items: [PlaybackQueueItem]) {
        guard !items.isEmpty else { return }
        guard !queueItems.isEmpty else {
            startQueue(with: items)
            return
        }
        var updated = queueItems
        let insertionIndex = min(currentIndex + 1, updated.count)
        updated.insert(contentsOf: items, at: insertionIndex)
        replaceQueue(updated, currentIndex: currentIndex)
    }

    private func appendItemsToEnd(_ items: [PlaybackQueueItem]) {
        guard !items.isEmpty else { return }
        guard !queueItems.isEmpty else {
            startQueue(with: items)
            return
        }
        replaceQueue(queueItems + items, currentIndex: currentIndex)
    }

    private func startQueue(with items: [PlaybackQueueItem]) {
        guard !items.isEmpty else { return }
        if sleepTimer == .endOfTrack { setSleepTimer(.off) }
        replaceQueue(items, currentIndex: 0, syncContext: true)
        resetOpenRouterSession()
        loadCurrent(siblings: siblings, autoPlay: true)
    }
}
