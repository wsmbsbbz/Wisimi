import AVFoundation
import Foundation
import Testing
import os
@testable import WisimiCore

struct AcousticChunkerTests {
    @Test func alreadyCancelledEncodingThrowsCancellationWithoutProgress() async throws {
        let url = try makeWAV()
        defer { try? FileManager.default.removeItem(at: url) }
        let window = try #require(AcousticChunker.planWindows(vadSegments: [], totalDuration: 10).first)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await AcousticChunker.encodeM4AChunk(from: url, window: window, totalCount: 1) { _ in
                Issue.record("Cancelled encoding emitted progress")
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func cancellationDuringEncodingStopsProgressAndThrowsCancellation() async throws {
        let url = try makeWAV()
        defer { try? FileManager.default.removeItem(at: url) }
        let window = try #require(AcousticChunker.planWindows(vadSegments: [], totalDuration: 10).first)
        let encoding = OSAllocatedUnfairLock<Task<EncodedAudioChunk, Error>?>(initialState: nil)
        let task = encoding.withLock { handle in
            let task = Task {
                try await AcousticChunker.encodeM4AChunk(from: url, window: window, totalCount: 1) { _ in
                    let current = encoding.withLock { $0 }
                    #expect(current?.isCancelled == false)
                    current?.cancel()
                }
            }
            handle = task
            return task
        }

        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(task.isCancelled)
    }

    @Test func failedReadAfterEncodingStartsRejectsPartialChunk() async throws {
        let url = try makeWAV()
        defer { try? FileManager.default.removeItem(at: url) }
        let window = PlannedAudioWindow(index: 0, startOffset: 0, duration: 120, overlapLeadSeconds: 0, speechIntervals: [])
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        let truncated = OSAllocatedUnfairLock(initialState: false)

        await #expect(throws: AISubtitleError.audioExtractionFailed) {
            try await AcousticChunker.encodeM4AChunk(from: url, window: window, totalCount: 1) { _ in
                truncated.withLock { didTruncate in
                    guard !didTruncate else { return }
                    didTruncate = (try? file.truncate(atOffset: 0)) != nil
                }
            }
        }
        #expect(truncated.withLock { $0 })
    }

    private func makeWAV() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
        buffer.frameLength = buffer.frameCapacity
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        for _ in 0..<120 { try file.write(from: buffer) }
        return url
    }
}
