import AVFoundation
import Combine
import Foundation
import Observation
import WisimiCore
#if os(iOS)
import MediaPlayer
import UIKit
#endif

extension PlaybackState {
    var wantsPlayback: Bool { self != .paused }
}

enum SleepTimer: Equatable {
    case off
    case deadline(Date)
    case endOfTrack

    func hasExpired(at now: Date = .now) -> Bool {
        if case .deadline(let deadline) = self { return now >= deadline }
        return false
    }
}

@Observable
@MainActor
final class WorkAudioPlayer {
    private(set) var queueItems: [PlaybackQueueItem] = []
    private(set) var currentIndex = 0
    private(set) var workReference: WorkReference?
    private(set) var workTitle = ""
    private(set) var circleName = ""
    private(set) var coverURL: URL?
    private(set) var position: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    @ObservationIgnored var onPlaybackIntentChanged: ((Bool) -> Void)?
    private(set) var playbackState: PlaybackState = .paused {
        didSet {
            if oldValue.wantsPlayback != playbackState.wantsPlayback {
                onPlaybackIntentChanged?(playbackState.wantsPlayback)
            }
        }
    }
    private(set) var playbackError: String?
    private(set) var sleepTimer: SleepTimer = .off
    private(set) var repeatMode: PlaybackRepeatMode
    struct PrefetchKey: Hashable {
        let subtitleID: SubtitleLine.ID
        let fingerprint: String
    }

    private(set) var subtitles: [SubtitleLine] = []
    private(set) var currentSubtitleIndex: Int?
    private(set) var subtitleDisplayMode: SubtitleDisplayMode
    private(set) var activeSubtitleSource: SubtitleSourceKind = .original
    private(set) var availableSubtitleSources: [SubtitleSourceKind] = []
    private(set) var activeSubtitlePreview: AISubtitlePreviewSnapshot?
    private(set) var activeSubtitleHeader: AISubtitleVTTHeader?
    private(set) var narrationState: NarrationState = .off
    private(set) var isNarrationEnabled: Bool

    @ObservationIgnored let narrationSettings: AINarrationSettings
    @ObservationIgnored let source: WorkSource
    @ObservationIgnored let subtitleController: SubtitleTrackController
    @ObservationIgnored let snapshotStore: PlaybackSnapshotStore
    @ObservationIgnored let synthesis: TTSCoordinator
    @ObservationIgnored let narrationSkipStore: NarrationSkipStore
    @ObservationIgnored let narrationSkipModelProvider: @MainActor () -> String
    @ObservationIgnored let narrationSkipCredentialKeyProvider: @MainActor () -> String
    private(set) var player = AVPlayer()
    @ObservationIgnored private(set) var narrationPlayer = AVPlayer()

