import AVFoundation
import Combine
import Foundation
import Observation
import WisimiCore
#if os(iOS)
import MediaPlayer
import UIKit
#endif

@Observable
@MainActor
final class WorkAudioPlayer {
    private(set) var queue: [TrackNode] = []
    private(set) var currentIndex = 0
    private(set) var workReference: WorkReference?
    private(set) var workTitle = ""
    private(set) var circleName = ""
    private(set) var coverURL: URL?
    private(set) var position: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private(set) var playbackState: PlaybackState = .paused
    private(set) var playbackError: String?
    private(set) var sleepTimer: SleepTimer = .off
    private(set) var subtitles: [SubtitleLine] = []
    private(set) var currentSubtitleIndex: Int?
    private(set) var subtitleDisplayMode: SubtitleDisplayMode
    private(set) var activeSubtitleSource: SubtitleSourceKind = .original
    private(set) var availableSubtitleSources: [SubtitleSourceKind] = []
    private(set) var narrationState: NarrationState = .off
    private(set) var isNarrationEnabled: Bool

    @ObservationIgnored let narrationSettings: AINarrationSettings
    @ObservationIgnored let source: WorkSource
    @ObservationIgnored let subtitleController: SubtitleTrackController
    @ObservationIgnored let snapshotStore: PlaybackSnapshotStore
    @ObservationIgnored let synthesis: TTSCoordinator
    @ObservationIgnored let player = AVPlayer()
    @ObservationIgnored let narrationPlayer = AVPlayer()

    @ObservationIgnored var siblings: [TrackNode] = []
    @ObservationIgnored var sleepTimerTask: Task<Void, Never>?
    @ObservationIgnored var timeObserver: Any?
    @ObservationIgnored var endObserver: NSObjectProtocol?
    @ObservationIgnored var failureObserver: NSObjectProtocol?
    @ObservationIgnored var itemStatusCancellable: AnyCancellable?
    @ObservationIgnored var interruptionObserver: NSObjectProtocol?
    @ObservationIgnored var resumptionObserver: NSObjectProtocol?
    @ObservationIgnored var routeChangeObserver: NSObjectProtocol?
    @ObservationIgnored var playerStatusCancellable: AnyCancellable?
    @ObservationIgnored var narrationSettingsObserverID: UUID?
    @ObservationIgnored var loadTask: Task<Void, Never>?
    @ObservationIgnored var durationLoadTask: Task<Void, Never>?
    @ObservationIgnored var narrationTask: Task<Void, Never>?
    @ObservationIgnored var narrationCutoffTask: Task<Void, Never>?
    @ObservationIgnored var prefetchTasks: [SubtitleLine.ID: Task<Void, Never>] = [:]
    @ObservationIgnored var failedPrefetchIDs: Set<SubtitleLine.ID> = []
    @ObservationIgnored var prefetchGeneration: UInt64 = 0
    @ObservationIgnored var artworkTask: Task<Void, Never>?
    @ObservationIgnored var nowPlayingArtworkURL: URL?
    @ObservationIgnored var wasPlayingBeforeInterruption = false
    @ObservationIgnored var isActivatingAudioSession = false
    @ObservationIgnored var lastSavedPosition: TimeInterval = -1
    @ObservationIgnored var lastNarrationID: String?
    @ObservationIgnored var lastNarrationWindow: Range<TimeInterval>?
    @ObservationIgnored var activeSeekID: UInt64 = 0
    @ObservationIgnored var isSeekingPlayer = false

