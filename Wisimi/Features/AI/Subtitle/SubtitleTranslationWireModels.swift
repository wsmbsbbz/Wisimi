import Foundation

nonisolated struct TranslationInputItem: Encodable {
    let i: Int
    let text: String
}

nonisolated struct TranslationPromptPayload: Encodable {
    let sourceLanguage: String
    let context: [String]
    let items: [TranslationInputItem]
}

nonisolated struct TranslationOutputItem: Decodable {
    let i: Int
    let t: String
}

nonisolated struct ChatCompletionRequest: Encodable {
    struct Message: Encodable {
        let role: String
        let content: String
    }

    struct ProviderRouting: Encodable {
        let sort: String
    }

    let model: String
    let temperature: Double
    let messages: [Message]
    let provider: ProviderRouting?
}

nonisolated struct ChatCompletionResponse: Decodable {
    struct Choice: Decodable {
        struct Message: Decodable {
            let content: String?
        }

        let message: Message
        let finishReason: String?

        enum CodingKeys: String, CodingKey {
            case message
            case finishReason = "finish_reason"
        }
    }

    let choices: [Choice]
}
