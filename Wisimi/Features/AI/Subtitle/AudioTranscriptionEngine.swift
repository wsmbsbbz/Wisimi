import AVFoundation
import CoreMedia
import Foundation
import Speech
import WisimiCore

nonisolated struct AppleSpeechTranscriber: AudioTranscriptionProviding {
    typealias ChunkScanner = @Sendable (URL) async throws -> ScannedAudioPlan

    private let scanWindows: ChunkScanner

    init(scanWindows: ChunkScanner? = nil) {
        self.scanWindows = scanWindows ?? { url in
            try await AcousticChunker.scanAudioWindows(from: url)
        }
    }

    func extractWordTokens(audioURL: URL, language: AISubtitleLanguage) async throws -> [WordLevelSpeechToken] {
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            throw AISubtitleError.missingAudioFile
        }
        guard SpeechTranscriber.isAvailable else {
            throw AISubtitleError.speechUnavailableOnDevice
        }
        guard let resolvedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: language.speechLocale) else {
            throw AISubtitleError.unsupportedLanguage(language.shortName)
        }

        let probeTranscriber = SpeechTranscriber(
            locale: resolvedLocale,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: [.audioTimeRange, .transcriptionConfidence]
        )
        try await ensureAssetsInstalled(for: probeTranscriber, locale: resolvedLocale)
        try Task.checkCancellation()

        let preferredFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [probeTranscriber])
        let targetFormat = try Self.resolvedPCMFormat(from: preferredFormat)
        let (inputSequence, _) = try await Self.makePCMInputSequence(for: audioURL, format: targetFormat, window: nil)

        let transcriber = SpeechTranscriber(
            locale: resolvedLocale,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: [.audioTimeRange, .transcriptionConfidence]
        )
        let analyzer = SpeechAnalyzer(modules: [transcriber])

        let collectorTask = Task<[WordLevelSpeechToken], Error> {
            var collected: [WordLevelSpeechToken] = []
            for try await result in transcriber.results {
                try Task.checkCancellation()
                let segText = String(result.text.characters)
                var runSpans: [(range: NSRange, start: TimeInterval, end: TimeInterval, confidence: Double?)] = []
                var utf16Cursor = 0
                for run in result.text.runs {
                    let utf16Len = result.text[run.range].utf16.count
                    let nsRange = NSRange(location: utf16Cursor, length: utf16Len)
                    utf16Cursor += utf16Len
                    if let tr = run.audioTimeRange {
                        let s = tr.start.seconds
                        let e = tr.end.seconds
                        if s.isFinite, e.isFinite {
                            runSpans.append((
                                range: nsRange,
                                start: max(0, s),
                                end: max(s, e),
                                confidence: run.transcriptionConfidence.map { Double($0) }
                            ))
                        }
                    }
                }

                let wordSpans = JapanesePhoneticTokenizer.tokenizeWithRanges(segText)
                for wt in wordSpans {
                    let wtEnd = wt.range.location + wt.range.length
                    let overlapping = runSpans.filter { span in
                        let sEnd = span.range.location + span.range.length
                        return span.range.location < wtEnd && sEnd > wt.range.location
                    }
                    guard let minS = overlapping.map(\.start).min(),
                          let maxE = overlapping.map(\.end).max() else {
                        continue
                    }
                    // Clamp leading-silence inflation that SpeechTranscriber folds into the first word after a pause.
                    let maxWordDuration = max(0.45, 0.14 * Double(wt.romaji.count))
                    let clampedStart = (maxE - minS > maxWordDuration) ? max(minS, maxE - maxWordDuration) : minS
                    let confs = overlapping.compactMap(\.confidence)
                    let avgConf = confs.isEmpty ? nil : confs.reduce(0, +) / Double(confs.count)
                    collected.append(
                        WordLevelSpeechToken(
                            start: clampedStart,
                            end: max(clampedStart + 0.02, maxE),
                            text: wt.text,
                            romaji: wt.romaji,
                            hiragana: wt.hiragana,
                            confidence: avgConf
                        )
                    )
                }
            }
            return collected
        }

        do {
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await analyzer.prepareToAnalyze(in: targetFormat)
                _ = try await analyzer.analyzeSequence(inputSequence)
                try Task.checkCancellation()
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                let rawTokens = try await collectorTask.value
                let baseOffset = inputSequence.resolvedStartOffset(fallback: 0)
                return rawTokens.map { token in
                    WordLevelSpeechToken(
                        start: baseOffset + token.start,
                        end: baseOffset + token.end,
                        text: token.text,
                        romaji: token.romaji,
                        hiragana: token.hiragana,
                        confidence: token.confidence
                    )
                }
            } onCancel: {
                collectorTask.cancel()
                Task { await analyzer.cancelAndFinishNow() }
            }
        } catch is CancellationError {
            collectorTask.cancel()
            await analyzer.cancelAndFinishNow()
            throw CancellationError()
        } catch let error as AISubtitleError {
            collectorTask.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        } catch {
            collectorTask.cancel()
            await analyzer.cancelAndFinishNow()
            throw AISubtitleError.transcriptionFailed(error.localizedDescription)
        }
    }

    func transcribe(
        audioURL: URL,
        language: AISubtitleLanguage,
        modelID: String? = nil,
        checkpoint: AISubtitleChunkCheckpoint? = nil,
        onCheckpoint: @escaping @Sendable (AISubtitleChunkCheckpoint) async throws -> Void = { _ in },
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> [SubtitleLine] {
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            throw AISubtitleError.missingAudioFile
        }
        guard SpeechTranscriber.isAvailable else {
            throw AISubtitleError.speechUnavailableOnDevice
        }
        guard let resolvedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: language.speechLocale) else {
            throw AISubtitleError.unsupportedLanguage(language.shortName)
        }

        let probeTranscriber = SpeechTranscriber(
            locale: resolvedLocale,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: [.audioTimeRange]
        )

        try await ensureAssetsInstalled(for: probeTranscriber, locale: resolvedLocale)
        try Task.checkCancellation()

        let preferredFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [probeTranscriber])
        let targetFormat = try Self.resolvedPCMFormat(from: preferredFormat)
        let windows = try await scanWindows(audioURL).windows
        guard !windows.isEmpty else {
            throw AISubtitleError.audioExtractionFailed
        }

        let startIndex: Int
        var accumulated: [SubtitleLine]
        if let resumable = checkpoint?.resumableState(totalChunkCount: windows.count, translateToChinese: false) {
            startIndex = resumable.startIndex
            accumulated = resumable.lines
            onProgress(0.05 + 0.90 * (Double(startIndex) / Double(windows.count)))
        } else {
            startIndex = 0
            accumulated = []
        }

        for index in startIndex..<windows.count {
            try Task.checkCancellation()
            let window = windows[index]
            let windowLines = try await transcribeWindow(
                audioURL: audioURL,
                window: window,
                windowIndex: index,
                totalWindows: windows.count,
                locale: resolvedLocale,
                targetFormat: targetFormat,
                onProgress: onProgress
            )

            if window.overlapLeadSeconds > 0, !accumulated.isEmpty {
                let boundaryTime = window.startOffset + window.overlapLeadSeconds * 0.5
                accumulated = SubtitleCueSegmenter.deduplicateOverlap(
                    previous: accumulated,
                    incoming: windowLines,
                    boundaryTime: boundaryTime,
                    overlapSeconds: window.overlapLeadSeconds
                )
            } else {
                accumulated.append(contentsOf: windowLines)
            }

            let updatedCheckpoint = AISubtitleChunkCheckpoint(
                completedChunkCount: index + 1,
                totalChunkCount: windows.count,
                accumulatedLines: accumulated,
                translateToChinese: false,
                coveredUntil: window.endOffset
            )
            try await onCheckpoint(updatedCheckpoint)
            onProgress(min(0.95, 0.05 + 0.90 * (Double(index + 1) / Double(windows.count))))
        }

        onProgress(1.0)
        let processed = SubtitlePostProcessor.process(accumulated)
        guard !processed.isEmpty else {
            throw AISubtitleError.noSpeechDetected
        }
        return processed
    }

    private func transcribeWindow(
        audioURL: URL,
        window: PlannedAudioWindow,
        windowIndex: Int,
        totalWindows: Int,
        locale: Locale,
        targetFormat: AVAudioFormat,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> [SubtitleLine] {
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: [.audioTimeRange]
        )
        let (inputSequence, windowDuration) = try await Self.makePCMInputSequence(
            for: audioURL,
            format: targetFormat,
            window: window
        )

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let collectorTask = Task<[SubtitleLine], Error> {
            var collected: [SubtitleLine] = []
            for try await result in transcriber.results {
                try Task.checkCancellation()
                let text = String(result.text.characters)
                let start = result.range.start.seconds
                let end = result.range.end.seconds
                if start.isFinite, end.isFinite {
                    collected.append(SubtitleLine(start: max(0, start), end: max(start + 0.3, end), text: text))
                    let inWindow = min(1.0, max(0.0, end / max(1.0, windowDuration)))
                    let overall = (Double(windowIndex) + inWindow) / Double(totalWindows)
                    onProgress(min(0.95, max(0.05, 0.05 + overall * 0.90)))
                }
            }
            return collected
        }

        do {
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await analyzer.prepareToAnalyze(in: targetFormat)
                _ = try await analyzer.analyzeSequence(inputSequence)
                try Task.checkCancellation()
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                let rawLines = try await collectorTask.value
                let baseOffset = inputSequence.resolvedStartOffset(fallback: window.startOffset)
                return rawLines.map { line in
                    SubtitleLine(
                        id: line.id,
                        start: baseOffset + line.start,
                        end: baseOffset + line.end,
                        originalText: line.originalText,
                        translatedText: line.translatedText
                    )
                }
            } onCancel: {
                collectorTask.cancel()
                Task { await analyzer.cancelAndFinishNow() }
            }
        } catch is CancellationError {
            collectorTask.cancel()
            await analyzer.cancelAndFinishNow()
            throw CancellationError()
        } catch let error as AISubtitleError {
            collectorTask.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        } catch {
            collectorTask.cancel()
            await analyzer.cancelAndFinishNow()
            throw AISubtitleError.transcriptionFailed(error.localizedDescription)
        }
    }

    private func ensureAssetsInstalled(for transcriber: SpeechTranscriber, locale: Locale) async throws {
        let status = await AssetInventory.status(forModules: [transcriber])
        switch status {
        case .installed:
            return
        case .unsupported:
            throw AISubtitleError.unsupportedLanguage(locale.identifier)
        case .supported, .downloading:
            do {
                _ = try? await AssetInventory.reserve(locale: locale)
                if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                    try await request.downloadAndInstall()
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw AISubtitleError.speechAssetDownloadFailed(error.localizedDescription)
            }
        @unknown default:
            throw AISubtitleError.speechUnavailableOnDevice
        }
    }

    private static func resolvedPCMFormat(from preferred: AVAudioFormat?) throws -> AVAudioFormat {
        if let preferred {
            switch preferred.commonFormat {
            case .pcmFormatInt16, .pcmFormatInt32, .pcmFormatFloat32:
                return preferred
            default:
                break
            }
        }
        guard let fallback = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: true
        ) else {
            throw AISubtitleError.audioExtractionFailed
        }
        return fallback
    }

    static func pcmOutputSettings(for format: AVAudioFormat) -> [String: Any] {
        let bitDepth: Int
        let isFloat: Bool
        switch format.commonFormat {
        case .pcmFormatFloat32:
            bitDepth = 32
            isFloat = true
        case .pcmFormatInt32:
            bitDepth = 32
            isFloat = false
        default:
            bitDepth = 16
            isFloat = false
        }
        return [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: Int(format.channelCount),
            AVLinearPCMBitDepthKey: bitDepth,
            AVLinearPCMIsFloatKey: isFloat,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: !format.isInterleaved
        ]
    }

    static func makePCMInputSequence(
        for url: URL,
        format: AVAudioFormat,
        window: PlannedAudioWindow? = nil
    ) async throws -> (
        sequence: PCMAnalyzerInputSequence,
        durationSeconds: Double
    ) {
        let asset = AVURLAsset(url: url)
        let loadedDuration = (try? await asset.load(.duration).seconds) ?? 0
        let durationSeconds: Double
        if let window {
            durationSeconds = max(1, window.duration)
        } else {
            durationSeconds = (loadedDuration.isFinite && loadedDuration > 0) ? loadedDuration : 1
        }
        guard let audioTrack = try? await asset.loadTracks(withMediaType: .audio).first else {
            throw AISubtitleError.audioExtractionFailed
        }

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw AISubtitleError.audioExtractionFailed
        }

        if let window {
            let start = CMTime(seconds: max(0, window.startOffset), preferredTimescale: 48_000)
            let dur = CMTime(seconds: max(0.1, window.duration), preferredTimescale: 48_000)
            reader.timeRange = CMTimeRange(start: start, duration: dur)
        }

        let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: pcmOutputSettings(for: format))
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw AISubtitleError.audioExtractionFailed
        }
        reader.add(output)
        guard reader.startReading() else {
            throw AISubtitleError.audioExtractionFailed
        }

        let box = PCMReaderBox(reader: reader, output: output)
        return (PCMAnalyzerInputSequence(box: box, format: format), durationSeconds)
    }
}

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
                    try PCMReaderBox.validateReaderCompletion(
                        isCancelled: Task.isCancelled,
                        status: box.reader.status
                    )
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
