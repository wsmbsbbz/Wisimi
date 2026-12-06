import Accelerate
import AVFoundation
import CoreMedia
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
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            throw AISubtitleError.missingAudioFile
        }
        let weights = try loadWeights()
        let asset = AVURLAsset(url: audioURL)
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
            let session = SileroVADSession(weights: weights)
            var frameBuffer = [Float](repeating: 0, count: windowSampleCount)
            var frameFill = 0
            var totalDecodedSamples = 0
            var probabilities: [Float] = []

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
                totalDecodedSamples += count

                dataPointer.withMemoryRebound(to: Float.self, capacity: count) { ptr in
                    var offset = 0
                    while offset < count {
                        let copyCount = min(windowSampleCount - frameFill, count - offset)
                        for i in 0..<copyCount {
                            frameBuffer[frameFill + i] = ptr[offset + i]
                        }
                        frameFill += copyCount
                        offset += copyCount

                        if frameFill == windowSampleCount {
                            let prob = frameBuffer.withUnsafeBufferPointer { buf in
                                session.processFrame(buf.baseAddress!, count: windowSampleCount)
                            }
                            probabilities.append(prob)
                            frameFill = 0
                        }
                    }
                }
            }

            if Task.isCancelled {
                box.reader.cancelReading()
                throw CancellationError()
            }
            if totalDecodedSamples == 0 && box.reader.status == .failed {
                throw AISubtitleError.audioExtractionFailed
            }

            if frameFill > 0 {
                for i in frameFill..<windowSampleCount {
                    frameBuffer[i] = 0
                }
                let prob = frameBuffer.withUnsafeBufferPointer { buf in
                    session.processFrame(buf.baseAddress!, count: windowSampleCount)
                }
                probabilities.append(prob)
            }

            let decodedSeconds = Double(totalDecodedSamples) / sampleRate
            let duration = decodedSeconds > 0 ? decodedSeconds : loadedDuration
            guard duration > 0 else {
                throw AISubtitleError.audioExtractionFailed
            }

            let intervals = segmentProbabilities(
                probabilities,
                frameDuration: Double(windowSampleCount) / sampleRate,
                totalDuration: duration,
                threshold: threshold,
                minSpeechSeconds: minSpeechSeconds,
                minSilenceSeconds: minSilenceSeconds,
                speechPadSeconds: speechPadSeconds
            )
            return (intervals, duration)
        }.value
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

    static func runModelProbabilities(samples: [Float], weightsURL: URL? = nil) throws -> [Float] {
        guard !samples.isEmpty else { return [] }
        let weights = try weightsURL.map(SileroVADWeights.init(contentsOf:)) ?? loadWeights()
        let session = SileroVADSession(weights: weights)
        let frameCount = (samples.count + windowSampleCount - 1) / windowSampleCount
        var probs: [Float] = []
        probs.reserveCapacity(frameCount)

        var tailBuffer = [Float](repeating: 0, count: windowSampleCount)
        try samples.withUnsafeBufferPointer { sampleBuf in
            guard let basePtr = sampleBuf.baseAddress else { return }
            for frameIdx in 0..<frameCount {
                if Task.isCancelled {
                    throw CancellationError()
                }
                let start = frameIdx * windowSampleCount
                let validCount = min(windowSampleCount, samples.count - start)
                if validCount == windowSampleCount {
                    probs.append(session.processFrame(basePtr + start, count: windowSampleCount))
                } else {
                    for i in 0..<validCount {
                        tailBuffer[i] = basePtr[start + i]
                    }
                    for i in validCount..<windowSampleCount {
                        tailBuffer[i] = 0
                    }
                    let prob = tailBuffer.withUnsafeBufferPointer { buf in
                        session.processFrame(buf.baseAddress!, count: windowSampleCount)
                    }
                    probs.append(prob)
                }
            }
        }
        return probs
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

    private static let cachedWeights: Result<SileroVADWeights, Error> = {
        let bundles = [Bundle.main, Bundle(for: BundleToken.self)] + Bundle.allBundles
        for bundle in bundles {
            if let weightsURL = bundle.url(forResource: "SileroVADWeights", withExtension: "bin") {
                return Result { try SileroVADWeights(contentsOf: weightsURL) }
            }
        }
        return .failure(AISubtitleError.audioExtractionFailed)
    }()

    private static func loadWeights() throws -> SileroVADWeights {
        try cachedWeights.get()
    }
}

