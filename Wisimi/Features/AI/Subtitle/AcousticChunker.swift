import AVFoundation
import CoreMedia
import Foundation

nonisolated struct SpeechInterval: Codable, Equatable, Sendable {
    let start: TimeInterval
    let end: TimeInterval
}

nonisolated struct PlannedAudioWindow: Equatable, Sendable {
    let index: Int
    let startOffset: TimeInterval
    let duration: TimeInterval
    let overlapLeadSeconds: TimeInterval
    let speechIntervals: [SpeechInterval]

    var endOffset: TimeInterval { startOffset + duration }
}

nonisolated struct EncodedAudioChunk: Sendable {
    let index: Int
    let totalCount: Int
    let startOffset: TimeInterval
    let duration: TimeInterval
    let overlapLeadSeconds: TimeInterval
    let m4aData: Data
    let speechIntervals: [SpeechInterval]
}

nonisolated enum AcousticChunker {
    static let targetChunkSeconds: TimeInterval = 110
    static let minChunkSeconds: TimeInterval = 85
    static let maxChunkSeconds: TimeInterval = 135
    static let overlapSeconds: TimeInterval = 5.0
    static let rmsFrameSeconds: TimeInterval = 0.05
    static let minSilenceValleySeconds: TimeInterval = 0.35

    static func planWindows(
        rmsDB: [Double],
        frameSeconds: Double = rmsFrameSeconds,
        totalDuration: TimeInterval,
        targetSeconds: TimeInterval = targetChunkSeconds,
        minWindowSeconds: TimeInterval = minChunkSeconds,
        maxWindowSeconds: TimeInterval = maxChunkSeconds,
        overlapSeconds: TimeInterval = overlapSeconds
    ) -> [PlannedAudioWindow] {
        let clampedTotal = max(0, totalDuration)
        guard clampedTotal > 0 else { return [] }

        if clampedTotal <= maxWindowSeconds || rmsDB.isEmpty {
            return [
                PlannedAudioWindow(
                    index: 0,
                    startOffset: 0,
                    duration: clampedTotal,
                    overlapLeadSeconds: 0,
                    speechIntervals: extractSpeechIntervals(
                        rmsDB: rmsDB,
                        frameSeconds: frameSeconds,
                        windowStart: 0,
                        windowEnd: clampedTotal
                    )
                )
            ]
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
            let fallbackLo = min(clampedTotal, cursor + min(targetSeconds - 15, minWindowSeconds + 10))
            let fallbackHi = min(clampedTotal, cursor + max(targetSeconds + 15, minWindowSeconds + 25))

            if let valleyCut = findBestSilenceValleyCut(
                rmsDB: rmsDB,
                frameSeconds: frameSeconds,
                searchStart: searchLo,
                searchEnd: searchHi
            ) {
                rawBoundaries.append((cursor, valleyCut, nextOverlapLead))
                cursor = valleyCut
                nextOverlapLead = 0
            } else {
                let minCut = findMinimumEnergyCut(
                    rmsDB: rmsDB,
                    frameSeconds: frameSeconds,
                    searchStart: fallbackLo,
                    searchEnd: fallbackHi
                ) ?? min(clampedTotal, cursor + targetSeconds)
                let halfOverlap = overlapSeconds * 0.5
                let chunkEnd = min(clampedTotal, minCut + halfOverlap)
                let nextCursor = max(cursor + 10, minCut - halfOverlap)
                let actualOverlap = max(0, chunkEnd - nextCursor)
                rawBoundaries.append((cursor, chunkEnd, nextOverlapLead))
                cursor = nextCursor
                nextOverlapLead = actualOverlap
            }
        }

        return rawBoundaries.enumerated().map { idx, item in
            let intervals = extractSpeechIntervals(
                rmsDB: rmsDB,
                frameSeconds: frameSeconds,
                windowStart: item.start,
                windowEnd: item.end
            )
            return PlannedAudioWindow(
                index: idx,
                startOffset: item.start,
                duration: max(0.1, item.end - item.start),
                overlapLeadSeconds: item.overlapLead,
                speechIntervals: intervals
            )
        }
    }

    static func scanAudioWindows(from url: URL) async throws -> (windows: [PlannedAudioWindow], totalDuration: TimeInterval) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw AISubtitleError.missingAudioFile
        }
        let asset = AVURLAsset(url: url)
        let loadedDuration = (try? await asset.load(.duration).seconds) ?? 0
        guard let audioTrack = try? await asset.loadTracks(withMediaType: .audio).first else {
            throw AISubtitleError.audioExtractionFailed
        }
        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw AISubtitleError.audioExtractionFailed
        }

        let sampleRate = 16_000.0
        let pcmSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: pcmSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw AISubtitleError.audioExtractionFailed
        }
        reader.add(output)
        guard reader.startReading() else {
            throw AISubtitleError.audioExtractionFailed
        }

        let box = PCMReaderBox(reader: reader, output: output)
        let samplesPerFrame = Int(sampleRate * rmsFrameSeconds)

        let scanResult: (rmsDB: [Double], decodedSeconds: TimeInterval) = try await Task.detached(priority: .utility) {
            var rmsDB: [Double] = []
            var pendingSamples = 0
            var sumSquares: Double = 0
            var totalSamples = 0

            while !Task.isCancelled {
                guard let sampleBuffer = box.output.copyNextSampleBuffer() else { break }
                guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
                var lengthAtOffset = 0
                var totalLength = 0
                var dataPointer: UnsafeMutablePointer<Int8>?
                let status = CMBlockBufferGetDataPointer(
                    blockBuffer,
                    atOffset: 0,
                    lengthAtOffsetOut: &lengthAtOffset,
                    totalLengthOut: &totalLength,
                    dataPointerOut: &dataPointer
                )
                guard status == kCMBlockBufferNoErr, let dataPointer, totalLength >= 2 else { continue }
                let count = totalLength / 2
                dataPointer.withMemoryRebound(to: Int16.self, capacity: count) { ptr in
                    for i in 0..<count {
                        let s = Double(ptr[i])
                        sumSquares += s * s
                        pendingSamples += 1
                        totalSamples += 1
                        if pendingSamples >= samplesPerFrame {
                            let rms = sqrt(sumSquares / Double(pendingSamples))
                            let db = 20.0 * log10(max(rms, 1.0) / 32_768.0)
                            rmsDB.append(db)
                            sumSquares = 0
                            pendingSamples = 0
                        }
                    }
                }
            }

            if Task.isCancelled {
                box.reader.cancelReading()
                throw CancellationError()
            }
            if totalSamples == 0 && box.reader.status == .failed {
                throw AISubtitleError.audioExtractionFailed
            }
            if pendingSamples > 0 {
                let rms = sqrt(sumSquares / Double(pendingSamples))
                let db = 20.0 * log10(max(rms, 1.0) / 32_768.0)
                rmsDB.append(db)
            }
            return (rmsDB, Double(totalSamples) / sampleRate)
        }.value

        let totalDuration = scanResult.decodedSeconds > 0 ? scanResult.decodedSeconds : loadedDuration
        guard totalDuration > 0 else {
            throw AISubtitleError.audioExtractionFailed
        }
        let windows = planWindows(rmsDB: scanResult.rmsDB, frameSeconds: rmsFrameSeconds, totalDuration: totalDuration)
        return (windows, totalDuration)
    }

    static func encodeM4AChunk(
        from url: URL,
        window: PlannedAudioWindow,
        totalCount: Int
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
        writer.startSession(atSourceTime: startTime)

        let box = ChunkTranscodeBox(reader: reader, output: readerOutput, writer: writer, input: writerInput)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                box.setContinuation(continuation)
                let queue = DispatchQueue(label: "wisimi.aisubtitle.m4a-encoder")
                box.input.requestMediaDataWhenReady(on: queue) {
                    while box.input.isReadyForMoreMediaData {
                        if let sampleBuffer = box.output.copyNextSampleBuffer() {
                            if !box.input.append(sampleBuffer) {
                                box.fail(with: AISubtitleError.audioExtractionFailed)
                                return
                            }
                        } else {
                            box.input.markAsFinished()
                            box.writer.finishWriting {
                                if box.writer.status == .completed {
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

        return EncodedAudioChunk(
            index: window.index,
            totalCount: totalCount,
            startOffset: window.startOffset,
            duration: window.duration,
            overlapLeadSeconds: window.overlapLeadSeconds,
            m4aData: m4aData,
            speechIntervals: window.speechIntervals
        )
    }

    static func extractSpeechIntervals(
        rmsDB: [Double],
        frameSeconds: Double,
        windowStart: TimeInterval,
        windowEnd: TimeInterval
    ) -> [SpeechInterval] {
        guard !rmsDB.isEmpty, frameSeconds > 0 else { return [] }
        let startIdx = max(0, Int(floor(windowStart / frameSeconds)))
        let endIdx = min(rmsDB.count, Int(ceil(windowEnd / frameSeconds)))
        guard startIdx < endIdx else { return [] }

        let slice = Array(rmsDB[startIdx..<endIdx])
        let sorted = slice.sorted()
        let p20 = sorted[max(0, min(sorted.count - 1, Int(Double(sorted.count) * 0.2)))]
        let speechThresh = max(-52.0, min(-34.0, p20 + 10.0))

        var raw: [SpeechInterval] = []
        var activeStart: TimeInterval?

        for offset in 0..<slice.count {
            let localT = Double(startIdx + offset) * frameSeconds - windowStart
            if localT < 0 { continue }
            if slice[offset] > speechThresh {
                if activeStart == nil { activeStart = localT }
            } else if let start = activeStart {
                let end = min(windowEnd - windowStart, localT)
                if end - start >= 0.15 {
                    raw.append(SpeechInterval(start: max(0, start), end: end))
                }
                activeStart = nil
            }
        }
        if let start = activeStart {
            let end = windowEnd - windowStart
            if end - start >= 0.15 {
                raw.append(SpeechInterval(start: max(0, start), end: end))
            }
        }

        var merged: [SpeechInterval] = []
        for interval in raw {
            if let last = merged.last, interval.start - last.end < 0.35 {
                merged[merged.count - 1] = SpeechInterval(start: last.start, end: max(last.end, interval.end))
            } else {
                merged.append(interval)
            }
        }
        return merged
    }

    private static func findBestSilenceValleyCut(
        rmsDB: [Double],
        frameSeconds: Double,
        searchStart: TimeInterval,
        searchEnd: TimeInterval
    ) -> TimeInterval? {
        let startIdx = max(0, Int(floor(searchStart / frameSeconds)))
        let endIdx = min(rmsDB.count, Int(ceil(searchEnd / frameSeconds)))
        guard startIdx < endIdx else { return nil }

        let slice = Array(rmsDB[startIdx..<endIdx])
        let sorted = slice.sorted()
        let p20 = sorted[max(0, min(sorted.count - 1, Int(Double(sorted.count) * 0.2)))]
        let thresh = min(-42.0, p20 + 4.0)

        var bestStartIdx: Int?
        var bestLength = 0
        var runStart: Int?

        for idx in startIdx..<endIdx {
            if rmsDB[idx] <= thresh {
                if runStart == nil { runStart = idx }
            } else if let s = runStart {
                let len = idx - s
                if len > bestLength {
                    bestLength = len
                    bestStartIdx = s
                }
                runStart = nil
            }
        }
        if let s = runStart {
            let len = endIdx - s
            if len > bestLength {
                bestLength = len
                bestStartIdx = s
            }
        }

        guard let bestStart = bestStartIdx,
              Double(bestLength) * frameSeconds >= minSilenceValleySeconds else {
            return nil
        }
        let midFrame = Double(bestStart) + Double(bestLength) * 0.5
        return min(searchEnd, max(searchStart, midFrame * frameSeconds))
    }

    private static func findMinimumEnergyCut(
        rmsDB: [Double],
        frameSeconds: Double,
        searchStart: TimeInterval,
        searchEnd: TimeInterval
    ) -> TimeInterval? {
        let startIdx = max(0, Int(floor(searchStart / frameSeconds)))
        let endIdx = min(rmsDB.count, Int(ceil(searchEnd / frameSeconds)))
        guard startIdx < endIdx else { return nil }

        var minVal = Double.greatestFiniteMagnitude
        var minIdx = startIdx
        for idx in startIdx..<endIdx {
            if rmsDB[idx] < minVal {
                minVal = rmsDB[idx]
                minIdx = idx
            }
        }
        return Double(minIdx) * frameSeconds
    }
}

nonisolated private final class ChunkTranscodeBox: @unchecked Sendable {
    let reader: AVAssetReader
    let output: AVAssetReaderTrackOutput
    let writer: AVAssetWriter
    let input: AVAssetWriterInput
    private let lock = NSLock()
    private var finished = false
    private var cancelledBeforeStart = false
    private var continuation: CheckedContinuation<Void, Error>?

    init(reader: AVAssetReader, output: AVAssetReaderTrackOutput, writer: AVAssetWriter, input: AVAssetWriterInput) {
        self.reader = reader
        self.output = output
        self.writer = writer
        self.input = input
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
