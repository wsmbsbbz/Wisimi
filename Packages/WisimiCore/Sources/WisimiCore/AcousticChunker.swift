import AVFoundation
import CoreMedia
import Foundation

public struct SpeechInterval: Codable, Equatable, Sendable {
    public let start: TimeInterval
    public let end: TimeInterval

    public init(start: TimeInterval, end: TimeInterval) {
        self.start = start
        self.end = end
    }
}

public struct PlannedAudioWindow: Equatable, Sendable {
    public let index: Int
    public let startOffset: TimeInterval
    public let duration: TimeInterval
    public let overlapLeadSeconds: TimeInterval
    public let speechIntervals: [SpeechInterval]

    public var endOffset: TimeInterval { startOffset + duration }

    public init(
        index: Int,
        startOffset: TimeInterval,
        duration: TimeInterval,
        overlapLeadSeconds: TimeInterval,
        speechIntervals: [SpeechInterval]
    ) {
        self.index = index
        self.startOffset = startOffset
        self.duration = duration
        self.overlapLeadSeconds = overlapLeadSeconds
        self.speechIntervals = speechIntervals
    }
}

public struct EncodedAudioChunk: Sendable {
    public let index: Int
    public let totalCount: Int
    public let startOffset: TimeInterval
    public let duration: TimeInterval
    public let overlapLeadSeconds: TimeInterval
    public let m4aData: Data
    public let speechIntervals: [SpeechInterval]

    public init(
        index: Int,
        totalCount: Int,
        startOffset: TimeInterval,
        duration: TimeInterval,
        overlapLeadSeconds: TimeInterval,
        m4aData: Data,
        speechIntervals: [SpeechInterval]
    ) {
        self.index = index
        self.totalCount = totalCount
        self.startOffset = startOffset
        self.duration = duration
        self.overlapLeadSeconds = overlapLeadSeconds
        self.m4aData = m4aData
        self.speechIntervals = speechIntervals
    }
}

public struct ScannedAudioPlan: Sendable {
    public let windows: [PlannedAudioWindow]
    public let totalDuration: TimeInterval
    public let vadSegments: [SpeechInterval]

    public init(windows: [PlannedAudioWindow], totalDuration: TimeInterval, vadSegments: [SpeechInterval]) {
        self.windows = windows
        self.totalDuration = totalDuration
        self.vadSegments = vadSegments
    }
}

public enum AcousticChunker {
    static let targetChunkSeconds: TimeInterval = 28.0
    static let minChunkSeconds: TimeInterval = 15.0
    static let maxChunkSeconds: TimeInterval = 38.0
    public static let overlapSeconds: TimeInterval = 2.5
    static let minSilenceValleySeconds: TimeInterval = 0.20

    public static func planWindows(
        vadSegments: [SpeechInterval],
        totalDuration: TimeInterval,
        targetSeconds: TimeInterval = 28.0,
        minWindowSeconds: TimeInterval = 15.0,
        maxWindowSeconds: TimeInterval = 38.0,
        overlapSeconds: TimeInterval = overlapSeconds
    ) -> [PlannedAudioWindow] {
        let clampedTotal = max(0, totalDuration)
        guard clampedTotal > 0 else { return [] }

        if clampedTotal <= maxWindowSeconds {
            return [
                PlannedAudioWindow(
                    index: 0,
                    startOffset: 0,
                    duration: clampedTotal,
                    overlapLeadSeconds: 0,
                    speechIntervals: clipSpeechIntervals(vadSegments, windowStart: 0, windowEnd: clampedTotal)
                )
            ]
        }

        var gaps: [(start: TimeInterval, end: TimeInterval)] = []
        var prevEnd: TimeInterval = 0
        for seg in vadSegments {
            if seg.start > prevEnd {
                gaps.append((prevEnd, seg.start))
            }
            prevEnd = max(prevEnd, seg.end)
        }
        if prevEnd < clampedTotal {
            gaps.append((prevEnd, clampedTotal))
        }

        var rawBoundaries: [(start: TimeInterval, end: TimeInterval, overlapLead: TimeInterval)] = []
        var cursor: TimeInterval = 0
        var nextOverlapLead: TimeInterval = 0

        while cursor < clampedTotal - 0.1 {
            let remaining = clampedTotal - cursor
            if remaining <= maxWindowSeconds {
                rawBoundaries.append((cursor, clampedTotal, nextOverlapLead))
                break
            }

            let searchLo = min(clampedTotal, cursor + minWindowSeconds)
            let searchHi = min(clampedTotal, cursor + maxWindowSeconds)

            var bestCut: TimeInterval?
            var bestScore = -Double.greatestFiniteMagnitude
            for gap in gaps {
                let mid = 0.5 * (gap.start + gap.end)
                let gapLength = gap.end - gap.start
                if mid >= searchLo, mid <= searchHi, gapLength >= minSilenceValleySeconds {
                    let distancePenalty = abs((mid - cursor) - targetSeconds) * 0.05
                    let score = gapLength - distancePenalty
                    if score > bestScore {
                        bestScore = score
                        bestCut = mid
                    }
                }
            }

            if let cut = bestCut {
                rawBoundaries.append((cursor, cut, nextOverlapLead))
                cursor = cut
                nextOverlapLead = 0
            } else {
                let cut = min(clampedTotal, cursor + targetSeconds)
                let halfOverlap = overlapSeconds * 0.5
                let chunkEnd = min(clampedTotal, cut + halfOverlap)
                let nextCursor = max(cursor + 5.0, cut - halfOverlap)
                let actualOverlap = max(0, chunkEnd - nextCursor)
                rawBoundaries.append((cursor, chunkEnd, nextOverlapLead))
                cursor = nextCursor
                nextOverlapLead = actualOverlap
            }
        }

        return rawBoundaries.enumerated().map { idx, item in
            PlannedAudioWindow(
                index: idx,
                startOffset: item.start,
                duration: max(0.1, item.end - item.start),
                overlapLeadSeconds: item.overlapLead,
                speechIntervals: clipSpeechIntervals(vadSegments, windowStart: item.start, windowEnd: item.end)
            )
        }
    }