    static let subtitleEndGraceSeconds: TimeInterval = PlayerTimelineIndex.subtitleEndGraceSeconds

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
        synthesis: TTSCoordinator = TTSCoordinator()
    ) {
        self.source = source
        self.narrationSettings = narrationSettings
        self.isNarrationEnabled = narrationSettings.isEnabled
        let controller = SubtitleTrackController(source: source, storage: subtitleStorage)
        self.subtitleController = controller
        self.snapshotStore = snapshotStore
        self.synthesis = synthesis
        self.subtitleDisplayMode = controller.displayMode
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        configureAudioSession()
        configureRemoteCommands()
        observeAudioSession()
        narrationPlayer.volume = Float(narrationSettings.volume)
        narrationState = narrationSettings.isEnabled ? .enabled : .off
        observePlayerAndSettings()
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated { self.syncProgress() }
        }
        Task { await restorePlayback() }
    }

    isolated deinit {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        if let narrationSettingsObserverID {
            narrationSettings.removeChangeObserver(narrationSettingsObserverID)
        }
        for observer in [endObserver, failureObserver, interruptionObserver, resumptionObserver, routeChangeObserver].compactMap({ $0 }) {
            NotificationCenter.default.removeObserver(observer)
        }
        sleepTimerTask?.cancel()
        loadTask?.cancel()
        durationLoadTask?.cancel()
        narrationTask?.cancel()
        narrationCutoffTask?.cancel()
        artworkTask?.cancel()
        cancelPrefetchTasks()
    }

    var videoPlayer: AVPlayer { player }

    var currentTrack: TrackNode? {
        queue.indices.contains(currentIndex) ? queue[currentIndex] : nil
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

    func play(queue: [TrackNode], start track: TrackNode, siblings: [TrackNode], work: WorkPresentation) {
        guard let index = queue.firstIndex(where: { $0.id == track.id }), queue[index].playbackURL != nil else { return }
        if sleepTimer == .endOfTrack { setSleepTimer(.off) }
        self.queue = queue
        self.siblings = siblings
        currentIndex = index
        workReference = work.reference
        workTitle = work.title
        circleName = work.circle ?? ""
        coverURL = work.coverURL
        resetOpenRouterSession()
        loadCurrent(siblings: siblings, autoPlay: true)
    }

    func removeLocalWorkFromPlayback(_ id: UUID, trackID: String? = nil) {
        if workReference == .local(id) {
            if let trackID, let currentID = currentTrack?.id, currentID != trackID,
               let updatedQueue = Optional(queue.filter { $0.id != trackID }), !updatedQueue.isEmpty,
               let newIndex = updatedQueue.firstIndex(where: { $0.id == currentID }) {
                queue = updatedQueue
                siblings.removeAll { $0.id == trackID }
                currentIndex = newIndex
            } else {
                clearCurrentPlaybackState()
            }
        }
        snapshotStore.clearIfMatchesLocalWork(id, trackID: trackID)
    }

    func togglePlayback() {
        if playbackState.wantsPlayback {
            pauseCurrent()
        } else {
            playCurrent()
        }
    }

    func previous() {
        guard !queue.isEmpty else { return }
        if sleepTimer == .endOfTrack { setSleepTimer(.off) }
        currentIndex = max(currentIndex - 1, 0)
        loadCurrent(siblings: siblings, autoPlay: true)
    }

    func next() {
        if sleepTimer == .endOfTrack { setSleepTimer(.off) }
        guard currentIndex + 1 < queue.count else {
            pauseCurrent()
            return
        }
        currentIndex += 1
        loadCurrent(siblings: siblings, autoPlay: true)
    }

    func retryPlayback() {
        loadCurrent(siblings: siblings, autoPlay: true, resumePosition: position)
    }

    func setSleepTimer(_ timer: SleepTimer) {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sleepTimer = timer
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
            self.pauseCurrent()
        }
    }

    @discardableResult
    func stopIfSleepTimerExpired() -> Bool {
        guard sleepTimer.hasExpired() else { return false }
        setSleepTimer(.off)
        pauseCurrent()
        return true
    }

    func selectSubtitleSource(_ kind: SubtitleSourceKind) {
        let updated = subtitleController.selectSource(kind)
        guard activeSubtitleSource != subtitleController.activeSource || subtitles != updated else { return }
        activeSubtitleSource = subtitleController.activeSource
        applyLoadedSubtitles(updated)
    }

    func setSubtitleDisplayMode(_ mode: SubtitleDisplayMode) {
        guard subtitleDisplayMode != mode else { return }
        subtitleController.setDisplayMode(mode)
        subtitleDisplayMode = mode
    }

    func cycleSubtitleDisplayMode() {
        setSubtitleDisplayMode(subtitleDisplayMode.next)
    }

    func reloadSubtitlesIfNeeded(localWorkID: UUID, trackID: String) {
        guard workReference == .local(localWorkID), let track = currentTrack, track.id == trackID else { return }
        let currentSiblings = siblings
        loadTask?.cancel()
        loadTask = Task {
            let lines = await subtitleController.load(track: track, siblings: currentSiblings, localWorkID: localWorkID)
            guard !Task.isCancelled,
                  self.workReference == .local(localWorkID),
                  self.currentTrack?.id == trackID else { return }
            self.availableSubtitleSources = self.subtitleController.availableSources
            self.activeSubtitleSource = self.subtitleController.activeSource
            self.applyLoadedSubtitles(lines)
        }
    }

    func applyLoadedSubtitles(_ lines: [SubtitleLine]) {
        subtitles = lines
        updateSubtitle()
        stopNarration(clearLast: true)
        cancelPrefetchTasks()
        synthesis.reset()
        syncNarration()
        prefetchUpcomingNarration()
    }

    func updatePlaybackProgress(position: TimeInterval? = nil, duration: TimeInterval? = nil, state: PlaybackState? = nil) {
        if let position { self.position = position }
        if let duration { self.duration = duration }
        if let state { self.playbackState = state }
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

    func setSubtitleState(lines: [SubtitleLine], sources: [SubtitleSourceKind], active: SubtitleSourceKind) {
        subtitles = lines
        availableSubtitleSources = sources
        activeSubtitleSource = active
    }

    func setDebugMetadata(
        queue: [TrackNode]? = nil,
        siblings: [TrackNode]? = nil,
        currentIndex: Int? = nil,
        workReference: WorkReference? = nil,
        workTitle: String? = nil,
        circleName: String? = nil
    ) {
        if let queue { self.queue = queue }
        if let siblings { self.siblings = siblings }
        if let currentIndex { self.currentIndex = currentIndex }
        if let workReference { self.workReference = workReference }
        if let workTitle { self.workTitle = workTitle }
        if let circleName { self.circleName = circleName }
    }

    func applyRestoredPlayback(
        context: (queue: [TrackNode], siblings: [TrackNode], index: Int),
        work: WorkPresentation,
        coverURL: URL?,
        resumePosition: TimeInterval
    ) {
        queue = context.queue
        siblings = context.siblings
        currentIndex = context.index
        workReference = work.reference
        workTitle = work.title
        circleName = work.circle ?? ""
        self.coverURL = coverURL
        loadCurrent(siblings: context.siblings, autoPlay: false, resumePosition: resumePosition)
    }

    private func clearCurrentPlaybackState() {
        pauseCurrent()
        setSleepTimer(.off)
        loadTask?.cancel()
        durationLoadTask?.cancel()
        player.replaceCurrentItem(with: nil)
        queue = []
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
        subtitleController.reset()
        playbackError = nil
        clearNowPlayingState()
    }

    private func observePlayerAndSettings() {
        playerStatusCancellable = player.publisher(for: \.timeControlStatus)
            .sink { [weak self] _ in
                guard let self else { return }
                Task { @MainActor in self.syncProgress() }
            }
        narrationSettingsObserverID = narrationSettings.addChangeObserver { [weak self] change in
            guard let self else { return }
            switch change {
            case .volume(let volume):
                self.narrationPlayer.volume = Float(volume)
            case .isEnabled(let isEnabled):
                self.isNarrationEnabled = isEnabled
                if isEnabled {
                    self.narrationState = .enabled
                    self.syncNarration()
                    self.prefetchUpcomingNarration()
                } else {
                    self.stopNarration(clearLast: true)
                    self.cancelPrefetchTasks()
                    self.synthesis.reset()
                    self.narrationState = .off
                }
            case .configuration:
                self.reloadNarrationConfiguration()
            case .credential:
                self.resetOpenRouterSession()
                self.reloadNarrationConfiguration()
            }
        }
    }
}
