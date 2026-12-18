import Foundation
import Testing
@testable import WisimiCore

@Suite("AIProviderModels")
struct AIProviderModelsTests {
    @Test
    func capabilitiesMatchWireProtocol() {
        let openRouterCaps = AIProviderCapabilities.for(.openRouter)
        #expect(openRouterCaps.supportsKeyBalanceCheck)
        #expect(openRouterCaps.supportsRichModelCatalog)
        #expect(openRouterCaps.supportsProviderRoutingSort)
        #expect(openRouterCaps.supportsOpenRouterReasoning)
        #expect(openRouterCaps.supportsAudioChatInput)
        #expect(openRouterCaps.supportsOpenRouterTTS)

        let openAICaps = AIProviderCapabilities.for(.openAICompatible)
        #expect(!openAICaps.supportsKeyBalanceCheck)
        #expect(!openAICaps.supportsRichModelCatalog)
        #expect(!openAICaps.supportsProviderRoutingSort)
        #expect(!openAICaps.supportsOpenRouterReasoning)
        #expect(openAICaps.supportsAudioChatInput)
        #expect(!openAICaps.supportsOpenRouterTTS)

        let responsesCaps = AIProviderCapabilities.for(.openAIResponses)
        #expect(responsesCaps == openAICaps)

        #expect(AIWireProtocol.customProtocols == [.openAICompatible, .openAIResponses])
        for wire in AIWireProtocol.allCases {
            #expect(wire.id == wire.rawValue)
            #expect(!wire.displayName.isEmpty)
        }
    }

    @Test
    func openRouterDefaultAndCustomOpenAINormalization() throws {
        for providerID in AIProviderID.allCases {
            #expect(providerID.id == providerID.rawValue)
            #expect(!providerID.displayName.isEmpty)
        }
        #expect(AIProviderID.openRouter.defaultWireProtocol == .openRouter)
        #expect(AIProviderID.customOpenAI.defaultWireProtocol == .openAICompatible)

        let openRouter = AIProviderProfile.openRouterDefault
        #expect(openRouter.baseURL.absoluteString == "https://openrouter.ai/api/v1")
        #expect(openRouter.chatCompletionsURL.absoluteString == "https://openrouter.ai/api/v1/chat/completions")
        #expect(openRouter.modelsURL.absoluteString == "https://openrouter.ai/api/v1/models")
        #expect(openRouter.keyInfoURL?.absoluteString == "https://openrouter.ai/api/v1/key")
        #expect(openRouter.audioSpeechURL?.absoluteString == "https://openrouter.ai/api/v1/audio/speech")
        #expect(openRouter.cacheScopeKey == "openRouter|openRouter|https://openrouter.ai/api/v1")

        let relay = try AIProviderProfile.customOpenAI(baseURLString: "  HTTPS://relay.example.com/v1/chat/completions/ ")
        #expect(relay.id == .customOpenAI)
        #expect(relay.wireProtocol == .openAICompatible)
        #expect(relay.baseURL.absoluteString == "https://relay.example.com/v1")
        #expect(relay.chatCompletionsURL.absoluteString == "https://relay.example.com/v1/chat/completions")
        #expect(relay.responsesURL.absoluteString == "https://relay.example.com/v1/responses")
        #expect(relay.modelsURL.absoluteString == "https://relay.example.com/v1/models")
        #expect(relay.keyInfoURL == nil)
        #expect(relay.audioSpeechURL == nil)
        #expect(relay.cacheScopeKey == "customOpenAI|openAICompatible|https://relay.example.com/v1")

        let responsesRelay = try AIProviderProfile.customOpenAI(
            baseURLString: "https://relay.example.com/v1/responses/",
            wireProtocol: .openAIResponses
        )
        #expect(responsesRelay.wireProtocol == .openAIResponses)
        #expect(responsesRelay.baseURL.absoluteString == "https://relay.example.com/v1")
        #expect(responsesRelay.responsesURL.absoluteString == "https://relay.example.com/v1/responses")
        #expect(responsesRelay.cacheScopeKey == "customOpenAI|openAIResponses|https://relay.example.com/v1")
        #expect(responsesRelay.cacheScopeKey != relay.cacheScopeKey)

        let clampedRelay = try AIProviderProfile.customOpenAI(
            baseURLString: "https://relay.example.com/v1",
            wireProtocol: .openRouter
        )
        #expect(clampedRelay.wireProtocol == .openAICompatible)

        let modelsTrimmed = try AIProviderProfile.customOpenAI(baseURLString: "http://127.0.0.1:8080/v1/models?x=1#frag")
        #expect(modelsTrimmed.baseURL.absoluteString == "http://127.0.0.1:8080/v1")

        let rootRelay = try AIProviderProfile.customOpenAI(baseURLString: "https://api.deepseek.com/")
        #expect(rootRelay.baseURL.absoluteString == "https://api.deepseek.com")
        #expect(rootRelay.chatCompletionsURL.absoluteString == "https://api.deepseek.com/chat/completions")
    }

    @Test
    func invalidBaseURLAndEmptyAPIKeyAreRejectedAtBoundary() throws {
        for invalid in ["", "   ", "ftp://example.com/v1", "https://", "not-a-url"] {
            #expect(throws: AIProviderConfigError.invalidBaseURL) {
                _ = try AIProviderProfile.customOpenAI(baseURLString: invalid)
            }
        }

        let profile = AIProviderProfile.openRouterDefault
        #expect(throws: AIProviderConfigError.emptyAPIKey) {
            _ = try AIResolvedEndpoint(profile: profile, apiKey: "  \n ")
        }

        let endpoint = try AIResolvedEndpoint(profile: profile, apiKey: "  sk-or-123  ")
        #expect(endpoint.apiKey == "sk-or-123")
        #expect(endpoint.profile == profile)

        #expect(AIProviderConfigError.invalidBaseURL.errorDescription?.isEmpty == false)
        #expect(AIProviderConfigError.emptyAPIKey.errorDescription?.isEmpty == false)
    }
}