    public static func scanAudioWindows(from url: URL, onProgress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> ScannedAudioPlan {
        let (vadSegments, totalDuration) = try await SileroVADEngine.detectSpeechIntervals(from: url, onProgress: onProgress)
        let windows = planWindows(vadSegments: vadSegments, totalDuration: totalDuration)
        return ScannedAudioPlan(windows: windows, totalDuration: totalDuration, vadSegments: vadSegments)
    }

    public static func encodeM4AChunk(
        from url: URL,
        window: PlannedAudioWindow,
        totalCount: Int,
        onProgress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> EncodedAudioChunk {
        let asset = AVURLAsset(url: url)
        guard let audioTrack = try? await asset.loadTracks(withMediaType: .audio).first else {
            throw AISubtitleError.audioExtractionFailed
        }
        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw AISubtitleError.audioExtractionFailed
        }

        let startTime = CMTime(seconds: max(0, window.startOffset), preferredTimescale: 48_000)
        let durationTime = CMTime(seconds: max(0.1, window.duration), preferredTimescale: 48_000)
        reader.timeRange = CMTimeRange(start: startTime, duration: durationTime)

        let decodeRate = 24_000.0
        let pcmSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: decodeRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let readerOutput = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: pcmSettings)
        readerOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(readerOutput) else {
            throw AISubtitleError.audioExtractionFailed
        }
        reader.add(readerOutput)

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisimi-chunk-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let writer = try AVAssetWriter(outputURL: tempURL, fileType: .m4a)
        let aacSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: decodeRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 48_000
        ]
        let writerInput = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
        writerInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(writerInput) else {
            throw AISubtitleError.audioExtractionFailed
        }
        writer.add(writerInput)

        guard reader.startReading(), writer.startWriting() else {
            throw AISubtitleError.audioExtractionFailed
        }

