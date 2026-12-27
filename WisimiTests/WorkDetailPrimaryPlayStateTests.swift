import Foundation
import Testing
@testable import Wisimi
import WisimiCore

@Suite("WorkDetailPrimaryPlayState")
struct WorkDetailPrimaryPlayStateTests {
    private static func makeNode(
        type: String = "audio",
        title: String,
        hash: String? = nil,
        duration: Double? = 180,
        children: [TrackNode]? = nil,
        streamURL: String? = "https://example.com/audio.mp3",
        downloadURL: String? = nil
    ) -> TrackNode {
        TrackNode(
            type: type,
            title: title,
            hash: hash,
            duration: duration,
            children: children,
            mediaStreamUrl: streamURL,
            mediaDownloadUrl: downloadURL,
            size: nil
        )
    }

    private static func makeFolder(title: String, children: [TrackNode]) -> TrackNode {
        TrackNode(
            type: "folder",
            title: title,
            hash: "folder-\(title)",
            duration: nil,
            children: children,
            mediaStreamUrl: nil,
            mediaDownloadUrl: nil,
            size: nil
        )
    }

    private static func makeProgress(
        trackID: String = "t-2",
        trackTitle: String = "02_耳语催眠.mp3",
        position: TimeInterval = 862,
        duration: TimeInterval? = 2100
    ) -> WorkPlaybackProgress {
        WorkPlaybackProgress(
            workKey: "online:1001",
            onlineWorkID: 1001,
            localWorkID: nil,
            trackID: trackID,
            trackTitle: trackTitle,
            position: position,
            duration: duration
        )
    }

    @Test("Resolves active state for playing and paused playback with position formatting edge cases")
    func activeStateResolutionAndPositionEdgeCases() {
        let playing = WorkDetailPrimaryPlayState.resolve(
            isActiveWork: true,
            isPlaying: true,
            activePosition: 862,
            resumeProgress: Self.makeProgress(),
            hasPlayableTracks: false
        )
        #expect(playing == .active(isPlaying: true, positionText: "14:22"))
        #expect(playing.title == "暂停播放")
        #expect(playing.symbolName == "pause.fill")
        #expect(playing.timestampText == "14:22")
        #expect(playing.isEnabled)
        #expect(!playing.canClearResume)
        #expect(playing.accessibilityLabel == "暂停播放，14:22")

        let pausedLong = WorkDetailPrimaryPlayState.resolve(
            isActiveWork: true,
            isPlaying: false,
            activePosition: 3725,
            resumeProgress: nil,
            hasPlayableTracks: true
        )
        #expect(pausedLong == .active(isPlaying: false, positionText: "1:02:05"))
        #expect(pausedLong.title == "继续播放")
        #expect(pausedLong.symbolName == "play.fill")
        #expect(pausedLong.timestampText == "1:02:05")
        #expect(pausedLong.isEnabled)
        #expect(!pausedLong.canClearResume)
        #expect(pausedLong.accessibilityLabel == "继续播放，1:02:05")

        let atZero = WorkDetailPrimaryPlayState.resolve(
            isActiveWork: true,
            isPlaying: true,
            activePosition: 0,
            resumeProgress: nil,
            hasPlayableTracks: true
        )
        #expect(atZero == .active(isPlaying: true, positionText: nil))
        #expect(atZero.timestampText == nil)
        #expect(atZero.accessibilityLabel == "暂停播放")

        let subSecond = WorkDetailPrimaryPlayState.resolve(
            isActiveWork: true,
            isPlaying: true,
            activePosition: 0.5,
            resumeProgress: nil,
            hasPlayableTracks: true
        )
        #expect(subSecond == .active(isPlaying: true, positionText: "00:00"))
        #expect(subSecond.timestampText == "00:00")

        for invalidPosition in [-10.0, TimeInterval.nan, TimeInterval.infinity, -TimeInterval.infinity] {
            let state = WorkDetailPrimaryPlayState.resolve(
                isActiveWork: true,
                isPlaying: false,
                activePosition: invalidPosition,
                resumeProgress: nil,
                hasPlayableTracks: true
            )
            #expect(state == .active(isPlaying: false, positionText: nil))
            #expect(state.timestampText == nil)
            #expect(state.accessibilityLabel == "继续播放")
        }
    }

