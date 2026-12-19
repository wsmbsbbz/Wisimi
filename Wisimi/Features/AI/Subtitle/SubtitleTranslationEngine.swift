import Foundation
import NaturalLanguage
@preconcurrency import Translation
import WisimiCore

nonisolated struct TranslationBatchResult: Sendable {
    let lines: [SubtitleLine]
    let degradedCount: Int
}

nonisolated protocol SubtitleTranslating: Sendable {
    func translate(
        _ lines: [SubtitleLine],
        sourceLanguage: AISubtitleLanguage,
        options: AITranslationOptions,
        checkpoint: AITranslationCheckpoint?,
        skipNextUnit: Bool,
        onCheckpoint: @escaping @Sendable (AITranslationCheckpoint) async throws -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> TranslationBatchResult
}

nonisolated extension SubtitleTranslating {
    func translate(
        _ lines: [SubtitleLine],
        sourceLanguage: AISubtitleLanguage,
        options: AITranslationOptions = .default,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> TranslationBatchResult {
        try await translate(
            lines,
            sourceLanguage: sourceLanguage,
            options: options,
            checkpoint: nil,
            skipNextUnit: false,
            onCheckpoint: { _ in },
            onProgress: onProgress
        )
    }
}

nonisolated struct SubtitleRefusal: LocalizedError {
    let index: Int
    let message: String
    var errorDescription: String? { message }
}

nonisolated enum SubtitleTranslationBatchRunner {
    typealias Batch = (lines: [SubtitleLine], degradedCount: Int, key: String?)

    static func run(
        lines: [SubtitleLine],
        batchSize: Int,
        engine: AISubtitleTranslationEngineKind,
        sourceLanguage: AISubtitleLanguage,
        checkpoint: AITranslationCheckpoint?,
        skipNextUnit: Bool = false,
        onCheckpoint: @escaping @Sendable (AITranslationCheckpoint) async throws -> Void,
        onProgress: @escaping @Sendable (Double) -> Void,
        transport: (any AIRequestTransport)? = nil,
        prefetch: Bool = false,
        translateBatch: @escaping @Sendable (_ slice: [SubtitleLine], _ batchStart: Int) async throws -> Batch
    ) async throws -> TranslationBatchResult {
        var output: [SubtitleLine]
        var degradedCount: Int
        var startIndex: Int
        if let checkpoint {
            guard let resumable = checkpoint.resumableState(totalCount: lines.count, engine: engine, sourceLanguage: sourceLanguage),
                  zip(resumable.lines, lines).allSatisfy({ $0.originalText == $1.originalText && $0.start == $1.start && $0.end == $1.end }) else {
                throw AISubtitleError.translationFailed("字幕与断点不匹配，请重新创建任务")
            }
            startIndex = resumable.startIndex
            output = resumable.lines
            degradedCount = resumable.degradedCount
            onProgress(Double(startIndex) / Double(lines.count))
        } else {
            startIndex = 0
            output = []
            output.reserveCapacity(lines.count)
            degradedCount = 0
        }

        try Task.checkCancellation()
        if skipNextUnit, startIndex < lines.count {
            let line = lines[startIndex]
            output.append(SubtitleLine(id: line.id, start: line.start, end: line.end, text: line.originalText))
            degradedCount += 1
            startIndex += 1

            let skippedCheckpoint = AITranslationCheckpoint(
                completedCount: startIndex,
                totalCount: lines.count,
                translatedLines: output,
                degradedCount: degradedCount,
                engine: engine,
                sourceLanguage: sourceLanguage
            )
            try await onCheckpoint(skippedCheckpoint)
            onProgress(Double(startIndex) / Double(lines.count))
        }

        @Sendable func fetch(_ start: Int) async throws -> Batch {
            try Task.checkCancellation()
            return try await translateBatch(Array(lines[start..<min(start + batchSize, lines.count)]), start)
        }

        func save(_ batchResult: Batch, from start: Int, through end: Int? = nil) async throws {
            let batchEnd = end ?? min(start + batchSize, lines.count)
            try Task.checkCancellation()
            output.append(contentsOf: batchResult.lines)
            degradedCount += batchResult.degradedCount

            let updatedCheckpoint = AITranslationCheckpoint(
                completedCount: output.count,
                totalCount: lines.count,
                translatedLines: output,
                degradedCount: degradedCount,
                engine: engine,
                sourceLanguage: sourceLanguage
            )
            if !batchResult.lines.isEmpty { try await onCheckpoint(updatedCheckpoint) }
            if let key = batchResult.key { await transport?.clearCachedResponse(for: key) }
            guard output.count == batchEnd else {
                let refusal = SubtitleRefusal(index: output.count, message: "模型拒绝处理或漏译第 \(output.count + 1) 句，请更换模型重试")
                throw SubtitleRequestFailure.wrap(refusal, key: batchResult.key)
            }
            onProgress(Double(batchEnd) / Double(lines.count))
        }

        if startIndex < lines.count, startIndex % batchSize != 0 {
            let boundary = min(lines.count, startIndex + batchSize - startIndex % batchSize)
            let partial = try await translateBatch(Array(lines[startIndex..<boundary]), startIndex)
            try await save(partial, from: startIndex, through: boundary)
            startIndex = boundary
        }
        for start in stride(from: startIndex, to: lines.count, by: prefetch ? batchSize * 2 : batchSize) {
            let next = start + batchSize
            if prefetch, next < lines.count {
                async let following = fetch(next)
                try await save(fetch(start), from: start)
                try await save(following, from: next)
            } else {
                try await save(fetch(start), from: start)
            }
        }

        return TranslationBatchResult(lines: output, degradedCount: degradedCount)
    }
}

nonisolated enum RefusalDetector {
    private static let patterns: [String] = [
        "i cannot comply",
        "i cannot fulfill",
        "i cannot assist",
        "i cannot translate",
        "i can't help with",
        "as an ai",
        "cannot fulfill",
        "unable to translate",
        "content policy",
        "violates policy",
        "无法翻译",
        "不能翻译",
        "抱歉，我无法",
        "很抱歉，我无法",
        "我无法协助",
        "安全策略",
        "内容政策",
        "翻訳できません",
        "申し訳ありませんが、翻訳"
    ]

    static func isRefusalText(_ text: String) -> Bool {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        return patterns.contains { lower.contains($0) }
    }
}

nonisolated enum LanguageDetector {
    static func resolveSourceLanguage(
        for lines: [SubtitleLine],
        hint: AISubtitleLanguage
    ) -> Locale.Language {
        guard hint == .auto else { return hint.translationLanguage }
        let sample = lines.prefix(12).map(\.originalText).joined(separator: " ")
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        if let dominant = recognizer.dominantLanguage {
            switch dominant {
            case .japanese: return Locale.Language(identifier: "ja")
            case .english: return Locale.Language(identifier: "en")
            case .korean: return Locale.Language(identifier: "ko")
            case .simplifiedChinese, .traditionalChinese:
                return Locale.Language(identifier: "zh-Hans")
            default: break
            }
        }
        return Locale.Language(identifier: "ja")
    }

    static func isChinese(_ language: Locale.Language) -> Bool {
        language.languageCode?.identifier == "zh"
    }
}

nonisolated struct AppleTranslationEngine: SubtitleTranslating {
    private let batchSize = 30

    func translate(
        _ lines: [SubtitleLine],
        sourceLanguage: AISubtitleLanguage,
        options: AITranslationOptions = .default,
        checkpoint: AITranslationCheckpoint? = nil,
        skipNextUnit: Bool = false,
        onCheckpoint: @escaping @Sendable (AITranslationCheckpoint) async throws -> Void = { _ in },
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> TranslationBatchResult {
        guard !lines.isEmpty else { return TranslationBatchResult(lines: [], degradedCount: 0) }
        let resolvedSource = LanguageDetector.resolveSourceLanguage(for: lines, hint: sourceLanguage)
        let target = Locale.Language(identifier: "zh-Hans")

        if LanguageDetector.isChinese(resolvedSource) {
            onProgress(1.0)
            let updated = lines.map {
                SubtitleLine(id: $0.id, start: $0.start, end: $0.end, originalText: $0.originalText, translatedText: $0.originalText)
            }
            return TranslationBatchResult(lines: updated, degradedCount: 0)
        }

        let availability = LanguageAvailability()
        let status = await availability.status(from: resolvedSource, to: target)
        switch status {
        case .installed:
            break
        case .supported:
            throw AISubtitleError.translationLanguagePackMissing(displayName(for: resolvedSource))
        case .unsupported:
            throw AISubtitleError.unsupportedLanguage(displayName(for: resolvedSource))
        @unknown default:
            throw AISubtitleError.translationFailed("系统翻译服务暂不可用")
        }

        let session = TranslationSession(installedSource: resolvedSource, target: target)
        return try await SubtitleTranslationBatchRunner.run(
            lines: lines,
            batchSize: batchSize,
            engine: .appleOffline,
            sourceLanguage: sourceLanguage,
            checkpoint: checkpoint,
            onCheckpoint: onCheckpoint,
            onProgress: onProgress
        ) { slice, _ in
            let requests = slice.enumerated().map { offset, line in
                TranslationSession.Request(sourceText: line.originalText, clientIdentifier: "\(offset)")
            }

            do {
                let responses = try await session.translations(from: requests)
                var byIndex: [Int: String] = [:]
                for response in responses {
                    if let key = response.clientIdentifier, let idx = Int(key) {
                        byIndex[idx] = response.targetText
                    }
                }
                var batchLines: [SubtitleLine] = []
                batchLines.reserveCapacity(slice.count)
                var batchDegraded = 0
                for (offset, line) in slice.enumerated() {
                    let text = byIndex[offset]?.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let text, !text.isEmpty, !RefusalDetector.isRefusalText(text) {
                        batchLines.append(
                            SubtitleLine(id: line.id, start: line.start, end: line.end, originalText: line.originalText, translatedText: text)
                        )
                    } else {
                        batchDegraded += 1
                        batchLines.append(line)
                    }
                }
                return (batchLines, batchDegraded, nil)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                throw error
            }
        }
    }

    private func displayName(for language: Locale.Language) -> String {
        switch language.languageCode?.identifier {
        case "ja": "日语"
        case "en": "英语"
        case "ko": "韩语"
        default: language.maximalIdentifier
        }
    }
}

nonisolated final class CloudTranslationEngine: SubtitleTranslating, Sendable {
    private let transport: any AIRequestTransport
    private let endpointProvider: @Sendable () async throws -> AIResolvedEndpoint
    private let defaultOptions: AITranslationOptions
    private let batchSize = 25

    init(
        session: URLSession? = nil,
        transport: (any AIRequestTransport)? = nil,
        model: String = AITranslationOptions.default.modelID,
        endpointProvider: (@Sendable () async throws -> AIResolvedEndpoint)? = nil
    ) {
        if let transport {
            self.transport = transport
        } else if let session {
            self.transport = DirectAIRequestTransport(session: session)
        } else {
            self.transport = BackgroundAIRequestTransport.shared
        }
        self.defaultOptions = AITranslationOptions(modelID: model)
        self.endpointProvider = endpointProvider ?? {
            try await MainActor.run { try AIProviderAccountStore.shared.resolvedActiveEndpoint() }
        }
    }

    func translate(
        _ lines: [SubtitleLine],
        sourceLanguage: AISubtitleLanguage,
        options: AITranslationOptions = .default,
        checkpoint: AITranslationCheckpoint? = nil,
        skipNextUnit: Bool = false,
        onCheckpoint: @escaping @Sendable (AITranslationCheckpoint) async throws -> Void = { _ in },
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> TranslationBatchResult {
        guard !lines.isEmpty else { return TranslationBatchResult(lines: [], degradedCount: 0) }
        let endpoint = try await endpointProvider()
        let effectiveOptions = options.modelID.isEmpty ? defaultOptions : options

        return try await SubtitleTranslationBatchRunner.run(
            lines: lines,
            batchSize: batchSize,
            engine: .cloudAI,
            sourceLanguage: sourceLanguage,
            checkpoint: checkpoint,
            skipNextUnit: skipNextUnit,
            onCheckpoint: onCheckpoint,
            onProgress: onProgress,
            transport: transport,
            prefetch: transport is BackgroundAIRequestTransport
        ) { batch, batchStart in
            let contextStart = max(0, batchStart - 2)
            let contextLines = Array(lines[contextStart..<batchStart]).map(\.originalText)

            let (mapped, key) = try await self.translateBatch(
                batch,
                contextLines: contextLines,
                sourceLanguage: sourceLanguage,
                options: effectiveOptions,
                endpoint: endpoint
            )
            var batchLines: [SubtitleLine] = []
            batchLines.reserveCapacity(batch.count)
            for (index, line) in batch.enumerated() {
                guard let translated = mapped[index],
                      !translated.isEmpty,
                      !RefusalDetector.isRefusalText(translated) else {
                    break
                }
                batchLines.append(
                    SubtitleLine(id: line.id, start: line.start, end: line.end, originalText: line.originalText, translatedText: translated)
                )
            }
            return (batchLines, 0, key)
        }
    }

    private func translateBatch(
        _ batch: [SubtitleLine],
        contextLines: [String],
        sourceLanguage: AISubtitleLanguage,
        options: AITranslationOptions,
        endpoint: AIResolvedEndpoint
    ) async throws -> ([Int: String], String) {
        let request = try Self.makeRequest(
            batch: batch,
            contextLines: contextLines,
            sourceLanguage: sourceLanguage,
            options: options,
            endpoint: endpoint
        )
        let taskKey = BackgroundAIRequestTransport.scopedTaskKey(
            prefix: "tr-\(endpoint.profile.wireProtocol.rawValue)-\(batch.count)-\(batch.first.map { Int(($0.start * 100).rounded()) } ?? 0)",
            identifier: [
                endpoint.profile.cacheScopeKey,
                endpoint.profile.wireProtocol.rawValue,
                options.modelID,
                options.style.rawValue,
                String(options.temperature),
                options.providerSort.rawValue,
                sourceLanguage.rawValue,
                contextLines.joined(separator: "\n"),
                batch.map(\.originalText).joined(separator: "\n")
            ].joined(separator: "|")
        )
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport.send(request, taskKey: taskKey)
        } catch is CancellationError {
            await transport.clearCachedResponse(for: taskKey)
            throw CancellationError()
        } catch {
            await transport.clearCachedResponse(for: taskKey)
            if AISubtitleNetworkSession.isTransientTransportError(error) {
                throw AISubtitleError.transientNetworkInterrupted(error.localizedDescription)
            }
            throw error
        }
        try Task.checkCancellation()
        do {
            guard let http = response as? HTTPURLResponse else {
                throw AISubtitleError.translationFailed("无效响应")
            }
            switch http.statusCode {
            case 200..<300:
                break
            case 401:
                throw AISubtitleError.cloudInvalidCredential
            case 402:
                throw AISubtitleError.cloudInsufficientCredit
            case 404:
                throw AISubtitleError.translationFailed("所选模型不可用或已下线（HTTP 404）")
            case 429:
                throw AISubtitleError.cloudRateLimited
            default:
                throw AISubtitleError.translationFailed("HTTP \(http.statusCode)")
            }

            return try (Self.parseTranslationResponse(data: data, wireProtocol: endpoint.profile.wireProtocol), taskKey)
        } catch {
            await transport.clearCachedResponse(for: taskKey)
            throw SubtitleRequestFailure.wrap(error, key: taskKey)
        }
    }

    static func parseTranslationResponse(
        data: Data,
        wireProtocol: AIWireProtocol
    ) throws -> [Int: String] {
        let content: String
        switch wireProtocol {
        case .openAIResponses:
            do {
                content = try OpenAIResponsesWirePayload.extractOutputText(from: data)
            } catch let failure as MultimodalParseFailure {
                switch failure {
                case .blocked(let reason):
                    throw AISubtitleError.translationFailed("内容策略限制（\(reason)）")
                case .malformedResponse:
                    throw AISubtitleError.translationFailed("返回内容为空")
                }
            }
        case .openRouter, .openAICompatible:
            let decoded = try JSONDecoder().decode(ChatCompletionResponse.self, from: data)
            guard let choice = decoded.choices.first else {
                throw AISubtitleError.translationFailed("返回内容为空")
            }
            if choice.finishReason == "content_filter" {
                throw AISubtitleError.translationFailed("内容策略限制")
            }
            content = choice.message.content ?? ""
        }

        if !content.contains("["), RefusalDetector.isRefusalText(content) {
            throw AISubtitleError.translationFailed("模型拒绝处理该片段")
        }
        return try parseTranslatedItems(from: content)
    }

    static func makeRequest(
        batch: [SubtitleLine],
        contextLines: [String],
        sourceLanguage: AISubtitleLanguage,
        options: AITranslationOptions = .default,
        endpoint: AIResolvedEndpoint
    ) throws -> URLRequest {
        let indexedItems = batch.enumerated().map { TranslationInputItem(i: $0.offset, text: $0.element.originalText) }
        let payloadObject = TranslationPromptPayload(
            sourceLanguage: sourceLanguage.shortName,
            context: contextLines,
            items: indexedItems
        )
        let payloadData = try JSONEncoder().encode(payloadObject)
        let payloadJSON = String(data: payloadData, encoding: .utf8) ?? "{}"

        let systemPrompt = """
        You are translating ASMR/audio-drama dialogue subtitles.
        \(options.style.promptInstruction)
        Translate every item in `items` while keeping the exact index `i`. Preserve emotional tone and colloquial nuance.
        Return ONLY a valid JSON array of objects with schema [{"i": <Int>, "t": "<Simplified Chinese>"}], with no markdown fences or extra commentary.
        """

        let targetURL: URL
        let httpBody: Data
        switch endpoint.profile.wireProtocol {
        case .openAIResponses:
            let body = ResponsesTranslationRequest(
                model: options.modelID,
                instructions: systemPrompt,
                maxOutputTokens: 4096,
                input: [
                    .init(
                        role: "user",
                        content: [.init(type: "input_text", text: payloadJSON)]
                    )
                ]
            )
            targetURL = endpoint.profile.responsesURL
            httpBody = try JSONEncoder().encode(body)

        case .openRouter, .openAICompatible:
            let providerRouting: ChatCompletionRequest.ProviderRouting? = endpoint.profile.capabilities.supportsProviderRoutingSort
                ? options.providerSort.apiValue.map { ChatCompletionRequest.ProviderRouting(sort: $0) }
                : nil
            let body = ChatCompletionRequest(
                model: options.modelID,
                temperature: options.temperature,
                messages: [
                    .init(role: "system", content: systemPrompt),
                    .init(role: "user", content: payloadJSON)
                ],
                provider: providerRouting
            )
            targetURL = endpoint.profile.chatCompletionsURL
            httpBody = try JSONEncoder().encode(body)
        }

        var request = URLRequest(url: targetURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 90
        request.setValue("Bearer \(endpoint.apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = httpBody
        return request
    }

    static func parseTranslatedItems(from rawContent: String) throws -> [Int: String] {
        let cleaned = stripCodeFences(rawContent)
        guard let start = cleaned.firstIndex(of: "["),
              let end = cleaned.lastIndex(of: "]"),
              start <= end else {
            throw AISubtitleError.translationFailed("无法解析翻译结果")
        }
        let jsonSlice = String(cleaned[start...end])
        let decoded = try JSONDecoder().decode([TranslationOutputItem].self, from: Data(jsonSlice.utf8))
        var map: [Int: String] = [:]
        for item in decoded {
            map[item.i] = item.t.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return map
    }

    private static func stripCodeFences(_ raw: String) -> String {
        raw.replacingOccurrences(of: "```json", with: "")
            .replacingOccurrences(of: "```", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