        let box = ChunkTranscodeBox(
            reader: reader,
            output: readerOutput,
            writer: writer,
            input: writerInput,
            fallbackStartTime: startTime
        )
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                box.setContinuation(continuation)
                let queue = DispatchQueue(label: "wisimi.aisubtitle.m4a-encoder")
                box.input.requestMediaDataWhenReady(on: queue) {
                    while !box.isFinished && box.input.isReadyForMoreMediaData {
                        if let sampleBuffer = box.output.copyNextSampleBuffer() {
                            guard !box.isFinished else { return }
                            let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                            box.ensureSessionStarted(with: timestamp)
                            let fraction = (timestamp.seconds - window.startOffset) / max(0.1, window.duration)
                            box.reportProgress(fraction, to: onProgress)
                            if !box.input.append(sampleBuffer) {
                                box.fail(with: AISubtitleError.audioExtractionFailed)
                                return
                            }
                        } else {
                            guard !box.isFinished else { return }
                            do {
                                try PCMReaderBox.validateReaderCompletion(
                                    isCancelled: false,
                                    status: box.reader.status
                                )
                            } catch {
                                box.fail(with: error)
                                return
                            }
                            box.ensureSessionStarted(with: box.fallbackStartTime)
                            guard !box.isFinished else { return }
                            box.input.markAsFinished()
                            box.writer.finishWriting {
                                guard !box.isFinished else { return }
                                if box.reader.status == .completed && box.writer.status == .completed {
                                    box.succeed()
                                } else {
                                    box.fail(with: AISubtitleError.audioExtractionFailed)
                                }
                            }
                            return
                        }
                    }
                }
            }
        } onCancel: {
            box.cancel()
        }

        let m4aData = try Data(contentsOf: tempURL)
        guard !m4aData.isEmpty else {
            throw AISubtitleError.audioExtractionFailed
        }

        let resolvedOffset = box.resolvedStartOffset(fallback: window.startOffset)
        return EncodedAudioChunk(
            index: window.index,
            totalCount: totalCount,
            startOffset: resolvedOffset,
            duration: window.duration,
            overlapLeadSeconds: window.overlapLeadSeconds,
            m4aData: m4aData,
            speechIntervals: window.speechIntervals
        )
    }

    private static func clipSpeechIntervals(
        _ vadSegments: [SpeechInterval],
        windowStart: TimeInterval,
        windowEnd: TimeInterval
    ) -> [SpeechInterval] {
        let dur = max(0, windowEnd - windowStart)
        return vadSegments.compactMap { seg in
            guard seg.end > windowStart, seg.start < windowEnd else { return nil }
            let localStart = max(0, seg.start - windowStart)
            let localEnd = min(dur, seg.end - windowStart)
            guard localEnd - localStart > 0.05 else { return nil }
            return SpeechInterval(start: localStart, end: localEnd)
        }
    }
}

private final class ChunkTranscodeBox: @unchecked Sendable {
    let reader: AVAssetReader
    let output: AVAssetReaderTrackOutput
    let writer: AVAssetWriter
    let input: AVAssetWriterInput
    let fallbackStartTime: CMTime
    private let lock = NSLock()
    private var finished = false
    private var cancelledBeforeStart = false
    private var sessionStarted = false
    private var firstPTS: CMTime?
    private var continuation: CheckedContinuation<Void, Error>?

    init(
        reader: AVAssetReader,
        output: AVAssetReaderTrackOutput,
        writer: AVAssetWriter,
        input: AVAssetWriterInput,
        fallbackStartTime: CMTime
    ) {
        self.reader = reader
        self.output = output
        self.writer = writer
        self.input = input
        self.fallbackStartTime = fallbackStartTime
    }

    private var lastPercent = 0

    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    func reportProgress(_ fraction: Double, to report: (Double) -> Void) {
        guard fraction.isFinite else { return }
        let percent = Int(min(1, max(0, fraction)) * 100)
        guard percent > lastPercent else { return }
        lastPercent = percent
        report(Double(percent) / 100)
    }

    func ensureSessionStarted(with pts: CMTime) {
        lock.lock()
        let shouldStart = !sessionStarted && !finished
        if shouldStart {
            sessionStarted = true
            let validPTS = (pts.isValid && pts.isNumeric) ? pts : fallbackStartTime
            firstPTS = validPTS
            lock.unlock()
            writer.startSession(atSourceTime: validPTS)
            return
        }
        lock.unlock()
    }

    func resolvedStartOffset(fallback: TimeInterval) -> TimeInterval {
        lock.lock()
        let pts = firstPTS
        lock.unlock()
        guard let pts, pts.isValid, pts.isNumeric else { return fallback }
        let sec = pts.seconds
        return (sec.isFinite && sec >= 0) ? sec : fallback
    }

    func setContinuation(_ continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        let alreadyCancelled = cancelledBeforeStart
        if !alreadyCancelled && !finished {
            self.continuation = continuation
        }
        lock.unlock()
        if alreadyCancelled {
            reader.cancelReading()
            writer.cancelWriting()
            continuation.resume(throwing: CancellationError())
        }
    }

    func succeed() {
        complete(with: .success(()))
    }

    func fail(with error: Error) {
        reader.cancelReading()
        writer.cancelWriting()
        complete(with: .failure(error))
    }

    func cancel() {
        lock.lock()
        if continuation == nil {
            cancelledBeforeStart = true
            lock.unlock()
            reader.cancelReading()
            writer.cancelWriting()
            return
        }
        lock.unlock()
        fail(with: CancellationError())
    }

    private func complete(with result: Result<Void, Error>) {
        lock.lock()
        let cont = finished ? nil : continuation
        finished = true
        continuation = nil
        lock.unlock()
        cont?.resume(with: result)
    }
}
