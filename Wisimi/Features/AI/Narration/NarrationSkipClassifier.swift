import Foundation
import WisimiCore

nonisolated enum NarrationSkipBatchError: Error, Equatable, Sendable {
    case batchFailOpen(reason: String)
    case abortTrack(reason: String)
}

nonisolated protocol NarrationSkipClassifying: Sendable {
    func classifySkipIndices(
        batch: [String],
        contextLines: [String],
        modelID: String,
        endpoint: AIResolvedEndpoint
    ) async throws -> Set<Int>
}

nonisolated struct CloudNarrationSkipClassifier: NarrationSkipClassifying, Sendable {
    private struct InputItem: Encodable {
        let i: Int
        let text: String
    }

    private struct PromptPayload: Encodable {
        let context: [String]
        let items: [InputItem]
    }

    static let systemPrompt = """
    You filter ASMR and audio-drama subtitle lines for TTS voice narration.
    Input is JSON with read-only `context` (preceding lines for context only, do NOT index them) and `items` (array of {"i": <0-based Int>, "text": "<line>"}).
    Decide which items are purely non-dialogue sounds that should be SKIPPED by TTS narration:
    - Skip ONLY lines that consist solely of non-dialogue sounds: bare onomatopoeia, breaths, moans, sighs, panting, kissing/licking/ear-cleaning sound words, laughter, or untranslated Japanese sound words with NO spoken dialogue.
    - Keep ALL spoken dialogue, including short replies (e.g. "嗯", "好的", "什么", "不要", "是的"), calls/names, and mixed lines that contain both a sound word and spoken dialogue.
    - When uncertain, keep the line (do not include its index).
    Return ONLY a valid JSON object matching {"skip":[<0-based Int indices from items>]} with no markdown fences or extra text.
    """

    private let transport: any AIRequestTransport

    init(transport: any AIRequestTransport = DirectAIRequestTransport(session: .shared)) {
        self.transport = transport
    }

    func classifySkipIndices(
        batch: [String],
        contextLines: [String],
        modelID: String,
        endpoint: AIResolvedEndpoint
    ) async throws -> Set<Int> {
        let indexedItems: [InputItem] = batch.enumerated().compactMap { index, raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return InputItem(i: index, text: trimmed)
        }
        guard !indexedItems.isEmpty else { return [] }

        try Task.checkCancellation()

        let request = try Self.makeRequest(
            indexedItems: indexedItems,
            contextLines: contextLines,
            modelID: modelID,
            endpoint: endpoint
        )
        let taskKey = "ns-\(endpoint.profile.wireProtocol.rawValue)-\(indexedItems.count)-\(DiagnosticRedactor.shortHash(modelID))"

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport.send(request, taskKey: taskKey)
            try Task.checkCancellation()
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw NarrationSkipBatchError.abortTrack(reason: Self.transportErrorReason(error))
        }

        guard let http = response as? HTTPURLResponse else {
            throw NarrationSkipBatchError.abortTrack(reason: "invalidResponse")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw NarrationSkipBatchError.abortTrack(reason: "http\(http.statusCode)")
        }

        if !(transport is DirectAIRequestTransport), !(transport is BackgroundAIRequestTransport) {
            SubtitleTokenUsage.log(data, key: taskKey)
        }

        let validIndices = Set(indexedItems.map(\.i))
        let skipped = try Self.parseResponse(data: data, itemCount: batch.count, validIndices: validIndices)

        if NarrationSkipResponse.isHighSkipRatio(skippedCount: skipped.count, itemCount: indexedItems.count) {
            DiagnosticLogService.shared.record(
                level: .warning,
                category: "NarrationSkip",
                message: "highSkipRatio skipped=\(skipped.count) items=\(indexedItems.count) model=\(DiagnosticRedactor.redact(modelID))"
            )
        }

        return skipped
    }

    static func parseResponse(
        data: Data,
        itemCount: Int,
        validIndices: Set<Int>
    ) throws -> Set<Int> {
        let decoded: ChatCompletionResponse
        do {
            decoded = try JSONDecoder().decode(ChatCompletionResponse.self, from: data)
        } catch {
            throw NarrationSkipBatchError.abortTrack(reason: "invalidEnvelope")
        }

        guard let choice = decoded.choices.first else {
            throw NarrationSkipBatchError.batchFailOpen(reason: "emptyChoices")
        }
        let finishReason = choice.finishReason?.lowercased()
        if finishReason == "error" {
            throw NarrationSkipBatchError.abortTrack(reason: "finishReasonError")
        }
        if finishReason == "content_filter" {
            throw NarrationSkipBatchError.batchFailOpen(reason: "contentFilter")
        }
        guard let content = choice.message.content,
              !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NarrationSkipBatchError.batchFailOpen(reason: "emptyContent")
        }
        if !content.contains("{"), RefusalDetector.isRefusalText(content) {
            throw NarrationSkipBatchError.batchFailOpen(reason: "refusal")
        }

        do {
            let parsed = try NarrationSkipResponse.parse(from: content, itemCount: itemCount)
            return parsed.intersection(validIndices)
        } catch {
            throw NarrationSkipBatchError.batchFailOpen(reason: "invalidJSON")
        }
    }

    private static func makeRequest(
        indexedItems: [InputItem],
        contextLines: [String],
        modelID: String,
        endpoint: AIResolvedEndpoint
    ) throws -> URLRequest {
        let trimmedContext = contextLines
            .suffix(NarrationSkipFingerprint.contextLineCount)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let payload = PromptPayload(context: trimmedContext, items: indexedItems)
        let payloadData = try JSONEncoder().encode(payload)
        let payloadJSON = String(data: payloadData, encoding: .utf8) ?? "{}"

        let body = ChatCompletionRequest(
            model: modelID,
            temperature: 0.0,
            messages: [
                .init(role: "system", content: systemPrompt),
                .init(role: "user", content: payloadJSON)
            ],
            provider: nil
        )
        return try AICloudRequestHelper.makeBearerJSONPost(
            url: endpoint.profile.chatCompletionsURL,
            bearerToken: endpoint.apiKey,
            timeoutInterval: 60,
            body: JSONEncoder().encode(body)
        )
    }

    private static func transportErrorReason(_ error: Error) -> String {
        if let urlError = error as? URLError {
            return "urlError\(urlError.code.rawValue)"
        }
        return "transport:\(DiagnosticRedactor.redact(error.localizedDescription))"
    }
}
