import AVFoundation
import Foundation
import Speech
import Testing
@testable import Wisimi
import WisimiCore

struct AudioTranscriptionEngineTests {
    @Test func failedReadAfterDecodedFramesThrowsInsteadOfEndingSequence() async throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true))
        let asset = AVURLAsset(url: TestFixtures.silenceMP3URL)
        let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let reader = try FailingReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: AppleSpeechTranscriber.pcmOutputSettings(for: format))
        reader.add(output)
        try reader.start()
        let sequence = PCMAnalyzerInputSequence(box: PCMReaderBox(reader: reader, output: output), format: format)
        var iterator = sequence.makeAsyncIterator()
        let first = try #require(try await iterator.next())
        #expect(first.bufferDuration.seconds > 0)

        await #expect(throws: AISubtitleError.audioExtractionFailed) {
            while try await iterator.next() != nil {}
        }
    }

    @Test func cancelledWindowThrowsCancellationWithoutReportingProgress() async throws {
        let window = try #require(AcousticChunker.planWindows(vadSegments: [], totalDuration: 1).first)
        let task = Task {
            let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true))
            withUnsafeCurrentTask { $0?.cancel() }
            return try await AppleSpeechTranscriber().transcribeWindow(
                audioURL: TestFixtures.silenceMP3URL,
                window: window,
                windowIndex: 0,
                totalWindows: 1,
                locale: Locale(identifier: "en_US"),
                targetFormat: format,
                onProgress: { _ in Issue.record("Cancelled transcription emitted progress") }
            )
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}

private nonisolated final class FailingReader: AVAssetReader {
    override var status: AVAssetReader.Status {
        super.status == .completed ? .failed : super.status
    }
}
