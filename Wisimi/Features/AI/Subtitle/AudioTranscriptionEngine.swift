// swiftlint:disable file_length
// Phase 3 refactor target
import AVFoundation
import CoreMedia
import Foundation
import Speech

nonisolated enum AISubtitleError: LocalizedError, Equatable {
    case missingAudioFile
    case speechUnavailableOnDevice
    case unsupportedLanguage(String)
    case speechAssetDownloadFailed(String)
    case transcriptionFailed(String)
    case audioExtractionFailed
    case noSpeechDetected
    case missingExistingSubtitle
    case existingSubtitleUnreadable
    case translationLanguagePackMissing(String)
    case openRouterTokenMissing
    case openRouterInvalidCredential
    case openRouterInsufficientCredit
    case openRouterRateLimited
    case translationFailed(String)
    case multimodalChunkFailed(chunkIndex: Int, totalChunks: Int, reason: String)

    var errorDescription: String? {
        switch self {
        case .missingAudioFile:
            "找不到本地音频文件，请确认文件未被移除。"
        case .speechUnavailableOnDevice:
            "当前设备暂不支持离线语音识别。"
        case .unsupportedLanguage(let name):
            "暂不支持识别「\(name)」语音。"
        case .speechAssetDownloadFailed(let detail):
            "离线语音模型准备失败：\(detail)"
        case .transcriptionFailed(let detail):
            "离线语音识别失败：\(detail)"
        case .audioExtractionFailed:
            "无法提取音轨进行字幕识别。"
        case .noSpeechDetected:
            "未识别到有效人声对白，可能为纯声效或音量过低。"
        case .missingExistingSubtitle:
            "找不到该音轨的原配字幕文件。"
        case .existingSubtitleUnreadable:
            "原配字幕文件无法解析。"
        case .translationLanguagePackMissing(let name):
            "系统离线「\(name) → 中文」语言包尚未下载，请在系统「设置 > App > 翻译」中下载，或改用 OpenRouter AI 润色。"
        case .openRouterTokenMissing:
            "尚未配置 OpenRouter API Key，请先在「AI 设置」中配置或改用系统离线翻译。"
        case .openRouterInvalidCredential:
            "OpenRouter API Key 无效，请在「AI 设置」中重新配置。"
        case .openRouterInsufficientCredit:
            "OpenRouter 账户额度不足，请充值或改用系统离线翻译。"
        case .openRouterRateLimited:
            "OpenRouter 请求过于频繁，请稍后重试。"
        case .translationFailed(let detail):
            "字幕翻译失败：\(detail)"
        case .multimodalChunkFailed(let chunkIndex, let totalChunks, let reason):
            "第 \(chunkIndex)/\(totalChunks) 段生成失败：\(reason)（已保存此前进度，可切换模型后点击继续）"
        }
    }
}