private nonisolated struct SileroVADWeights: Sendable {
    static let expectedFloatCount = 309_633
    static let headerByteCount = 12
    static let expectedByteCount = headerByteCount + expectedFloatCount * MemoryLayout<Float>.size

    let stftBasis: [Float]  // [258, 256]
    let enc0Weight: [Float] // [128, 129, 3]
    let enc0Bias: [Float]   // [128]
    let enc1Weight: [Float] // [64, 128, 3]
    let enc1Bias: [Float]   // [64]
    let enc2Weight: [Float] // [64, 64, 3]
    let enc2Bias: [Float]   // [64]
    let enc3Weight: [Float] // [128, 64, 3]
    let enc3Bias: [Float]   // [128]
    let rnnIHWeight: [Float] // [512, 128]
    let rnnHHWeight: [Float] // [512, 128]
    let rnnBiasTotal: [Float] // [512] = bias_ih + bias_hh
    let decWeight: [Float]  // [128]
    let decBias: Float

    init(contentsOf url: URL) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count == Self.expectedByteCount else {
            throw AISubtitleError.audioExtractionFailed
        }
        guard data.prefix(4) == Data([0x53, 0x56, 0x41, 0x44]) else { // "SVAD"
            throw AISubtitleError.audioExtractionFailed
        }

        let version = Self.readUInt32LE(data, at: 4)
        let tensorCount = Self.readUInt32LE(data, at: 8)
        guard version == 1, tensorCount == 15 else {
            throw AISubtitleError.audioExtractionFailed
        }

        var floats = [Float](repeating: 0, count: Self.expectedFloatCount)
        data.withUnsafeBytes { rawBuf in
            let payload = rawBuf.baseAddress!.advanced(by: Self.headerByteCount)
            floats.withUnsafeMutableBytes { dstBuf in
                dstBuf.copyMemory(from: UnsafeRawBufferPointer(start: payload, count: Self.expectedFloatCount * 4))
            }
        }
        #if _endian(big)
        for i in floats.indices {
            floats[i] = Float(bitPattern: floats[i].bitPattern.byteSwapped)
        }
        #endif

        var cursor = 0
        func take(_ count: Int) -> [Float] {
            let slice = Array(floats[cursor..<(cursor + count)])
            cursor += count
            return slice
        }

        stftBasis = take(66_048)
        enc0Weight = take(49_536)
        enc0Bias = take(128)
        enc1Weight = take(24_576)
        enc1Bias = take(64)
        enc2Weight = take(12_288)
        enc2Bias = take(64)
        enc3Weight = take(24_576)
        enc3Bias = take(128)
        rnnIHWeight = take(65_536)
        let biasIH = take(512)
        rnnHHWeight = take(65_536)
        let biasHH = take(512)
        rnnBiasTotal = zip(biasIH, biasHH).map(+)
        decWeight = take(128)
        decBias = take(1)[0]
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}

