import Foundation
import OSLog
import WisimiCore

nonisolated struct AISubtitleWorkContext: Codable, Equatable, Sendable {
    let workTitle: String
    let trackTitle: String

    // TODO: Inject work tags, circle/CV metadata, cover/character artwork, Read me, and bundled script TXT/PDF in a future iteration.
}

nonisolated protocol MultimodalSubtitleProviding: Sendable {
    func generateSubtitles(
        audioURL: URL,
        language: AISubtitleLanguage,
        translateToChinese: Bool,
        options: AIMultimodalSubtitleOptions,
        context: AISubtitleWorkContext,
        checkpoint: AISubtitleChunkCheckpoint?,
        onCheckpoint: @escaping @Sendable (AISubtitleChunkCheckpoint) async -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> [SubtitleLine]
}

nonisolated final class OpenRouterMultimodalSubtitleEngine: MultimodalSubtitleProviding, @unchecked Sendable {
    typealias ChunkScanner = @Sendable (URL) async throws -> ScannedAudioPlan
    typealias ChunkEncoder = @Sendable (URL, PlannedAudioWindow, Int) async throws -> EncodedAudioChunk
    typealias WordTokenExtractor = @Sendable (URL, AISubtitleLanguage) async throws -> [WordLevelSpeechToken]

    static let systemPrompt = """
    You are an expert ASMR and audio drama subtitle transcriber and translator.
    Listen carefully to the provided audio clip and produce accurate, natural, well-paced subtitle cues.

    Rules:
    1. Transcription accuracy: Transcribe spoken dialogue faithfully in the original language. Preserve character names, honorifics, and tone.
    2. ASMR hygiene (anti-pollution):
       - Filter out incidental breaths, mic rubbing, background SFX, and repetitive filler sounds.
       - Only include brief parenthetical atmosphere tags such as （吐息）, （轻笑）, （喘息） at clear pauses or emotional/speaker transitions—never spam them.
       - Translate in-dialogue onomatopoeia idiomatically into natural, sensory-appropriate Simplified Chinese (e.g. くるくる → 轻轻打转, カリカリ → 轻刮, どろーっと → 粘稠地), avoiding awkward phonetic transliteration.
    3. Subtitle pacing for mobile screens:
       - Split natural clauses and breath pauses into concise 1-2 line cues (roughly 6-24 CJK characters or 1.5-5.5 seconds per cue).
       - Never merge multiple sentences or long monologues into one giant block.
    4. Timestamps:
       - Output `start` and `end` in seconds relative to the start of THIS audio clip (0.0 to clip duration).
       - Timestamps must be strictly monotonic (`start < end`, next `start >= previous start`) and closely aligned to when each line is actually spoken. Do NOT skip the end of the clip.
    5. Style & fidelity:
       - Apply the requested Chinese translation style while staying faithful to the speaker's actual tone, intimacy, and character voice heard in the audio.
       - Transcribe and translate all spoken dialogue faithfully as instructed without omitting lines.
    6. Output strictly valid JSON matching the required schema with no extra commentary.
    """

    private static let endpoint = URL(string: "https://openrouter.ai/api/v1/chat/completions")!

    private let session: URLSession
    private let tokenProvider: @Sendable () async throws -> String?
    private let scanWindows: ChunkScanner
    private let encodeChunk: ChunkEncoder
    private let extractWordTokens: WordTokenExtractor

    init(
        session: URLSession = AISubtitleNetworkSession.openRouterSession,
        tokenProvider: (@Sendable () async throws -> String?)? = nil,
        scanWindows: ChunkScanner? = nil,
        encodeChunk: ChunkEncoder? = nil,
        extractWordTokens: WordTokenExtractor? = nil
    ) {
        self.session = session
        self.tokenProvider = tokenProvider ?? { try await MainActor.run { try OpenRouterAccountStore.shared.token() } }
        self.scanWindows = scanWindows ?? { url in
            try await AcousticChunker.scanAudioWindows(from: url)
        }
        self.encodeChunk = encodeChunk ?? { url, window, totalCount in
            try await AcousticChunker.encodeM4AChunk(from: url, window: window, totalCount: totalCount)
        }
        self.extractWordTokens = extractWordTokens ?? { url, language in
            try await AppleSpeechTranscriber().extractWordTokens(audioURL: url, language: language)
        }
    }

    func generateSubtitles(
        audioURL: URL,
        language: AISubtitleLanguage,
        translateToChinese: Bool,
        options: AIMultimodalSubtitleOptions,
        context: AISubtitleWorkContext,
        checkpoint: AISubtitleChunkCheckpoint?,
        onCheckpoint: @escaping @Sendable (AISubtitleChunkCheckpoint) async -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> [SubtitleLine] {
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            throw AISubtitleError.missingAudioFile
        }
        guard let credential = try await tokenProvider(),
              !credential.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AISubtitleError.openRouterTokenMissing
        }

        let effectiveOptions = options.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? AIMultimodalSubtitleOptions.default
            : options

        onProgress(0.04)
        let scanPlan = try await scanWindows(audioURL)
        let windows = scanPlan.windows
        guard !windows.isEmpty else {
            throw AISubtitleError.audioExtractionFailed
        }

        let wordTokenExtractor = self.extractWordTokens
        async let wordTokensTask: [WordLevelSpeechToken] = {
            (try? await wordTokenExtractor(audioURL, language)) ?? []
        }()

        let startIndex: Int
        var accumulated: [SubtitleLine]
        if let resumable = checkpoint?.resumableState(totalChunkCount: windows.count, translateToChinese: translateToChinese) {
            startIndex = resumable.startIndex
            accumulated = resumable.lines
            onProgress(0.08 + 0.88 * (Double(startIndex) / Double(windows.count)))
        } else {
            startIndex = 0
            accumulated = []
        }

        for index in startIndex..<windows.count {
            try Task.checkCancellation()
            let window = windows[index]
            let chunk = try await encodeChunk(audioURL, window, windows.count)
            try Task.checkCancellation()

            let previousTail = Array(accumulated.suffix(3))
            let request = try Self.makeRequest(
                chunk: chunk,
                language: language,
                translateToChinese: translateToChinese,
                options: effectiveOptions,
                context: context,
                previousCues: previousTail,
                credential: credential
            )

            let rawLines = try await performRequest(
                request,
                chunkIndex: index + 1,
                totalChunks: windows.count,
                chunkDuration: chunk.duration,
                chunkByteCount: chunk.m4aData.count,
                modelID: effectiveOptions.modelID,
                translateToChinese: translateToChinese
            )

            let normalized = Self.normalizeChunkCues(rawLines, chunk: chunk)
            let vadAligned = HybridSubtitleAligner.dpVADAlignChunk(
                normalized,
                vadIntervals: chunk.speechIntervals,
                chunkOffset: chunk.startOffset
            )

            if chunk.overlapLeadSeconds > 0, !accumulated.isEmpty {
                let boundaryTime = chunk.startOffset + chunk.overlapLeadSeconds * 0.5
                accumulated = SubtitleCueSegmenter.deduplicateOverlap(
                    previous: accumulated,
                    incoming: vadAligned,
                    boundaryTime: boundaryTime,
                    overlapSeconds: chunk.overlapLeadSeconds
                )
            } else {
                accumulated.append(contentsOf: vadAligned)
            }

            let updatedCheckpoint = AISubtitleChunkCheckpoint(
                completedChunkCount: index + 1,
                totalChunkCount: windows.count,
                accumulatedLines: accumulated,
                translateToChinese: translateToChinese
            )
            await onCheckpoint(updatedCheckpoint)

            let fraction = 0.08 + 0.86 * (Double(index + 1) / Double(windows.count))
            onProgress(min(0.94, fraction))
        }

        let wordTokens = await wordTokensTask
        try Task.checkCancellation()

        let hybridAligned = HybridSubtitleAligner.align(
            cues: accumulated,
            vadFallbackCues: accumulated,
            wordTokens: wordTokens,
            vadSegments: scanPlan.vadSegments,
            language: language
        )
        let segmented = SubtitleCueSegmenter.splitLongCues(
            hybridAligned,
            wordTokens: wordTokens,
            vadSegments: scanPlan.vadSegments
        )

        onProgress(1.0)
        let cleaned = segmented.filter { SubtitlePostProcessor.isMeaningfulText($0.originalText) }
        guard !cleaned.isEmpty else {
            throw AISubtitleError.noSpeechDetected
        }
        return cleaned
    }

    private static let logger = Logger(subsystem: "com.wsmbsbbz.wisimi", category: "AISubtitle")

    private func performRequest(
        _ request: URLRequest,
        chunkIndex: Int,
        totalChunks: Int,
        chunkDuration: TimeInterval,
        chunkByteCount: Int,
        modelID: String,
        translateToChinese: Bool
    ) async throws -> [RawMultimodalCue] {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await AISubtitleNetworkSession.performWithTransientRetry(using: session, request: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Self.logDiagnostic("chunk=\(chunkIndex)/\(totalChunks) model=\(modelID) m4aBytes=\(chunkByteCount) networkError=\(error.localizedDescription)")
            throw AISubtitleError.multimodalChunkFailed(
                chunkIndex: chunkIndex,
                totalChunks: totalChunks,
                reason: error.localizedDescription
            )
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else {
            Self.logDiagnostic("chunk=\(chunkIndex)/\(totalChunks) model=\(modelID) m4aBytes=\(chunkByteCount) nonHTTPResponse")
            throw AISubtitleError.multimodalChunkFailed(
                chunkIndex: chunkIndex,
                totalChunks: totalChunks,
                reason: "无效服务器响应"
            )
        }

        switch http.statusCode {
        case 200..<300:
            break
        case 401:
            Self.logDiagnostic("chunk=\(chunkIndex)/\(totalChunks) model=\(modelID) m4aBytes=\(chunkByteCount) status=401 body=\(Self.responsePreview(data))")
            throw AISubtitleError.openRouterInvalidCredential
        case 402:
            Self.logDiagnostic("chunk=\(chunkIndex)/\(totalChunks) model=\(modelID) m4aBytes=\(chunkByteCount) status=402 body=\(Self.responsePreview(data))")
            throw AISubtitleError.openRouterInsufficientCredit
        case 404:
            Self.logDiagnostic("chunk=\(chunkIndex)/\(totalChunks) model=\(modelID) m4aBytes=\(chunkByteCount) status=404 body=\(Self.responsePreview(data))")
            throw AISubtitleError.multimodalChunkFailed(
                chunkIndex: chunkIndex,
                totalChunks: totalChunks,
                reason: "所选模型不可用或已下线（HTTP 404）"
            )
        case 429:
            Self.logDiagnostic("chunk=\(chunkIndex)/\(totalChunks) model=\(modelID) m4aBytes=\(chunkByteCount) status=429 body=\(Self.responsePreview(data))")
            throw AISubtitleError.openRouterRateLimited
        default:
            Self.logDiagnostic("chunk=\(chunkIndex)/\(totalChunks) model=\(modelID) m4aBytes=\(chunkByteCount) status=\(http.statusCode) body=\(Self.responsePreview(data))")
            let message = Self.extractAPIErrorMessage(from: data) ?? "HTTP \(http.statusCode)"
            throw AISubtitleError.multimodalChunkFailed(
                chunkIndex: chunkIndex,
                totalChunks: totalChunks,
                reason: message
            )
        }

        do {
            let cues = try Self.parseResponse(data: data, chunkDuration: chunkDuration, expectTranslation: translateToChinese)
            Self.logDiagnostic("chunk=\(chunkIndex)/\(totalChunks) model=\(modelID) m4aBytes=\(chunkByteCount) status=\(http.statusCode) cues=\(cues.count)")
            return cues
        } catch let error as AISubtitleError {
            Self.logDiagnostic("chunk=\(chunkIndex)/\(totalChunks) model=\(modelID) m4aBytes=\(chunkByteCount) status=\(http.statusCode) aiError=\(error.localizedDescription) body=\(Self.responsePreview(data))")
            throw error
        } catch {
            Self.logDiagnostic("chunk=\(chunkIndex)/\(totalChunks) model=\(modelID) m4aBytes=\(chunkByteCount) status=\(http.statusCode) parseError=\(error) body=\(Self.responsePreview(data))")
            throw AISubtitleError.multimodalChunkFailed(
                chunkIndex: chunkIndex,
                totalChunks: totalChunks,
                reason: Self.describeParseError(error, chunkIndex: chunkIndex, totalChunks: totalChunks)
            )
        }
    }

    private static func logDiagnostic(_ message: String) {
        let line = "[AISubtitle] \(message)\n"
        fputs(line, stderr)
        logger.notice("\(line, privacy: .public)")
    }

    private static func responsePreview(_ data: Data) -> String {
        let text = String(decoding: data, as: UTF8.self)
        if text.count <= 1200 {
            return text
        }
        return String(text.prefix(1200)) + "...(truncated)"
    }

    static func makeRequest(
        chunk: EncodedAudioChunk,
        language: AISubtitleLanguage,
        translateToChinese: Bool,
        options: AIMultimodalSubtitleOptions,
        context: AISubtitleWorkContext,
        previousCues: [SubtitleLine],
        credential: String
    ) throws -> URLRequest {
        let userText = buildUserPrompt(
            chunk: chunk,
            language: language,
            translateToChinese: translateToChinese,
            style: options.style,
            context: context,
            previousCues: previousCues
        )

        var payload: [String: Any] = [
            "model": options.modelID,
            "temperature": options.temperature,
            "max_tokens": 8192,
            "response_format": responseFormatSchema(includeTranslation: translateToChinese),
            "messages": [
                [
                    "role": "system",
                    "content": systemPrompt
                ],
                [
                    "role": "user",
                    "content": [
                        [
                            "type": "text",
                            "text": userText
                        ],
                        [
                            "type": "input_audio",
                            "input_audio": [
                                "data": chunk.m4aData.base64EncodedString(),
                                "format": "m4a"
                            ]
                        ]
                    ]
                ]
            ]
        ]

        if let effort = options.resolvedReasoningEffort {
            payload["reasoning"] = ["effort": effort]
        }
        if let sort = options.providerSort.apiValue {
            payload["provider"] = ["sort": sort]
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        return request
    }

    static func buildUserPrompt(
        chunk: EncodedAudioChunk,
        language: AISubtitleLanguage,
        translateToChinese: Bool,
        style: AITranslationStylePreset,
        context: AISubtitleWorkContext,
        previousCues: [SubtitleLine]
    ) -> String {
        let taskLine = translateToChinese
            ? "Task: Transcribe the original speech AND translate each cue into Simplified Chinese.\nTranslation style: \(style.promptInstruction)"
            : "Task: Transcribe the spoken speech verbatim in the original language only (no translation needed)."

        let schemaHint = translateToChinese
            ? #"Return strictly valid JSON: {"cues": [{"start": 1.2, "end": 4.5, "orig": "...", "zh": "..."}]}"#
            : #"Return strictly valid JSON: {"cues": [{"start": 1.2, "end": 4.5, "orig": "..."}]}"#

        var lines: [String] = [
            String(format: "Audio clip %d/%d, duration: %.1f seconds.", chunk.index + 1, chunk.totalCount, chunk.duration),
            "Source language hint: \(language.promptHintName).",
            taskLine
        ]

        if !chunk.speechIntervals.isEmpty {
            let formatted = chunk.speechIntervals.prefix(40).map {
                String(format: "[%.2f-%.2f]", $0.start, $0.end)
            }.joined(separator: ", ")
            lines.append("")
            lines.append(
                "Detected voice-activity regions in this clip (seconds relative to clip start): \(formatted). Use these regions as acoustic time anchors so cue `start` and `end` align closely to when speech occurs."
            )
        }

        if !previousCues.isEmpty {
            lines.append("")
            lines.append("Previous lines immediately before this clip (for name/pronoun/tone continuity ONLY — DO NOT repeat them unless spoken again inside this clip):")
            for cue in previousCues {
                if let zh = cue.translatedText, !zh.isEmpty {
                    lines.append("- \(cue.originalText) -> \(zh)")
                } else {
                    lines.append("- \(cue.originalText)")
                }
            }
        }

        if chunk.overlapLeadSeconds > 0 {
            lines.append("")
            lines.append(String(format: "Note: The first %.1f seconds overlap with the previous clip's boundary; transcribe everything spoken naturally and downstream will deduplicate.", chunk.overlapLeadSeconds))
        }

        lines.append("")
        lines.append(schemaHint)
        return lines.joined(separator: "\n")
    }

    static func parseResponse(
        data: Data,
        chunkDuration: TimeInterval,
        expectTranslation: Bool
    ) throws -> [RawMultimodalCue] {
        let decoded = try JSONDecoder().decode(MultimodalCompletionResponse.self, from: data)
        guard let choice = decoded.choices.first else {
            throw MultimodalParseFailure.malformedResponse
        }

        if let finishReason = choice.finishReason?.lowercased(),
           finishReason == "content_filter" || finishReason == "error" {
            var details = ["finish_reason=\(finishReason)"]
            if let native = choice.nativeFinishReason, !native.isEmpty {
                details.append("native=\(native)")
            }
            if let provider = decoded.provider, !provider.isEmpty {
                details.append("provider=\(provider)")
            }
            if let err = choice.error ?? decoded.error {
                let errParts = [err.code, err.message].compactMap { $0 }.filter { !$0.isEmpty }
                if !errParts.isEmpty {
                    details.append("msg=\(errParts.joined(separator: ": "))")
                }
            }
            throw MultimodalParseFailure.blocked(reason: details.joined(separator: ", "))
        }

        let rawContent = choice.message.contentText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawContent.isEmpty else {
            throw MultimodalParseFailure.malformedResponse
        }
        if RefusalDetector.isRefusalText(rawContent) {
            throw MultimodalParseFailure.blocked(reason: "模型返回安全拒答")
        }

        let jsonString = extractJSONObject(from: rawContent)
        let envelope = try JSONDecoder().decode(MultimodalCueEnvelope.self, from: Data(jsonString.utf8))
        let validCues = envelope.cues.filter { !$0.orig.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        if expectTranslation {
            let refused = validCues.contains { cue in
                RefusalDetector.isRefusalText(cue.orig) || cue.zh.map(RefusalDetector.isRefusalText) == true
            }
            if refused {
                throw MultimodalParseFailure.blocked(reason: "字幕译文触发安全拒答")
            }
        }
        return validCues
    }

    static func normalizeChunkCues(_ rawCues: [RawMultimodalCue], chunk: EncodedAudioChunk) -> [SubtitleLine] {
        var result: [SubtitleLine] = []
        result.reserveCapacity(rawCues.count)
        var prevStart: TimeInterval = 0
        let minCue = SubtitleCueSegmenter.minCueDuration

        for (index, cue) in rawCues.enumerated() {
            let orig = SubtitlePostProcessor.normalizeWhitespace(cue.orig)
            guard !orig.isEmpty else { continue }

            let maxStart = max(0, chunk.duration - minCue)
            var localStart = min(max(0, cue.start), maxStart)
            if index > 0, localStart < prevStart + 0.05 {
                localStart = min(prevStart + 0.05, maxStart)
            }
            let localEnd = min(max(localStart + minCue, cue.end), chunk.duration)
            let globalStart = chunk.startOffset + localStart

            if let last = result.last, last.end > globalStart {
                result[result.count - 1] = SubtitleLine(
                    id: last.id,
                    start: last.start,
                    end: max(last.start + minCue, globalStart),
                    originalText: last.originalText,
                    translatedText: last.translatedText
                )
            }

            prevStart = localStart
            let zh = cue.zh.map(SubtitlePostProcessor.normalizeWhitespace)
            result.append(
                SubtitleLine(
                    start: globalStart,
                    end: chunk.startOffset + max(localStart + minCue, localEnd),
                    originalText: orig,
                    translatedText: (zh?.isEmpty == false) ? zh : nil
                )
            )
        }
        return result
    }

    private static func responseFormatSchema(includeTranslation: Bool) -> [String: Any] {
        var itemProperties: [String: Any] = [
            "start": ["type": "number"],
            "end": ["type": "number"],
            "orig": ["type": "string"]
        ]
        var required = ["start", "end", "orig"]
        if includeTranslation {
            itemProperties["zh"] = ["type": "string"]
            required.append("zh")
        }

        return [
            "type": "json_schema",
            "json_schema": [
                "name": includeTranslation ? "bilingual_subtitles" : "original_subtitles",
                "strict": true,
                "schema": [
                    "type": "object",
                    "properties": [
                        "cues": [
                            "type": "array",
                            "items": [
                                "type": "object",
                                "properties": itemProperties,
                                "required": required,
                                "additionalProperties": false
                            ]
                        ]
                    ],
                    "required": ["cues"],
                    "additionalProperties": false
                ]
            ]
        ]
    }

    private static func extractJSONObject(from text: String) -> String {
        if text.hasPrefix("```") {
            let lines = text.components(separatedBy: .newlines)
            let stripped = lines.filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }.joined(separator: "\n")
            if let start = stripped.firstIndex(of: "{"), let end = stripped.lastIndex(of: "}") {
                return String(stripped[start...end])
            }
        }
        if let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}") {
            return String(text[start...end])
        }
        return text
    }

    private static func extractAPIErrorMessage(from data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = json["error"] as? [String: Any],
              let message = error["message"] as? String,
              !message.isEmpty else {
            return nil
        }
        return message
    }

    private static func describeParseError(_ error: Error, chunkIndex: Int, totalChunks: Int) -> String {
        if let parseFailure = error as? MultimodalParseFailure {
            switch parseFailure {
            case .blocked(let detail):
                return "当前模型安全策略拦截或服务端中止（\(detail)）"
            case .malformedResponse:
                return "模型返回内容为空或格式异常"
            }
        }
        return "模型返回 JSON 解析失败"
    }
}