    @ObservationIgnored var siblings: [TrackNode] = []
    @ObservationIgnored var sleepTimerTask: Task<Void, Never>?
    @ObservationIgnored var timeObserver: Any?
    @ObservationIgnored var endObserver: NSObjectProtocol?
    @ObservationIgnored var failureObserver: NSObjectProtocol?
    @ObservationIgnored var stalledObserver: NSObjectProtocol?
    @ObservationIgnored var errorLogObserver: NSObjectProtocol?
    @ObservationIgnored var itemStatusCancellable: AnyCancellable?
    @ObservationIgnored var activeSessionObserver: NSObjectProtocol?
    @ObservationIgnored var interruptionObserver: NSObjectProtocol?
    @ObservationIgnored var resumptionObserver: NSObjectProtocol?
    @ObservationIgnored var routeChangeObserver: NSObjectProtocol?
    @ObservationIgnored var mediaResetObserver: NSObjectProtocol?
    @ObservationIgnored var mediaLostObserver: NSObjectProtocol?
    @ObservationIgnored var rateDidChangeObserver: NSObjectProtocol?
    @ObservationIgnored var playerStatusCancellable: AnyCancellable?
    @ObservationIgnored var narrationSettingsObserverID: UUID?
    @ObservationIgnored var loadTask: Task<Void, Never>?
    @ObservationIgnored var durationLoadTask: Task<Void, Never>?
    @ObservationIgnored var narrationTask: Task<Void, Never>?
    @ObservationIgnored var narrationCutoffTask: Task<Void, Never>?
    @ObservationIgnored var narrationCutoffGeneration: UInt64 = 0
    @ObservationIgnored var narrationSkipTask: Task<Void, Never>?
    @ObservationIgnored var narrationSkipGeneration: UInt64 = 0
    @ObservationIgnored var narrationSkipInputKey: NarrationSkipInputKey?
    @ObservationIgnored var narrationSkipFingerprint: String?
    @ObservationIgnored var narrationSkippedIndices: Set<Int> = []
    @ObservationIgnored var subtitleRevision: UInt64 = 0
    @ObservationIgnored var stallRecoveryTask: Task<Void, Never>?
    @ObservationIgnored var prefetchTasks: [PrefetchKey: Task<Void, Never>] = [:]
    @ObservationIgnored var failedPrefetchKeys: Set<PrefetchKey> = []
    @ObservationIgnored var prefetchGeneration: UInt64 = 0
    @ObservationIgnored var subtitleLoadGeneration: UInt64 = 0
    @ObservationIgnored var artworkTask: Task<Void, Never>?
    @ObservationIgnored var nowPlayingArtworkURL: URL?
    @ObservationIgnored private(set) var machine = PlaybackMachine()
    @ObservationIgnored var isOutputPlaying: (AVPlayer) -> Bool = { $0.timeControlStatus == .playing && $0.rate > 0 }
    @ObservationIgnored var outputRoute: () -> PlaybackRoute = { PlaybackRoute(AVAudioSession.sharedInstance().currentRoute) }
    @ObservationIgnored var otherAudioPlaying: () -> Bool = { AVAudioSession.sharedInstance().secondaryAudioShouldBeSilencedHint }
    @ObservationIgnored var timeline = PlaybackTimeline()
    @ObservationIgnored var lifecycleObservers: [NSObjectProtocol] = []
    @ObservationIgnored var stallDeadline: ContinuousClock.Instant?
    @ObservationIgnored var stallRecoveryDelays: [Duration] = [.seconds(5), .seconds(10), .seconds(15)]
    @ObservationIgnored var stallRecoveryClamped = false
    @ObservationIgnored var stallRecoveryKeepAliveAttempted = false
    @ObservationIgnored var lastSavedPosition: TimeInterval = -1
    @ObservationIgnored var lastNarrationID: String?
    @ObservationIgnored var lastSkippedNarrationKey: String?
    @ObservationIgnored var lastNarrationWindow: Range<TimeInterval>?
    @ObservationIgnored var keepAliveHandle: PlaybackKeepAliveHandle?
    @ObservationIgnored var keepAliveController = PlaybackKeepAliveController.live
    @ObservationIgnored var makePlayerItem: @MainActor (URL) -> AVPlayerItem = { AVPlayerItem(url: $0) }
    #if os(iOS)
    static weak var activeRemoteCommandOwner: WorkAudioPlayer?
    @ObservationIgnored var remoteCommandGeneration: UInt64 = 0
    @ObservationIgnored var remoteCommandTargets: [(command: MPRemoteCommand, target: Any)] = []
    #endif

    static func currentSubtitleIndex(at position: TimeInterval, in subtitles: [SubtitleLine]) -> Int? {
        PlayerTimelineIndex.currentSubtitleIndex(at: position, in: subtitles)
    }

    static func prefetchIndices(after index: Int, subtitleCount: Int) -> [Int] {
        PlayerTimelineIndex.prefetchIndices(after: index, subtitleCount: subtitleCount)
    }