private nonisolated final class SileroVADSession {
    private let weights: SileroVADWeights

    private var context = [Float](repeating: 0, count: SileroVADEngine.contextSampleCount)
    private var hidden = [Float](repeating: 0, count: 128)
    private var cell = [Float](repeating: 0, count: 128)

    // Pre-allocated scratch buffers so inference performs zero heap allocations per frame.
    private var padded = [Float](repeating: 0, count: 640)
    private var xStft = [Float](repeating: 0, count: 256 * 4)
    private var spec = [Float](repeating: 0, count: 258 * 4)
    private var mag = [Float](repeating: 0, count: 129 * 4)
    private var im2colBuf = [Float](repeating: 0, count: 129 * 3 * 4)
    private var enc0Out = [Float](repeating: 0, count: 128 * 4)
    private var enc1Out = [Float](repeating: 0, count: 64 * 2)
    private var enc2Out = [Float](repeating: 0, count: 64 * 1)
    private var enc3Out = [Float](repeating: 0, count: 128 * 1)
    private var gatesIH = [Float](repeating: 0, count: 512)
    private var gatesHH = [Float](repeating: 0, count: 512)

    init(weights: SileroVADWeights) {
        self.weights = weights
    }

    func processFrame(_ frame: UnsafePointer<Float>, count: Int) -> Float {
        let contextCount = SileroVADEngine.contextSampleCount
        let windowCount = SileroVADEngine.windowSampleCount
        let inputCount = SileroVADEngine.inputSampleCount

        // 1. Assemble [context (64), frame (512)] + reflect-pad 64 samples on the right -> 640
        for i in 0..<contextCount {
            padded[i] = context[i]
        }
        let validCount = min(count, windowCount)
        for i in 0..<validCount {
            padded[contextCount + i] = frame[i]
        }
        if validCount < windowCount {
            for i in validCount..<windowCount {
                padded[contextCount + i] = 0
            }
        }
        for k in 0..<contextCount {
            padded[inputCount + k] = padded[inputCount - 2 - k]
        }

        // Update context from last 64 samples of the 512-sample frame for the next step
        let tailOffset = windowCount - contextCount
        for i in 0..<contextCount {
            context[i] = padded[contextCount + tailOffset + i]
        }

        // 2. STFT conv1d: (258, 256) @ (256, 4) -> (258, 4), then complex magnitude (129, 4)
        for k in 0..<256 {
            let rowBase = k * 4
            xStft[rowBase] = padded[k]
            xStft[rowBase + 1] = padded[128 + k]
            xStft[rowBase + 2] = padded[256 + k]
            xStft[rowBase + 3] = padded[384 + k]
        }
        weights.stftBasis.withUnsafeBufferPointer { basis in
            xStft.withUnsafeBufferPointer { xPtr in
                spec.withUnsafeMutableBufferPointer { specPtr in
                    vDSP_mmul(
                        basis.baseAddress!, 1,
                        xPtr.baseAddress!, 1,
                        specPtr.baseAddress!, 1,
                        258, 4, 256
                    )
                }
            }
        }
        for c in 0..<129 {
            let reBase = c * 4
            let imBase = (c + 129) * 4
            for t in 0..<4 {
                let re = spec[reBase + t]
                let im = spec[imBase + t]
                mag[reBase + t] = sqrtf(re * re + im * im)
            }
        }

        // 3. 4 Conv1d + ReLU encoder blocks
        conv1dReLU(
            input: mag, inC: 129, inT: 4,
            weight: weights.enc0Weight, bias: weights.enc0Bias,
            outC: 128, stride: 1, outT: 4,
            output: &enc0Out
        )
        conv1dReLU(
            input: enc0Out, inC: 128, inT: 4,
            weight: weights.enc1Weight, bias: weights.enc1Bias,
            outC: 64, stride: 2, outT: 2,
            output: &enc1Out
        )
        conv1dReLU(
            input: enc1Out, inC: 64, inT: 2,
            weight: weights.enc2Weight, bias: weights.enc2Bias,
            outC: 64, stride: 2, outT: 1,
            output: &enc2Out
        )
        conv1dReLU(
            input: enc2Out, inC: 64, inT: 1,
            weight: weights.enc3Weight, bias: weights.enc3Bias,
            outC: 128, stride: 1, outT: 1,
            output: &enc3Out
        )

        // 4. LSTMCell: gates = rnnBiasTotal + rnnIH @ enc3Out + rnnHH @ hidden
        weights.rnnIHWeight.withUnsafeBufferPointer { ihPtr in
            enc3Out.withUnsafeBufferPointer { featPtr in
                gatesIH.withUnsafeMutableBufferPointer { outPtr in
                    vDSP_mmul(
                        ihPtr.baseAddress!, 1,
                        featPtr.baseAddress!, 1,
                        outPtr.baseAddress!, 1,
                        512, 1, 128
                    )
                }
            }
        }
        weights.rnnHHWeight.withUnsafeBufferPointer { hhPtr in
            hidden.withUnsafeBufferPointer { hPtr in
                gatesHH.withUnsafeMutableBufferPointer { outPtr in
                    vDSP_mmul(
                        hhPtr.baseAddress!, 1,
                        hPtr.baseAddress!, 1,
                        outPtr.baseAddress!, 1,
                        512, 1, 128
                    )
                }
            }
        }

        // 5. Gate nonlinearities + linear decoder (Conv1d 128->1, k=1 on ReLU(hidden))
        var logit = weights.decBias
        for k in 0..<128 {
            let g0 = gatesIH[k] + gatesHH[k] + weights.rnnBiasTotal[k]
            let g1 = gatesIH[128 + k] + gatesHH[128 + k] + weights.rnnBiasTotal[128 + k]
            let g2 = gatesIH[256 + k] + gatesHH[256 + k] + weights.rnnBiasTotal[256 + k]
            let g3 = gatesIH[384 + k] + gatesHH[384 + k] + weights.rnnBiasTotal[384 + k]
            let iGate = sigmoid(g0)
            let fGate = sigmoid(g1)
            let gGate = tanhf(g2)
            let oGate = sigmoid(g3)
            let cNext = fGate * cell[k] + iGate * gGate
            cell[k] = cNext
            let hNext = oGate * tanhf(cNext)
            hidden[k] = hNext
            if hNext > 0 {
                logit += weights.decWeight[k] * hNext
            }
        }
        return sigmoid(logit)
    }

    private func conv1dReLU(
        input: [Float],
        inC: Int,
        inT: Int,
        weight: [Float],
        bias: [Float],
        outC: Int,
        stride: Int,
        outT: Int,
        output: inout [Float]
    ) {
        let kSize = 3
        let rowsK = inC * kSize
        for ic in 0..<inC {
            let inBase = ic * inT
            for kk in 0..<kSize {
                let colRowBase = (ic * kSize + kk) * outT
                for t in 0..<outT {
                    let inIdx = t * stride - 1 + kk
                    im2colBuf[colRowBase + t] = (inIdx >= 0 && inIdx < inT) ? input[inBase + inIdx] : 0
                }
            }
        }

        weight.withUnsafeBufferPointer { wPtr in
            im2colBuf.withUnsafeBufferPointer { colPtr in
                output.withUnsafeMutableBufferPointer { outPtr in
                    vDSP_mmul(
                        wPtr.baseAddress!, 1,
                        colPtr.baseAddress!, 1,
                        outPtr.baseAddress!, 1,
                        vDSP_Length(outC), vDSP_Length(outT), vDSP_Length(rowsK)
                    )
                }
            }
        }

        for oc in 0..<outC {
            let b = bias[oc]
            let base = oc * outT
            for t in 0..<outT {
                let val = output[base + t] + b
                output[base + t] = val > 0 ? val : 0
            }
        }
    }

    @inline(__always)
    private func sigmoid(_ x: Float) -> Float {
        1.0 / (1.0 + expf(-x))
    }
}