    @Test("Resolves resume state with formatted position, summary accessibility label, and clear permission")
    func resumeStateFormatting() {
        let withRemaining = Self.makeProgress(
            trackTitle: "02_耳语催眠.mp3",
            position: 862,
            duration: 2100
        )
        let state = WorkDetailPrimaryPlayState.resolve(
            isActiveWork: false,
            isPlaying: true,
            activePosition: 99,
            resumeProgress: withRemaining,
            hasPlayableTracks: true
        )
        #expect(state == .resume(withRemaining))
        #expect(state.title == "继续播放")
        #expect(state.symbolName == "play.fill")
        #expect(state.timestampText == "14:22")
        #expect(state.isEnabled)
        #expect(state.canClearResume)
        #expect(state.accessibilityLabel == "继续播放 02_耳语催眠.mp3，14:22 · 剩 21 分钟")

        let withoutDuration = Self.makeProgress(
            trackTitle: "01_序章.mp3",
            position: 3725,
            duration: nil
        )
        let noDurationState = WorkDetailPrimaryPlayState.resolve(
            isActiveWork: false,
            isPlaying: false,
            activePosition: 0,
            resumeProgress: withoutDuration,
            hasPlayableTracks: false
        )
        #expect(noDurationState == .resume(withoutDuration))
        #expect(noDurationState.timestampText == "1:02:05")
        #expect(noDurationState.accessibilityLabel == "继续播放 01_序章.mp3，1:02:05")
    }

    @Test("Resolves playFromStart enabled when playable tracks exist and disabled otherwise")
    func playFromStartState() {
        let enabled = WorkDetailPrimaryPlayState.resolve(
            isActiveWork: false,
            isPlaying: false,
            activePosition: 120,
            resumeProgress: nil,
            hasPlayableTracks: true
        )
        #expect(enabled == .playFromStart(hasPlayableTracks: true))
        #expect(enabled.title == "播放")
        #expect(enabled.symbolName == "play.fill")
        #expect(enabled.timestampText == nil)
        #expect(enabled.isEnabled)
        #expect(!enabled.canClearResume)
        #expect(enabled.accessibilityLabel == "播放")

        let disabled = WorkDetailPrimaryPlayState.resolve(
            isActiveWork: false,
            isPlaying: false,
            activePosition: 0,
            resumeProgress: nil,
            hasPlayableTracks: false
        )
        #expect(disabled == .playFromStart(hasPlayableTracks: false))
        #expect(disabled.title == "播放")
        #expect(disabled.symbolName == "play.fill")
        #expect(disabled.timestampText == nil)
        #expect(!disabled.isEnabled)
        #expect(!disabled.canClearResume)
        #expect(disabled.accessibilityLabel == "播放")
    }

    @Test("Resolves initial play target preferring current folder playable tracks with siblings")
    func playTargetPrefersCurrentItems() throws {
        let rootTrack = Self.makeNode(title: "00_root.mp3", hash: "r0")
        let disc2Track1 = Self.makeNode(title: "01_cd2.mp3", hash: "d2-1")
        let disc2Sub = Self.makeNode(type: "text", title: "01_cd2.vtt", hash: "d2-sub", streamURL: "https://example.com/01.vtt")
        let disc2Track2 = Self.makeNode(title: "02_cd2.mp3", hash: "d2-2")
        let disc2Items = [disc2Sub, disc2Track1, disc2Track2]
        let tracks = [rootTrack, Self.makeFolder(title: "CD2", children: disc2Items)]

        let target = try #require(WorkDetailPlayTarget.resolve(currentItems: disc2Items, tracks: tracks))
        #expect(target.start.id == "d2-1")
        #expect(target.queue.map(\.id) == ["d2-1", "d2-2"])
        #expect(target.siblings.map(\.id) == ["d2-sub", "d2-1", "d2-2"])
    }