    init(
        source: WorkSource,
        narrationSettings: AINarrationSettings,
        subtitleStorage: AISubtitleStorage = .shared,
        snapshotStore: PlaybackSnapshotStore = PlaybackSnapshotStore(),
        synthesis: TTSCoordinator = TTSCoordinator(),
        subtitlePreviewProvider: SubtitleTrackController.PreviewLoader? = nil,
        narrationSkipStore: NarrationSkipStore = .shared,
        narrationSkipModelProvider: (@MainActor () -> String)? = nil,
        narrationSkipCredentialKeyProvider: (@MainActor () -> String)? = nil
    ) {
        self.source = source
        self.narrationSettings = narrationSettings
        self.isNarrationEnabled = narrationSettings.isEnabled
        let controller = SubtitleTrackController(
            source: source,
            storage: subtitleStorage,
            previewLoader: subtitlePreviewProvider
        )
        self.subtitleController = controller
        self.snapshotStore = snapshotStore
        self.synthesis = synthesis
        self.narrationSkipStore = narrationSkipStore
        self.narrationSkipModelProvider = narrationSkipModelProvider ?? {
            AISubtitlePreferences.shared.effectiveTranslationModelID(
                for: AIProviderAccountStore.shared.activeProviderID
            )
        }
        self.narrationSkipCredentialKeyProvider = narrationSkipCredentialKeyProvider ?? {
            "\(AIProviderAccountStore.shared.activeProviderID.rawValue)|\(AIProviderAccountStore.shared.credentialRevision)"
        }
        self.subtitleDisplayMode = controller.displayMode
        self.repeatMode = snapshotStore.loadRepeatMode()
        configureRemoteCommands()
        observeAudioSession()
        observeNarrationSettings()
        bindPlayers()
        logPlayback(.info, "startup build=\(PlaybackTimeline.build)")
        Task { await restorePlayback() }
    }

    func rebuildPlayers() {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        playerStatusCancellable = nil
        player = AVPlayer()
        narrationPlayer = AVPlayer()
        bindPlayers()
    }

