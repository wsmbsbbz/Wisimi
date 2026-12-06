import Foundation
import Testing
@testable import WisimiCore

@Suite("AIModelCatalogAndTokenizer")
struct AIModelCatalogAndTokenizerTests {
    @Test
    func modelCatalogPresetsCostAndAvailability() {
        #expect(AIMultimodalAudioModelPreset.recommendedCases == [.gemini38Flash, .gemini4Hydrogen])
        #expect(AIMultimodalAudioModelPreset.gemini4Hydrogen.defaultReasoningEffort == "low")
        #expect(AIMultimodalAudioModelPreset.custom.defaultReasoningEffort == nil)
        #expect(!AIMultimodalAudioModelPreset.gemini38Flash.displayName.isEmpty)
        #expect(!AIMultimodalAudioModelPreset.gemini38Flash.subtitle.isEmpty)
        #expect(AIMultimodalAudioModelPreset.custom.resolvedModelID(custom: " ") == AIMultimodalAudioModelPreset.gemini38Flash.rawValue)
        #expect(AIMultimodalAudioModelPreset.gemini38Flash.resolvedModelID(custom: "other") == AIMultimodalAudioModelPreset.gemini38Flash.rawValue)

        let customOpts = AIMultimodalSubtitleOptions(
            modelID: "  ",
            style: .faithfulLearning,
            temperature: 2.0,
            providerSort: .price,
            reasoningEffort: "medium"
        )
        #expect(customOpts.modelID == AIMultimodalAudioModelPreset.gemini38Flash.rawValue)
        #expect(customOpts.temperature == 0.7)
        #expect(customOpts.resolvedReasoningEffort == "medium")

        #expect(AITranslationModelPreset.recommendedCases.count == 4)
        #expect(AITranslationModelPreset.deepseekChat.defaultModelID == "deepseek/deepseek-chat")
        #expect(AITranslationModelPreset.custom.defaultModelID == nil)
        #expect(AITranslationModelPreset.matching(slug: "qwen/qwen-plus") == .qwenPlus)
        #expect(AITranslationModelPreset.custom.resolvedModelID(custom: " ") == AITranslationModelPreset.deepseekChat.rawValue)
        #expect(!AITranslationModelPreset.claudeSonnet.displayName.isEmpty)
        #expect(!AITranslationModelPreset.claudeSonnet.subtitle.isEmpty)

        for style in AITranslationStylePreset.allCases {
            #expect(!style.displayName.isEmpty)
            #expect(!style.promptInstruction.isEmpty)
        }
        #expect(OpenRouterProviderSort.automatic.apiValue == nil)
        #expect(OpenRouterProviderSort.price.apiValue == "price")
        #expect(OpenRouterProviderSort.throughput.apiValue == "throughput")
        #expect(!OpenRouterProviderSort.price.displayName.isEmpty)

        let transOpts = AITranslationOptions(modelID: " ", temperature: -1.0)
        #expect(transOpts.modelID == AITranslationModelPreset.deepseekChat.rawValue)
        #expect(transOpts.temperature == 0.1)

        let freeModel = OpenRouterModelInfo(
            id: "free/audio",
            name: "Free",
            contextLength: 2_000_000,
            promptPricePerToken: 0,
            completionPricePerToken: 0,
            audioPricePerToken: 0,
            inputModalities: ["text", "audio"],
            outputModalities: ["text"],
            supportedParameters: []
        )
        let paidModel = OpenRouterModelInfo(
            id: "paid/model",
            name: "Paid",
            contextLength: 128_000,
            promptPricePerToken: 0.000002,
            completionPricePerToken: 0.000004,
            audioPricePerToken: nil,
            inputModalities: ["text"],
            outputModalities: ["text"],
            supportedParameters: []
        )
        let microModel = OpenRouterModelInfo(
            id: "micro/model",
            name: "Micro",
            contextLength: 8192,
            promptPricePerToken: 0.0000002,
            completionPricePerToken: 0.0000004,
            audioPricePerToken: nil,
            inputModalities: ["text"],
            outputModalities: ["text"],
            supportedParameters: []
        )
        let catalog = [freeModel, paidModel, microModel]

        #expect(AIModelCatalog.resolveStatus(slug: "free/audio", in: []) == .unknown)
        #expect(AIModelCatalog.resolveStatus(slug: " ", in: catalog) == .notFoundInCatalog)
        #expect(AIModelCatalog.resolveStatus(slug: "paid/model", in: catalog) == .available(paidModel))
        #expect(AIModelCatalog.estimatedMultimodalCostText(slug: "free/audio", durationSeconds: 3600, in: catalog) == "免费模型")
        #expect(AIModelCatalog.estimatedMultimodalCostText(slug: "missing", durationSeconds: 3600, in: catalog) == nil)
        #expect(AIModelCatalog.estimatedCostText(slug: "paid/model", durationSeconds: 3600, in: catalog) != nil)
        #expect(AIModelCatalog.estimatedCostText(slug: "micro/model", durationSeconds: 60, in: catalog)?.contains("<$0.001") == true)
    }

    @Test
    func tokenizerHandlesJapaneseEnglishKoreanAndEmpty() {
        #expect(JapanesePhoneticTokenizer.tokenizeWithRanges("").isEmpty)
        #expect(JapanesePhoneticTokenizer.normalizedPhoneticKey(for: "（吐息）", language: .japanese).isEmpty)
        let eng = JapanesePhoneticTokenizer.normalizedPhoneticKey(for: "Sleepy ASMR!", language: .english)
        #expect(eng == "sleepyasmr")
        let ko = JapanesePhoneticTokenizer.normalizedPhoneticKey(for: "안녕하세요", language: .korean)
        #expect(!ko.isEmpty)
    }
}