nonisolated protocol AudioTranscriptionProviding: Sendable {
    func transcribe(
        audioURL: URL,
        language: AISubtitleLanguage,
        modelID: String?,
        checkpoint: AISubtitleChunkCheckpoint?,
        onCheckpoint: @escaping @Sendable (AISubtitleChunkCheckpoint) async -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> [SubtitleLine]
}

nonisolated extension AudioTranscriptionProviding {
    func transcribe(
        audioURL: URL,
        language: AISubtitleLanguage,
        modelID: String? = nil,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> [SubtitleLine] {
        try await transcribe(
            audioURL: audioURL,
            language: language,
            modelID: modelID,
            checkpoint: nil,
            onCheckpoint: { _ in },
            onProgress: onProgress
        )
    }
}

nonisolated enum SubtitlePostProcessor {
    static let maxMergeGap: TimeInterval = 0.45
    static let maxCueDuration: TimeInterval = 6.0
    static let maxCueCharacters = 28
    static let minCueDuration: TimeInterval = 0.3

    static func process(_ rawLines: [SubtitleLine]) -> [SubtitleLine] {
        let cleaned = rawLines.compactMap { line -> SubtitleLine? in
            let text = normalizeWhitespace(line.originalText)
            guard isMeaningfulText(text) else { return nil }
            let start = max(0, line.start)
            let end = max(start + minCueDuration, line.end)
            return SubtitleLine(id: line.id, start: start, end: end, originalText: text, translatedText: line.translatedText)
        }
        .sorted { ($0.start, $0.end) < ($1.start, $1.end) }

        let deduplicated = filterRepetitionHallucinations(cleaned)
        let merged = mergeShortFragments(deduplicated)
        return SubtitleCueSegmenter.splitLongCues(
            merged,
            maxCJKCharacters: maxCueCharacters,
            maxDuration: maxCueDuration
        )
    }

    static func normalizeWhitespace(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isMeaningfulText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let stripped = trimmed.unicodeScalars.filter {
            !CharacterSet.punctuationCharacters.contains($0) &&
            !CharacterSet.symbols.contains($0) &&
            !CharacterSet.whitespacesAndNewlines.contains($0)
        }
        return !stripped.isEmpty
    }

    static func filterRepetitionHallucinations(_ lines: [SubtitleLine]) -> [SubtitleLine] {
        guard !lines.isEmpty else { return [] }
        var result: [SubtitleLine] = []
        var run: [SubtitleLine] = []
        var runKey = ""

        func flushRun() {
            if run.count < 4 {
                result.append(contentsOf: run)
            }
            run.removeAll(keepingCapacity: true)
        }

        for line in lines {
            if hasExcessiveInternalRepetition(line.originalText) {
                continue
            }
            let key = comparisonKey(line.originalText)
            if key == runKey, !key.isEmpty {
                run.append(line)
            } else {
                flushRun()
                runKey = key
                run = [line]
            }
        }
        flushRun()
        return result
    }

    static func mergeShortFragments(_ lines: [SubtitleLine]) -> [SubtitleLine] {
        guard !lines.isEmpty else { return [] }
        var merged: [SubtitleLine] = []
        var current = lines[0]

        for next in lines.dropFirst() {
            let gap = next.start - current.end
            let combinedDuration = max(next.end, current.end) - current.start
            let joined = joinFragments(current.originalText, next.originalText)
            let endsWithSentenceStop = current.originalText.last.map { "。！？.!?".contains($0) } ?? false

            if !endsWithSentenceStop,
               gap <= maxMergeGap,
               combinedDuration <= maxCueDuration,
               joined.count <= maxCueCharacters {
                current = SubtitleLine(
                    start: current.start,
                    end: max(current.end, next.end),
                    text: joined
                )
            } else {
                merged.append(current)
                current = next
            }
        }
        merged.append(current)
        return merged
    }

    private static func joinFragments(_ first: String, _ second: String) -> String {
        guard let firstLast = first.unicodeScalars.last, let secondFirst = second.unicodeScalars.first else {
            return first + second
        }
        if firstLast.isASCII && secondFirst.isASCII {
            return "\(first) \(second)"
        }
        return first + second
    }

    private static func comparisonKey(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter {
            !CharacterSet.punctuationCharacters.contains($0) &&
            !CharacterSet.symbols.contains($0) &&
            !CharacterSet.whitespacesAndNewlines.contains($0)
        })
    }

    private static func hasExcessiveInternalRepetition(_ text: String) -> Bool {
        let chars = Array(text.replacingOccurrences(of: " ", with: ""))
        guard chars.count >= 12 else { return false }
        var consecutive = 1
        for index in 1..<chars.count {
            if chars[index] == chars[index - 1] {
                consecutive += 1
                if consecutive >= 8 { return true }
            } else {
                consecutive = 1
            }
        }
        return false
    }
}

nonisolated struct WordLevelSpeechToken: Codable, Equatable, Sendable {
    let start: TimeInterval
    let end: TimeInterval
    let text: String
    let romaji: String
    let hiragana: String
    let confidence: Double?
}

nonisolated protocol WordLevelSpeechProviding: Sendable {
    func extractWordTokens(audioURL: URL, language: AISubtitleLanguage) async throws -> [WordLevelSpeechToken]
}

nonisolated enum JapanesePhoneticTokenizer {
    struct TokenSpan: Equatable, Sendable {
        let range: NSRange
        let text: String
        let romaji: String
        let hiragana: String
    }

    static func tokenizeWithRanges(_ text: String) -> [TokenSpan] {
        let nsText = text as NSString
        guard nsText.length > 0 else { return [] }
        let cfText = text as CFString
        let fullRange = CFRangeMake(0, CFStringGetLength(cfText))
        let tokenizer = CFStringTokenizerCreate(
            kCFAllocatorDefault,
            cfText,
            fullRange,
            kCFStringTokenizerUnitWord,
            Locale(identifier: "ja-JP") as CFLocale
        )

        var output: [TokenSpan] = []
        var tokenType = CFStringTokenizerAdvanceToNextToken(tokenizer)
        while tokenType != [] {
            let tokenRange = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            let nsRange = NSRange(location: tokenRange.location, length: tokenRange.length)
            let sub = nsText.substring(with: nsRange)

            let rawLatin: String
            if let latin = CFStringTokenizerCopyCurrentTokenAttribute(
                tokenizer,
                kCFStringTokenizerAttributeLatinTranscription
            ) as? String {
                rawLatin = latin
            } else {
                let mutable = NSMutableString(string: sub)
                CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
                CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
                rawLatin = mutable as String
            }

            let mutableRomaji = NSMutableString(string: rawLatin.lowercased())
            CFStringTransform(mutableRomaji, nil, kCFStringTransformStripCombiningMarks, false)
            let romaji = (mutableRomaji as String)
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
                .joined()

            let mutableHira = NSMutableString(string: romaji)
            CFStringTransform(mutableHira, nil, kCFStringTransformLatinHiragana, false)
            let hiragana = mutableHira as String

            if !romaji.isEmpty {
                output.append(TokenSpan(range: nsRange, text: sub, romaji: romaji, hiragana: hiragana))
            }
            tokenType = CFStringTokenizerAdvanceToNextToken(tokenizer)
        }
        return output
    }

    static func normalizedPhoneticKey(for text: String, language: AISubtitleLanguage) -> String {
        let stripped = stripParentheticalTags(text)
        guard !stripped.isEmpty else { return "" }
        switch language {
        case .auto, .japanese, .chinese:
            return tokenizeWithRanges(stripped).map(\.romaji).joined()
        case .english, .korean:
            let mutable = NSMutableString(string: stripped.lowercased())
            CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
            CFStringTransform(mutable, nil, kCFStringTransformStripCombiningMarks, false)
            return (mutable as String)
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
                .joined()
        }
    }

    static func stripParentheticalTags(_ text: String) -> String {
        let pattern = #"（[^）]{1,14}）|\([^)]{1,14}\)"#
        let cleaned = text.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        return SubtitlePostProcessor.normalizeWhitespace(cleaned)
    }
}

nonisolated struct AppleSpeechTranscriber: AudioTranscriptionProviding, WordLevelSpeechProviding {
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
        let targetFormat = Self.resolvedPCMFormat(from: preferredFormat)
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
            try await analyzer.prepareToAnalyze(in: targetFormat)
            _ = try await analyzer.analyzeSequence(inputSequence)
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
        onCheckpoint: @escaping @Sendable (AISubtitleChunkCheckpoint) async -> Void = { _ in },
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
        let targetFormat = Self.resolvedPCMFormat(from: preferredFormat)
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
                translateToChinese: false
            )
            await onCheckpoint(updatedCheckpoint)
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
            try await analyzer.prepareToAnalyze(in: targetFormat)
            _ = try await analyzer.analyzeSequence(inputSequence)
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

    private static func resolvedPCMFormat(from preferred: AVAudioFormat?) -> AVAudioFormat {
        if let preferred {
            switch preferred.commonFormat {
            case .pcmFormatInt16, .pcmFormatInt32, .pcmFormatFloat32:
                return preferred
            default:
                break
            }
        }
        return AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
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

nonisolated final class PCMReaderBox: @unchecked Sendable {
    let reader: AVAssetReader
    let output: AVAssetReaderTrackOutput
    private var anchorTimestamp: CMTime?

    init(reader: AVAssetReader, output: AVAssetReaderTrackOutput) {
        self.reader = reader
        self.output = output
    }

    func relativeTimestamp(from presentationTimestamp: CMTime) -> CMTime {
        if anchorTimestamp == nil, presentationTimestamp.isValid, presentationTimestamp.isNumeric {
            anchorTimestamp = presentationTimestamp
        }
        guard let anchorTimestamp else { return presentationTimestamp }
        let delta = CMTimeSubtract(presentationTimestamp, anchorTimestamp)
        return delta.seconds >= 0 ? delta : .zero
    }

    func resolvedStartOffset(fallback: TimeInterval) -> TimeInterval {
        guard let anchorTimestamp, anchorTimestamp.isNumeric else { return fallback }
        let sec = anchorTimestamp.seconds
        return (sec.isFinite && sec >= 0) ? sec : fallback
    }
}