    private func bindPlayers() {
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        narrationPlayer.volume = Float(narrationSettings.volume)
        narrationState = narrationSettings.isEnabled ? .enabled : .off
        playerStatusCancellable = player.publisher(for: \.timeControlStatus)
            .sink { [weak self, weak player] _ in
                Task { @MainActor in
                    guard let self, self.player === player else { return }
                    self.syncProgress()
                }
            }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self, weak player] _ in
            MainActor.assumeIsolated {
                guard let self, self.player === player else { return }
                self.syncProgress(periodic: true)
            }
        }
    }

    isolated deinit {
        #if os(iOS)
        removeRemoteCommands()
        #endif
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        if let narrationSettingsObserverID {
            narrationSettings.removeChangeObserver(narrationSettingsObserverID)
        }
        lifecycleObservers.forEach(NotificationCenter.default.removeObserver)
        for observer in [
            endObserver,
            failureObserver,
            stalledObserver,
            errorLogObserver,
            activeSessionObserver,
            interruptionObserver,
            resumptionObserver,
            routeChangeObserver,
            mediaResetObserver,
            mediaLostObserver,
            rateDidChangeObserver
        ].compactMap({ $0 }) {
            NotificationCenter.default.removeObserver(observer)
        }
        sleepTimerTask?.cancel()
        loadTask?.cancel()
        durationLoadTask?.cancel()
        narrationTask?.cancel()
        narrationCutoffTask?.cancel()
        narrationSkipTask?.cancel()
        stallRecoveryTask?.cancel()
        artworkTask?.cancel()
        cancelPrefetchTasks()
        endPlaybackKeepAlive()
    }

    var queue: [TrackNode] {
        queueItems.map(\.track)
    }

    var currentQueueItem: PlaybackQueueItem? {
        queueItems.indices.contains(currentIndex) ? queueItems[currentIndex] : nil
    }

    var currentTrack: TrackNode? {
        currentQueueItem?.track
    }

    var currentSubtitle: SubtitleLine? {
        guard let currentSubtitleIndex, subtitles.indices.contains(currentSubtitleIndex) else { return nil }
        return subtitles[currentSubtitleIndex]
    }

    var hasBilingualSubtitles: Bool {
        subtitles.contains(where: \.isBilingual)
    }

    var currentTrackMatchingSubtitleURL: URL? {
        guard let currentTrack else { return nil }
        return siblings.matchingSubtitle(for: currentTrack)?.downloadSourceURL
    }

    var canGenerateSubtitles: Bool {
        workReference?.localID != nil && currentTrack?.playbackURL != nil
    }

    func resetEndOfTrackSleepTimerIfNeeded() {
        if sleepTimer == .endOfTrack { setSleepTimer(.off) }
    }

    func play(
        queue: [TrackNode],
        start track: TrackNode,
        siblings: [TrackNode],
        work: WorkPresentation,
        onlineWorkID: Int? = nil
    ) {
        guard let index = queue.firstIndex(where: { $0.id == track.id }), queue[index].playbackURL != nil else { return }
        resetEndOfTrackSleepTimerIfNeeded()
        flushCurrentWorkProgress()
        let resolvedOnlineID = onlineWorkID ?? work.reference.onlineID
        queueItems = queue.map { item in
            PlaybackQueueItem(
                track: item,
                siblings: siblings,
                workReference: work.reference,
                workTitle: work.title,
                circleName: work.circle ?? "",
                coverURL: work.coverURL,
                onlineWorkID: resolvedOnlineID
            )
        }
        currentIndex = index
        applyCurrentQueueItemContext()
        resetNarrationSession()
        loadCurrent(siblings: siblings, autoPlay: true)
    }

    func removeLocalWorkFromPlayback(
        _ id: UUID,
        onlineWorkID: Int? = nil,
        trackID: String? = nil,
        trackTitle: String? = nil
    ) {
        let targetRef = WorkReference.local(id)
        if let current = currentQueueItem, current.workReference == targetRef {
            if let trackID, current.track.id != trackID {
                let currentID = current.id
                let updated = queueItems.filter { !($0.workReference == targetRef && $0.track.id == trackID) }
                if !updated.isEmpty, let newIndex = updated.firstIndex(where: { $0.id == currentID }) {
                    queueItems = updated
                    currentIndex = newIndex
                    applyCurrentQueueItemContext()
                } else {
                    clearCurrentPlaybackState()
                }
            } else {
                let updated = queueItems.filter { item in
                    item.workReference != targetRef || (trackID != nil && item.track.id != trackID)
                }
                if updated.isEmpty {
                    clearCurrentPlaybackState()
                } else {
                    queueItems = updated
                    currentIndex = min(currentIndex, updated.count - 1)
                    applyCurrentQueueItemContext()
                    loadCurrent(siblings: siblings, autoPlay: playbackState.wantsPlayback, reuseActiveAudioSession: machine.session == .active)
                }
            }
        } else {
            let currentID = currentQueueItem?.id
            queueItems.removeAll { item in
                item.workReference == targetRef && (trackID == nil || item.track.id == trackID)
            }
            if let currentID, let newIndex = queueItems.firstIndex(where: { $0.id == currentID }) {
                currentIndex = newIndex
            }
        }
        snapshotStore.clearIfMatchesLocalWork(id, trackID: trackID)
        snapshotStore.clearWorkProgressIfMatches(
            localWorkID: id,
            onlineWorkID: onlineWorkID,
            trackID: trackID,
            trackTitle: trackTitle
        )
    }

    func togglePlayback() {
        if playbackState.wantsPlayback {
            pauseCurrent(reason: "userToggle")
        } else {
            playCurrent()
        }
    }

    func setRepeatMode(_ mode: PlaybackRepeatMode) {
        guard repeatMode != mode else { return }
        repeatMode = mode
        logPlayback(.info, "modeChanged")
        snapshotStore.saveRepeatMode(mode)
    }

    func applyCurrentQueueItemContext() {
        guard let item = currentQueueItem else { return }
        workReference = item.workReference
        workTitle = item.workTitle
        circleName = item.circleName
        coverURL = item.coverURL
        siblings = item.siblings
    }

    func replaceQueue(_ items: [PlaybackQueueItem], currentIndex: Int, syncContext: Bool = false) {
        queueItems = items
        self.currentIndex = currentIndex
        if syncContext {
            applyCurrentQueueItemContext()
        }
    }

    func setSleepTimer(_ timer: SleepTimer) {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sleepTimer = timer
        logPlayback(.info, "timerChanged")
        guard case .deadline(let deadline) = timer else { return }
        if stopIfSleepTimerExpired() { return }
        sleepTimerTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
            } catch {
                return
            }
            guard let self, self.sleepTimer == timer else { return }
            self.setSleepTimer(.off)
            self.send(.stop(.timer))
        }
    }

    @discardableResult
    func stopIfSleepTimerExpired() -> Bool {
        guard sleepTimer.hasExpired() else { return false }
        setSleepTimer(.off)
        send(.stop(.timer))
        return true
    }

    func updatePlaybackProgress(position: TimeInterval? = nil, duration: TimeInterval? = nil) {
        if let position { self.position = position }
        if let duration { self.duration = duration }
    }

    func transition(_ event: PlaybackMachine.Event, expired: Bool = false) -> PlaybackMachine.Effect {
        let effect = machine.reduce(event, deadlineExpired: expired)
        if playbackState != machine.state { playbackState = machine.state }
        return effect
    }

    func setPlaybackError(_ message: String?) {
        playbackError = message
    }

    func setCurrentSubtitleIndex(_ index: Int?) {
        currentSubtitleIndex = index
    }

    func setNarrationState(_ state: NarrationState) {
        narrationState = state
    }

    func setIsNarrationEnabledValue(_ value: Bool) {
        isNarrationEnabled = value
    }

    func setSubtitleDisplayModeValue(_ mode: SubtitleDisplayMode) {
        subtitleDisplayMode = mode
    }

    func setSubtitleState(
        lines: [SubtitleLine],
        sources: [SubtitleSourceKind],
        active: SubtitleSourceKind,
        preview: AISubtitlePreviewSnapshot? = nil,
        header: AISubtitleVTTHeader? = nil
    ) {
        let wasDisplayingPreview = isDisplayingActivePreview
        let linesOrSourceChanged = subtitles != lines || activeSubtitleSource != active
        subtitles = lines
        availableSubtitleSources = sources
        activeSubtitleSource = active
        activeSubtitlePreview = preview
        activeSubtitleHeader = header
        if linesOrSourceChanged || wasDisplayingPreview != isDisplayingActivePreview {
            subtitleRevision &+= 1
        }
    }

    #if DEBUG
    func setDebugMetadata(
        queue: [TrackNode]? = nil,
        siblings: [TrackNode]? = nil,
        currentIndex: Int? = nil,
        workReference: WorkReference? = nil,
        workTitle: String? = nil,
        circleName: String? = nil
    ) {
        if let siblings { self.siblings = siblings }
        if let currentIndex { self.currentIndex = currentIndex }
        if let workReference { self.workReference = workReference }
        if let workTitle { self.workTitle = workTitle }
        if let circleName { self.circleName = circleName }
        if let queue {
            let resolvedSiblings = siblings ?? self.siblings
            let resolvedRef = workReference ?? self.workReference
            let resolvedTitle = workTitle ?? self.workTitle
            let resolvedCircle = circleName ?? self.circleName
            queueItems = queue.map { track in
                PlaybackQueueItem(
                    track: track,
                    siblings: resolvedSiblings,
                    workReference: resolvedRef,
                    workTitle: resolvedTitle,
                    circleName: resolvedCircle,
                    coverURL: coverURL
                )
            }
        }
    }
    #endif
}

