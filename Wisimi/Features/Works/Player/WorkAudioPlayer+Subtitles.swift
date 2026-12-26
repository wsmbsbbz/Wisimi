import AVFoundation
import Foundation
import WisimiCore

extension WorkAudioPlayer {
    var isDisplayingActivePreview: Bool {
        activeSubtitleSource == .aiGenerated
            && activeSubtitlePreview.map { !$0.lines.isEmpty } == true
    }

    func loadSubtitlesForCurrentTrack(
        track: TrackNode,
        siblings: [TrackNode],
        localWorkID: UUID?,
        expectedGeneration: UInt64
    ) async {
        let lines = await subtitleController.load(track: track, siblings: siblings, localWorkID: localWorkID)
        guard !Task.isCancelled,
              subtitleLoadGeneration == expectedGeneration,
              currentTrack?.id == track.id else { return }
        setSubtitleState(
            lines: lines,
            sources: subtitleController.availableSources,
            active: subtitleController.activeSource,
            preview: subtitleController.previewSnapshot,
            header: subtitleController.activeHeader
        )
        updateSubtitle()
        await loadCachedNarrationSkipIfAvailable()
        guard !Task.isCancelled,
              subtitleLoadGeneration == expectedGeneration,
              currentTrack?.id == track.id else { return }
        syncNarration()
        prefetchUpcomingNarration()
    }

    func selectSubtitleSource(_ kind: SubtitleSourceKind) {
        let updated = subtitleController.selectSource(kind)
        guard activeSubtitleSource != subtitleController.activeSource || subtitles != updated else { return }
        setSubtitleState(
            lines: updated,
            sources: subtitleController.availableSources,
            active: subtitleController.activeSource,
            preview: subtitleController.previewSnapshot,
            header: subtitleController.activeHeader
        )
        updateSubtitle()
        resetNarrationSkipState()
        stopNarration(clearLast: true)
        cancelPrefetchTasks()
        synthesis.reset()
        syncNarration()
        prefetchUpcomingNarration()
    }

    func setSubtitleDisplayMode(_ mode: SubtitleDisplayMode) {
        guard subtitleDisplayMode != mode else { return }
        subtitleController.setDisplayMode(mode)
        setSubtitleDisplayModeValue(mode)
    }

    func cycleSubtitleDisplayMode() {
        setSubtitleDisplayMode(subtitleDisplayMode.next)
    }

    func handleSubtitleEvent(_ event: AISubtitleUpdateEvent) {
        switch event {
        case .incremental(let snapshot):
            guard matchesCurrentTrack(
                localWorkID: snapshot.localWorkID,
                trackID: snapshot.trackID,
                trackKey: snapshot.trackKey,
                trackTitle: snapshot.trackTitle,
                mediaURLString: snapshot.mediaURLString
            ) else { return }
            let result = subtitleController.applyIncrementalPreview(snapshot)
            guard result.applied else { return }
            applyIncrementalSubtitles(result.lines, sourceChanged: result.sourceChanged)

        case .finalized(let localWorkID, let trackID, let trackKey, let trackTitle, let mediaURLString):
            guard matchesCurrentTrack(
                localWorkID: localWorkID,
                trackID: trackID,
                trackKey: trackKey,
                trackTitle: trackTitle,
                mediaURLString: mediaURLString
            ) else { return }
            reloadSubtitlesSmoothly(localWorkID: localWorkID)

        case .reverted(let localWorkID, let trackID, let trackKey, let trackTitle, let mediaURLString):
            guard matchesCurrentTrack(
                localWorkID: localWorkID,
                trackID: trackID,
                trackKey: trackKey,
                trackTitle: trackTitle,
                mediaURLString: mediaURLString
            ) else { return }
            if subtitleController.previewSnapshot != nil {
                let result = subtitleController.clearIncrementalPreview()
                applyIncrementalSubtitles(result.lines, sourceChanged: result.sourceChanged)
            }
            reloadSubtitlesSmoothly(localWorkID: localWorkID)
        }
    }

