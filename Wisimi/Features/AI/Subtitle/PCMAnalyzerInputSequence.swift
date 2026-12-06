import AVFoundation
import CoreMedia
import Foundation
import Speech
import WisimiCore

nonisolated struct PCMAnalyzerInputSequence: AsyncSequence, Sendable {
    typealias Element = AnalyzerInput

    private let box: PCMReaderBox
    private let format: AVAudioFormat

    init(box: PCMReaderBox, format: AVAudioFormat) {
        self.box = box
        self.format = format
    }

    func resolvedStartOffset(fallback: TimeInterval) -> TimeInterval {
        box.resolvedStartOffset(fallback: fallback)
    }

    func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(box: box, format: format)
    }

    struct AsyncIterator: AsyncIteratorProtocol {
        private let box: PCMReaderBox
        private let format: AVAudioFormat
        private var decodedFrames = 0
        private var isFinished = false

        init(box: PCMReaderBox, format: AVAudioFormat) {
            self.box = box
            self.format = format
        }

        mutating func next() async throws -> AnalyzerInput? {
            guard !isFinished else { return nil }
            while true {
                if Task.isCancelled {
                    isFinished = true
                    box.reader.cancelReading()
                    throw CancellationError()
                }
                guard let sampleBuffer = box.output.copyNextSampleBuffer() else {
                    isFinished = true
                    if decodedFrames == 0 && box.reader.status == .failed {
                        throw AISubtitleError.audioExtractionFailed
                    }
                    return nil
                }
                let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
                guard numSamples > 0,
                      let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(numSamples)) else {
                    continue
                }
                pcmBuffer.frameLength = AVAudioFrameCount(numSamples)
                let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
                    sampleBuffer,
                    at: 0,
                    frameCount: Int32(numSamples),
                    into: pcmBuffer.mutableAudioBufferList
                )
                guard status == noErr else { continue }
                decodedFrames += numSamples
                let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                let relative = box.relativeTimestamp(from: timestamp)
                return AnalyzerInput(buffer: pcmBuffer, bufferStartTime: relative)
            }
        }
    }
}