extension WorkAudioPlayer {
    func applyRestoredPlayback(
        context: (queue: [TrackNode], siblings: [TrackNode], index: Int),
        work: WorkPresentation,
        coverURL: URL?,
        onlineWorkID: Int? = nil,
        resumePosition: TimeInterval
    ) {
        let resolvedOnlineID = onlineWorkID ?? work.reference.onlineID
        queueItems = context.queue.map { track in
            PlaybackQueueItem(
                track: track,
                siblings: context.siblings,
                workReference: work.reference,
                workTitle: work.title,
                circleName: work.circle ?? "",
                coverURL: coverURL,
                onlineWorkID: resolvedOnlineID
            )
        }
        siblings = context.siblings
        currentIndex = context.index
        workReference = work.reference
        workTitle = work.title
        circleName = work.circle ?? ""
        self.coverURL = coverURL
        loadCurrent(siblings: context.siblings, autoPlay: false, resumePosition: resumePosition)
    }

    func clearCurrentPlaybackState() {
        pauseCurrent(reason: "clearPlayback")
        setSleepTimer(.off)
        loadTask?.cancel()
        durationLoadTask?.cancel()
        removeItemObservers()
        send(.replace(autoPlay: false))
        player.replaceCurrentItem(with: nil)
        queueItems = []
        siblings = []
        currentIndex = 0
        workReference = nil
        workTitle = ""
        circleName = ""
        coverURL = nil
        position = 0
        duration = 0
        subtitles = []
        currentSubtitleIndex = nil
        availableSubtitleSources = []
        activeSubtitleSource = .original
        activeSubtitlePreview = nil
        activeSubtitleHeader = nil
        subtitleLoadGeneration &+= 1
        subtitleRevision &+= 1
        resetNarrationSkipState()
        subtitleController.reset()
        playbackError = nil
        clearNowPlayingState()
    }

}