    @Test("Resolves nested folders in current directory or falls back to root track tree")
    func playTargetResolvesNestedFoldersAndFallback() throws {
        let image = Self.makeNode(type: "image", title: "cover.jpg", hash: "img-1", streamURL: "https://example.com/cover.jpg")
        let note = Self.makeNode(type: "text", title: "readme.txt", hash: "txt-1", streamURL: "https://example.com/readme.txt")
        let nestedSub = Self.makeNode(type: "text", title: "01.lrc", hash: "sub-1", streamURL: "https://example.com/01.lrc")
        let nestedAudio1 = Self.makeNode(title: "01.mp3", hash: "a-1")
        let nestedVideo = Self.makeNode(type: "video", title: "02.mp4", hash: "v-2", streamURL: "https://example.com/02.mp4")
        let unplayableAudio = Self.makeNode(title: "broken.mp3", hash: "broken", streamURL: nil, downloadURL: nil)

        let mp3Folder = Self.makeFolder(title: "MP3", children: [unplayableAudio, nestedSub, nestedAudio1, nestedVideo])
        let discFolder = Self.makeFolder(title: "Disc1", children: [mp3Folder])
        let bonusFolder = Self.makeFolder(title: "Images", children: [image, note])
        let tracks = [bonusFolder, discFolder]

        // At root (currentItems == tracks), finds first deeply nested playable folder
        let fromRoot = try #require(WorkDetailPlayTarget.resolve(currentItems: tracks, tracks: tracks))
        #expect(fromRoot.start.id == "a-1")
        #expect(fromRoot.queue.map(\.id) == ["a-1", "v-2"])
        #expect(fromRoot.siblings.map(\.id) == ["broken", "sub-1", "a-1", "v-2"])

        // When user navigated into an Images-only folder, falls back to tracks root tree
        let fromImages = try #require(WorkDetailPlayTarget.resolve(currentItems: [image, note], tracks: tracks))
        #expect(fromImages.start.id == "a-1")
        #expect(fromImages.queue.map(\.id) == ["a-1", "v-2"])

        // When user navigated into Disc2 which has its own nested WAV folder, prefers Disc2 over Disc1
        let wavTrack = Self.makeNode(title: "01.wav", hash: "wav-1", downloadURL: "https://example.com/01.wav")
        let wavFolder = Self.makeFolder(title: "WAV", children: [wavTrack])
        let disc2 = Self.makeFolder(title: "Disc2", children: [wavFolder])
        let multiDiscTracks = [discFolder, disc2]
        let fromDisc2 = try #require(WorkDetailPlayTarget.resolve(currentItems: [wavFolder], tracks: multiDiscTracks))
        #expect(fromDisc2.start.id == "wav-1")
        #expect(fromDisc2.queue.map(\.id) == ["wav-1"])
        #expect(fromDisc2.siblings.map(\.id) == ["wav-1"])
    }

    @Test("Returns nil play target when no playable tracks with valid URLs exist")
    func playTargetNilWhenUnplayable() {
        let image = Self.makeNode(type: "image", title: "cover.png", hash: "img", streamURL: "https://example.com/cover.png")
        let brokenAudio = Self.makeNode(title: "missing.mp3", hash: "miss", streamURL: nil, downloadURL: nil)
        let emptyFolder = Self.makeFolder(title: "Empty", children: [])
        let nonPlayableTree = [emptyFolder, Self.makeFolder(title: "Misc", children: [image, brokenAudio])]

        #expect(WorkDetailPlayTarget.resolve(currentItems: [], tracks: []) == nil)
        #expect(WorkDetailPlayTarget.resolve(currentItems: nonPlayableTree, tracks: nonPlayableTree) == nil)
    }
}