    private func matchesCurrentTrack(
        localWorkID: UUID,
        trackID: String,
        trackKey: String?,
        trackTitle: String?,
        mediaURLString: String?
    ) -> Bool {
        guard workReference == .local(localWorkID), let track = currentTrack else { return false }
        if track.id == trackID { return true }
        if let trackKey, AISubtitleKey.trackKey(for: track) == trackKey { return true }
        let matchedSiblings = siblings.matchingSubtitles(for: track)
        if matchedSiblings.bundled?.id == trackID || matchedSiblings.preferredAI?.id == trackID {
            return true
        }
        let candidateURL = mediaURLString.flatMap(URL.init(string:))
        if let trackTitle, AISubtitleTrackMatcher.matches(
            subtitleTitle: trackTitle,
            subtitleURL: candidateURL,
            audioTitle: track.title,
            audioURL: track.playbackURL
        ) {
            return true
        }
        return AISubtitleTrackMatcher.matches(
            subtitleTitle: (trackID as NSString).lastPathComponent,
            subtitleURL: candidateURL,
            audioTitle: track.title,
            audioURL: track.playbackURL
        )
    }

    private func reloadSubtitlesSmoothly(localWorkID: UUID) {
        guard let track = currentTrack else { return }
        let currentTrackID = track.id
        let currentSiblings = siblings
        subtitleLoadGeneration &+= 1
        let expectedGeneration = subtitleLoadGeneration
        loadTask?.cancel()
        loadTask = Task {
            let reloaded = await subtitleController.reloadCompletedDiskSubtitles(
                track: track,
                siblings: currentSiblings,
                localWorkID: localWorkID
            )
            guard let reloaded,
                  !Task.isCancelled,
                  self.subtitleLoadGeneration == expectedGeneration,
                  self.workReference == .local(localWorkID),
                  self.currentTrack?.id == currentTrackID else { return }
            self.applyIncrementalSubtitles(reloaded.lines, sourceChanged: reloaded.sourceChanged)
        }
    }

    func applyIncrementalSubtitles(_ lines: [SubtitleLine], sourceChanged: Bool) {
        let hadSubtitles = !subtitles.isEmpty
        let wasDisplayingPreview = isDisplayingActivePreview
        let previousLines = subtitles
        let previousNarrationID = lastNarrationID
        let previousWindow = lastNarrationWindow

        setSubtitleState(
            lines: lines,
            sources: subtitleController.availableSources,
            active: subtitleController.activeSource,
            preview: subtitleController.previewSnapshot,
            header: subtitleController.activeHeader
        )
        updateSubtitle()

        if sourceChanged || wasDisplayingPreview != isDisplayingActivePreview || previousLines != lines {
            resetNarrationSkipState()
        }

        if sourceChanged && hadSubtitles {
            stopNarration(clearLast: true)
            reconcilePrefetchTasks()
            syncNarration()
            prefetchUpcomingNarration()
            return
        }

        let currentLine = currentSubtitle
        let awaitingTranslation = currentLine.map(isSubtitleAwaitingTranslation) ?? false
        let newNarrationID = currentNarrationID()
        let newCutoff = currentSubtitleIndex.map { narrationCutoff(forSubtitleAt: $0) }
        let decision = NarrationContinuityPolicy.evaluate(
            previousNarrationID: previousNarrationID,
            previousWindow: previousWindow,
            position: position,
            newNarrationID: newNarrationID,
            newCutoff: newCutoff,
            isAwaitingTranslation: awaitingTranslation
        )

        switch decision {
        case .preserve(let updatedCutoff):
            if let currentLine, let activeID = previousNarrationID {
                let updatedWindow = currentLine.start ..< max(currentLine.start, updatedCutoff)
                if lastNarrationWindow != updatedWindow {
                    lastNarrationWindow = updatedWindow
                    if narrationPlayer.currentItem != nil {
                        scheduleNarrationCutoff(at: updatedCutoff, narrationID: activeID)
                    }
                }
            }
        case .deferUntranslated:
            if lastNarrationID == nil {
                setNarrationState(narrationSettings.isEnabled ? .enabled : .off)
            }
        case .resync:
            syncNarration()
        }

        reconcilePrefetchTasks()
        prefetchUpcomingNarration()
        if !isDisplayingActivePreview, playbackState == .playing {
            scheduleNarrationSkipIfNeeded()
        }
    }
}