nonisolated struct RawMultimodalCue: Decodable, Sendable {
    let start: Double
    let end: Double
    let orig: String
    let zh: String?
}

nonisolated private enum MultimodalParseFailure: Error {
    case blocked(reason: String)
    case malformedResponse
}

nonisolated private struct MultimodalCueEnvelope: Decodable {
    let cues: [RawMultimodalCue]
}

nonisolated private struct MultimodalCompletionResponse: Decodable {
    struct APIError: Decodable {
        let message: String?
        let code: String?

        enum CodingKeys: String, CodingKey {
            case message
            case code
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            message = try? container.decodeIfPresent(String.self, forKey: .message)
            if let codeStr = try? container.decodeIfPresent(String.self, forKey: .code) {
                code = codeStr
            } else if let codeInt = try? container.decodeIfPresent(Int.self, forKey: .code) {
                code = String(codeInt)
            } else {
                code = nil
            }
        }
    }

    struct Choice: Decodable {
        struct Message: Decodable {
            let content: ContentValue?

            enum ContentValue: Decodable {
                case string(String)
                case parts([Part])

                struct Part: Decodable {
                    let text: String?
                }

                init(from decoder: Decoder) throws {
                    let container = try decoder.singleValueContainer()
                    if let str = try? container.decode(String.self) {
                        self = .string(str)
                    } else if let parts = try? container.decode([Part].self) {
                        self = .parts(parts)
                    } else {
                        self = .string("")
                    }
                }
            }

            var contentText: String {
                switch content {
                case .string(let value): value
                case .parts(let parts): parts.compactMap(\.text).joined()
                case nil: ""
                }
            }
        }

        let finishReason: String?
        let nativeFinishReason: String?
        let error: APIError?
        let message: Message

        enum CodingKeys: String, CodingKey {
            case finishReason = "finish_reason"
            case nativeFinishReason = "native_finish_reason"
            case error
            case message
        }
    }

    let choices: [Choice]
    let error: APIError?
    let provider: String?
}

private extension AISubtitleLanguage {
    var promptHintName: String {
        switch self {
        case .auto: "Auto-detect (likely Japanese)"
        case .japanese: "Japanese"
        case .english: "English"
        case .chinese: "Chinese"
        case .korean: "Korean"
        }
    }
}
