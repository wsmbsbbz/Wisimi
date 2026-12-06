import AVFoundation
import CoreMedia
@preconcurrency import CoreML
import Foundation

nonisolated enum SileroVADEngine {
    static let sampleRate: Double = 16_000
    static let windowSampleCount = 512
    static let contextSampleCount = 64
    static let inputSampleCount = contextSampleCount + windowSampleCount
    static let defaultThreshold: Float = 0.35
    static let defaultMinSpeechSeconds: TimeInterval = 0.15
    static let defaultMinSilenceSeconds: TimeInterval = 0.25
    static let defaultSpeechPadSeconds: TimeInterval = 0.08

    private final class BundleToken {}

    static func detectSpeechIntervals(
        from audioURL: URL,
        threshold: Float = defaultThreshold,
        minSpeechSeconds: TimeInterval = defaultMinSpeechSeconds,
        minSilenceSeconds: TimeInterval = defaultMinSilenceSeconds,
        speechPadSeconds: TimeInterval = defaultSpeechPadSeconds
    ) async throws -> (intervals: [SpeechInterval], duration: TimeInterval) {
        let (samples, duration) = try await decodeMono16kPCM(from: audioURL)
        let intervals = try await Task.detached(priority: .utility) {
            try detectSpeechIntervals(
                samples: samples,
                totalDuration: duration,
                threshold: threshold,
                minSpeechSeconds: minSpeechSeconds,
                minSilenceSeconds: minSilenceSeconds,
                speechPadSeconds: speechPadSeconds
            )
        }.value
        return (intervals, duration)
    }

    static func detectSpeechIntervals(
        samples: [Float],
        totalDuration: TimeInterval,
        threshold: Float = defaultThreshold,
        minSpeechSeconds: TimeInterval = defaultMinSpeechSeconds,
        minSilenceSeconds: TimeInterval = defaultMinSilenceSeconds,
        speechPadSeconds: TimeInterval = defaultSpeechPadSeconds
    ) throws -> [SpeechInterval] {
        guard !samples.isEmpty, totalDuration > 0 else { return [] }
        let probabilities = try runModelProbabilities(samples: samples)
        return segmentProbabilities(
            probabilities,
            frameDuration: Double(windowSampleCount) / sampleRate,
            totalDuration: totalDuration,
            threshold: threshold,
            minSpeechSeconds: minSpeechSeconds,
            minSilenceSeconds: minSilenceSeconds,
            speechPadSeconds: speechPadSeconds
        )
    }

    static func segmentProbabilities(
        _ probabilities: [Float],
        frameDuration: TimeInterval = Double(windowSampleCount) / sampleRate,
        totalDuration: TimeInterval,
        threshold: Float = defaultThreshold,
        minSpeechSeconds: TimeInterval = defaultMinSpeechSeconds,
        minSilenceSeconds: TimeInterval = defaultMinSilenceSeconds,
        speechPadSeconds: TimeInterval = defaultSpeechPadSeconds
    ) -> [SpeechInterval] {
        guard !probabilities.isEmpty, frameDuration > 0, totalDuration > 0 else { return [] }
        let negThreshold = max(0.01, threshold - 0.15)

        var rawSegments: [SpeechInterval] = []
        var triggered = false
        var activeStart: TimeInterval = 0
        var tempEnd: TimeInterval = 0

        for (index, prob) in probabilities.enumerated() {
            let frameStart = Double(index) * frameDuration
            let frameEnd = min(totalDuration, frameStart + frameDuration)

            if prob >= threshold {
                if tempEnd > 0 {
                    tempEnd = 0
                }
                if !triggered {
                    triggered = true
                    activeStart = max(0, frameStart - speechPadSeconds)
                }
            } else if triggered && prob < negThreshold {
                if tempEnd == 0 {
                    tempEnd = frameStart
                }
                if frameEnd - tempEnd >= minSilenceSeconds {
                    let segEnd = min(totalDuration, tempEnd + speechPadSeconds)
                    if segEnd - activeStart >= minSpeechSeconds {
                        rawSegments.append(SpeechInterval(start: activeStart, end: segEnd))
                    }
                    triggered = false
                    tempEnd = 0
                }
            }
        }

        if triggered {
            let segEnd = totalDuration
            if segEnd - activeStart >= minSpeechSeconds {
                rawSegments.append(SpeechInterval(start: activeStart, end: segEnd))
            }
        }

        var merged: [SpeechInterval] = []
        for seg in rawSegments {
            if let last = merged.last, seg.start <= last.end {
                merged[merged.count - 1] = SpeechInterval(start: last.start, end: max(last.end, seg.end))
            } else {
                merged.append(seg)
            }
        }
        return merged
    }

    private static func runModelProbabilities(samples: [Float]) throws -> [Float] {
        let model = try loadCompiledModel()
        let audioArray = try MLMultiArray(shape: [1, NSNumber(value: inputSampleCount)], dataType: .float32)
        var stateArray = try MLMultiArray(shape: [2, 1, 128], dataType: .float32)
        stateArray.dataPointer.assumingMemoryBound(to: Float.self).initialize(repeating: 0, count: 256)

        var context = [Float](repeating: 0, count: contextSampleCount)
        let frameCount = (samples.count + windowSampleCount - 1) / windowSampleCount
        var probs: [Float] = []
        probs.reserveCapacity(frameCount)

        for frameIdx in 0..<frameCount {
            if Task.isCancelled {
                throw CancellationError()
            }
            let base = frameIdx * windowSampleCount
            let validCount = min(windowSampleCount, samples.count - base)
            let inputPtr = audioArray.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0..<contextSampleCount {
                inputPtr[i] = context[i]
            }
            for i in 0..<validCount {
                inputPtr[contextSampleCount + i] = samples[base + i]
            }
            if validCount < windowSampleCount {
                for i in validCount..<windowSampleCount {
                    inputPtr[contextSampleCount + i] = 0
                }
            }

            let provider = try MLDictionaryFeatureProvider(dictionary: [
                "audio_chunk": MLFeatureValue(multiArray: audioArray),
                "hidden_state": MLFeatureValue(multiArray: stateArray)
            ])
            let output = try model.prediction(from: provider)
            guard let probVal = output.featureValue(for: "prob")?.multiArrayValue,
                  let nextState = output.featureValue(for: "state_out")?.multiArrayValue else {
                throw AISubtitleError.audioExtractionFailed
            }
            let prob = probVal.dataPointer.assumingMemoryBound(to: Float.self)[0]
            probs.append(prob)
            stateArray = nextState

            let tailStart = max(0, windowSampleCount - contextSampleCount)
            for i in 0..<contextSampleCount {
                context[i] = inputPtr[contextSampleCount + tailStart + i]
            }
        }
        return probs
    }

    private static let cachedModel: Result<MLModel, Error> = {
        let bundles = [Bundle.main, Bundle(for: BundleToken.self)] + Bundle.allBundles
        for bundle in bundles {
            if let compiledURL = bundle.url(forResource: "SileroVAD", withExtension: "mlmodelc") {
                do {
                    let config = MLModelConfiguration()
                    config.computeUnits = .cpuOnly
                    return .success(try MLModel(contentsOf: compiledURL, configuration: config))
                } catch {
                    return .failure(error)
                }
            }
            if let pkgURL = bundle.url(forResource: "SileroVAD", withExtension: "mlpackage") {
                do {
                    let compiledURL = try MLModel.compileModel(at: pkgURL)
                    let config = MLModelConfiguration()
                    config.computeUnits = .cpuOnly
                    return .success(try MLModel(contentsOf: compiledURL, configuration: config))
                } catch {
                    return .failure(error)
                }
            }
        }
        return .failure(AISubtitleError.audioExtractionFailed)
    }()

    private static func loadCompiledModel() throws -> MLModel {
        try cachedModel.get()
    }

    private static func decodeMono16kPCM(from url: URL) async throws -> (samples: [Float], duration: TimeInterval) {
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

        let pcmSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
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
        return try await Task.detached(priority: .utility) {
            var samples: [Float] = []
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
                guard status == kCMBlockBufferNoErr, let dataPointer, totalLength >= 4 else { continue }
                let count = totalLength / 4
                dataPointer.withMemoryRebound(to: Float.self, capacity: count) { ptr in
                    samples.append(contentsOf: UnsafeBufferPointer(start: ptr, count: count))
                }
            }
            if Task.isCancelled {
                box.reader.cancelReading()
                throw CancellationError()
            }
            if samples.isEmpty && box.reader.status == .failed {
                throw AISubtitleError.audioExtractionFailed
            }
            let decodedSeconds = Double(samples.count) / sampleRate
            let duration = decodedSeconds > 0 ? decodedSeconds : loadedDuration
            guard duration > 0 else {
                throw AISubtitleError.audioExtractionFailed
            }
            return (samples, duration)
        }.value
    }
}
