import Foundation
import WisimiCore

nonisolated extension OpenRouterMultimodalSubtitleEngine {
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
            if let start = stripped.firstIndex(of: "{"),
               let end = stripped.lastIndex(of: "}"),
               start <= end {
                return String(stripped[start...end])
            }
        }
        if let start = text.firstIndex(of: "{"),
           let end = text.lastIndex(of: "}"),
           start <= end {
            return String(text[start...end])
        }
        return text
    }

    static func extractAPIErrorMessage(from data: Data) -> String? {
        do {
            let envelope = try JSONDecoder().decode(MultimodalErrorEnvelope.self, from: data)
            guard let message = envelope.error?.message, !message.isEmpty else {
                return nil
            }
            return message
        } catch {
            return nil
        }
    }

    static func describeParseError(_ error: Error, chunkIndex: Int, totalChunks: Int) -> String {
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

nonisolated private struct MultimodalErrorEnvelope: Decodable {
    let error: MultimodalCompletionResponse.APIError?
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
            do {
                message = try container.decodeIfPresent(String.self, forKey: .message)
            } catch is DecodingError {
                message = nil
            }
            do {
                code = try container.decodeIfPresent(String.self, forKey: .code)
            } catch is DecodingError {
                do {
                    code = try container.decodeIfPresent(Int.self, forKey: .code).map(String.init)
                } catch is DecodingError {
                    code = nil
                }
            }
        }
    }

    struct Choice: Decodable {
        struct Message: Decodable {
            let content: ContentValue?

            enum ContentValue: Decodable {
                case string(String)
                case parts([Part?])

                struct Part: Decodable {
                    let text: String?
                }

                init(from decoder: Decoder) throws {
                    let container = try decoder.singleValueContainer()
                    do {
                        self = .string(try container.decode(String.self))
                    } catch is DecodingError {
                        do {
                            self = .parts(try container.decode([Part?].self))
                        } catch is DecodingError {
                            self = .string("")
                        }
                    }
                }
            }

            var contentText: String {
                switch content {
                case .string(let value): value
                case .parts(let parts): parts.compactMap { $0?.text }.joined()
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

nonisolated private extension AISubtitleLanguage {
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
