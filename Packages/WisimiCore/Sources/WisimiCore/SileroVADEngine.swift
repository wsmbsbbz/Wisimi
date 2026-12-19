import Accelerate
import AVFoundation
import CoreMedia
import Foundation

public enum SileroVADEngine {
    public static let sampleRate: Double = 16_000
    public static let windowSampleCount = 512
    public static let contextSampleCount = 64
    public static let inputSampleCount = contextSampleCount + windowSampleCount
    public static let defaultThreshold: Float = 0.35
    public static let defaultMinSpeechSeconds: TimeInterval = 0.15
    public static let defaultMinSilenceSeconds: TimeInterval = 0.25
    public static let defaultSpeechPadSeconds: TimeInterval = 0.08

    private final class BundleToken {}

    public static func detectSpeechIntervals(
        from audioURL: URL,
        onProgress: @escaping @Sendable (Double) -> Void = { _ in },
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
        let scan = Task.detached(priority: .utility) {
            let session = SileroVADSession(weights: weights)
            var frameBuffer = [Float](repeating: 0, count: windowSampleCount)
            var frameFill = 0
            var totalDecodedSamples = 0
            var lastPercent = 0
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
                if loadedDuration.isFinite, loadedDuration > 0 {
                    let percent = Int(min(1, Double(totalDecodedSamples) / sampleRate / loadedDuration) * 100)
                    if percent > lastPercent {
                        lastPercent = percent
                        onProgress(Double(percent) / 100)
                    }
                }

                try dataPointer.withMemoryRebound(to: Float.self, capacity: count) { ptr in
                    var offset = 0
                    while offset < count {
                        let copyCount = min(windowSampleCount - frameFill, count - offset)
                        for i in 0..<copyCount {
                            frameBuffer[frameFill + i] = ptr[offset + i]
                        }
                        frameFill += copyCount
                        offset += copyCount

                        if frameFill == windowSampleCount {
                            let prob = try processFrameBuffer(frameBuffer, with: session)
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
            if box.reader.status == .failed {
                throw AISubtitleError.audioExtractionFailed
            }

            if frameFill > 0 {
                for i in frameFill..<windowSampleCount {
                    frameBuffer[i] = 0
                }
                let prob = try processFrameBuffer(frameBuffer, with: session)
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
        }
        return try await withTaskCancellationHandler {
            try await scan.value
        } onCancel: {
            scan.cancel()
        }
    }

    public static func detectSpeechIntervals(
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

    public static func runModelProbabilities(samples: [Float], weightsURL: URL? = nil) throws -> [Float] {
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
                    let prob = try processFrameBuffer(tailBuffer, with: session)
                    probs.append(prob)
                }
            }
        }
        return probs
    }

    private static func processFrameBuffer(_ buffer: [Float], with session: SileroVADSession) throws -> Float {
        try buffer.withUnsafeBufferPointer { buf in
            guard let baseAddress = buf.baseAddress, buf.count >= windowSampleCount else {
                throw AISubtitleError.audioExtractionFailed
            }
            return session.processFrame(baseAddress, count: windowSampleCount)
        }
    }

    public static func segmentProbabilities(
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
        var candidates: [Bundle] = []
        #if SWIFT_PACKAGE
        candidates.append(Bundle.module)
        #endif
        candidates.append(Bundle.main)
        candidates.append(Bundle(for: BundleToken.self))
        candidates.append(contentsOf: Bundle.allBundles)

        for bundle in candidates {
            if let weightsURL = bundle.url(forResource: "SileroVADWeights", withExtension: "bin", subdirectory: "Resources")
                ?? bundle.url(forResource: "SileroVADWeights", withExtension: "bin") {
                return Result { try SileroVADWeights(contentsOf: weightsURL) }
            }
        }
        return .failure(AISubtitleError.audioExtractionFailed)
    }()

    private static func loadWeights() throws -> SileroVADWeights {
        try cachedWeights.get()
    }
}

private struct SileroVADWeights: Sendable {
    static let expectedFloatCount = 309_633
    static let headerByteCount = 12
    static let expectedByteCount = headerByteCount + expectedFloatCount * MemoryLayout<Float>.size

    let stftBasis: [Float]
    let enc0Weight: [Float]
    let enc0Bias: [Float]
    let enc1Weight: [Float]
    let enc1Bias: [Float]
    let enc2Weight: [Float]
    let enc2Bias: [Float]
    let enc3Weight: [Float]
    let enc3Bias: [Float]
    let rnnIHWeight: [Float]
    let rnnHHWeight: [Float]
    let rnnBiasTotal: [Float]
    let decWeight: [Float]
    let decBias: Float

    init(contentsOf url: URL) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count == Self.expectedByteCount else {
            throw AISubtitleError.audioExtractionFailed
        }
        guard data.prefix(4) == Data([0x53, 0x56, 0x41, 0x44]) else {
            throw AISubtitleError.audioExtractionFailed
        }

        let version = Self.readUInt32LE(data, at: 4)
        let tensorCount = Self.readUInt32LE(data, at: 8)
        guard version == 1, tensorCount == 15 else {
            throw AISubtitleError.audioExtractionFailed
        }

        var floats = [Float](repeating: 0, count: Self.expectedFloatCount)
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            let payload = base.advanced(by: Self.headerByteCount)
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

private final class SileroVADSession {
    private let weights: SileroVADWeights

    private var context = [Float](repeating: 0, count: SileroVADEngine.contextSampleCount)
    private var hidden = [Float](repeating: 0, count: 128)
    private var cell = [Float](repeating: 0, count: 128)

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

        let tailOffset = windowCount - contextCount
        for i in 0..<contextCount {
            context[i] = padded[contextCount + tailOffset + i]
        }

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
                    guard let bAddr = basis.baseAddress, let xAddr = xPtr.baseAddress, let sAddr = specPtr.baseAddress else { return }
                    vDSP_mmul(bAddr, 1, xAddr, 1, sAddr, 1, 258, 4, 256)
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

        weights.rnnIHWeight.withUnsafeBufferPointer { ihPtr in
            enc3Out.withUnsafeBufferPointer { featPtr in
                gatesIH.withUnsafeMutableBufferPointer { outPtr in
                    guard let ih = ihPtr.baseAddress, let feat = featPtr.baseAddress, let out = outPtr.baseAddress else { return }
                    vDSP_mmul(ih, 1, feat, 1, out, 1, 512, 1, 128)
                }
            }
        }
        weights.rnnHHWeight.withUnsafeBufferPointer { hhPtr in
            hidden.withUnsafeBufferPointer { hPtr in
                gatesHH.withUnsafeMutableBufferPointer { outPtr in
                    guard let hh = hhPtr.baseAddress, let hid = hPtr.baseAddress, let out = outPtr.baseAddress else { return }
                    vDSP_mmul(hh, 1, hid, 1, out, 1, 512, 1, 128)
                }
            }
        }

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
                    guard let w = wPtr.baseAddress, let col = colPtr.baseAddress, let out = outPtr.baseAddress else { return }
                    vDSP_mmul(w, 1, col, 1, out, 1, vDSP_Length(outC), vDSP_Length(outT), vDSP_Length(rowsK))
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
