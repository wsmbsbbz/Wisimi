import Foundation
import WisimiCore

nonisolated struct OpenAIResponsesAudioWireAdapter: MultimodalAudioWireAdapter {
    func makeRequest(
        chunk: EncodedAudioChunk,
        language: AISubtitleLanguage,
        translateToChinese: Bool,
        options: AIMultimodalSubtitleOptions,
        context: AISubtitleWorkContext,
        previousCues: [SubtitleLine],
        endpoint: AIResolvedEndpoint
    ) throws -> URLRequest {
        let userText = OpenAICompatibleAudioWireAdapter.buildUserPrompt(
            chunk: chunk,
            language: language,
            translateToChinese: translateToChinese,
            style: options.style,
            context: context,
            previousCues: previousCues
        )

        var textFormat = OpenAICompatibleAudioWireAdapter.subtitleSchemaFormatDefinition(
            includeTranslation: translateToChinese
        )
        textFormat["type"] = "json_schema"

        var payload: [String: Any] = [
            "model": options.modelID,
            "instructions": OpenAICompatibleAudioWireAdapter.systemPrompt,
            "max_output_tokens": 8192,
            "text": [
                "format": textFormat
            ],
            "input": [
                [
                    "role": "user",
                    "content": [
                        [
                            "type": "input_text",
                            "text": userText
                        ],
                        [
                            "type": "input_audio",
                            "audio_url": "data:audio/mp4;base64,\(chunk.m4aData.base64EncodedString())"
                        ]
                    ]
                ]
            ]
        ]

        if let effort = options.resolvedReasoningEffort {
            payload["reasoning"] = ["effort": effort]
        }

        var request = URLRequest(url: endpoint.profile.responsesURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("Bearer \(endpoint.apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        return request
    }

    func parseResponse(
        data: Data,
        chunkDuration: TimeInterval,
        expectTranslation: Bool
    ) throws -> [RawMultimodalCue] {
        let rawText = try OpenAIResponsesWirePayload.extractOutputText(from: data)
        return try OpenAICompatibleAudioWireAdapter.finalizeParsedCues(
            from: rawText,
            expectTranslation: expectTranslation
        )
    }

    func extractAPIErrorMessage(from data: Data) -> String? {
        OpenAICompatibleAudioWireAdapter.extractAPIErrorMessage(from: data)
    }

    func describeParseError(_ error: Error, chunkIndex: Int, totalChunks: Int) -> String {
        OpenAICompatibleAudioWireAdapter.describeParseError(error, chunkIndex: chunkIndex, totalChunks: totalChunks)
    }
}

nonisolated enum OpenAIResponsesWirePayload {
    static func extractOutputText(from data: Data) throws -> String {
        let decoded = try JSONDecoder().decode(ResponsesAPIResponse.self, from: data)
        if let err = decoded.error {
            let parts = [err.code, err.message].compactMap { $0 }.filter { !$0.isEmpty }
            let detail = parts.isEmpty ? "api_error" : parts.joined(separator: ": ")
            throw MultimodalParseFailure.blocked(reason: detail)
        }
        if let status = decoded.status?.lowercased(), status != "completed" {
            var details = ["status=\(status)"]
            if let reason = decoded.incompleteDetails?.reason, !reason.isEmpty {
                details.append("reason=\(reason)")
            }
            throw MultimodalParseFailure.blocked(reason: details.joined(separator: ", "))
        }
        if let incompleteReason = decoded.incompleteDetails?.reason?.lowercased(),
           incompleteReason == "content_filter" {
            throw MultimodalParseFailure.blocked(reason: "incomplete=\(incompleteReason)")
        }

        var collectedParts: [String] = []
        for item in decoded.output ?? [] where item.type == "message" {
            for part in item.content ?? [] {
                if part.type == "refusal" {
                    let msg = part.refusal?.trimmingCharacters(in: .whitespacesAndNewlines)
                    throw MultimodalParseFailure.blocked(reason: msg?.isEmpty == false ? (msg ?? "refusal") : "refusal")
                }
                if let text = part.text, !text.isEmpty {
                    collectedParts.append(text)
                }
            }
        }

        let topLevel = decoded.outputText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let combined = !topLevel.isEmpty
            ? topLevel
            : collectedParts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !combined.isEmpty else {
            throw MultimodalParseFailure.malformedResponse
        }
        return combined
    }
}

nonisolated private struct ResponsesAPIResponse: Decodable {
    struct IncompleteDetails: Decodable {
        let reason: String?
    }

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

    struct OutputItem: Decodable {
        struct ContentPart: Decodable {
            let type: String?
            let text: String?
            let refusal: String?
        }

        let type: String?
        let content: [ContentPart]?
    }

    let status: String?
    let error: APIError?
    let incompleteDetails: IncompleteDetails?
    let outputText: String?
    let output: [OutputItem]?

    enum CodingKeys: String, CodingKey {
        case status
        case error
        case incompleteDetails = "incomplete_details"
        case outputText = "output_text"
        case output
    }
}
