import Foundation
import Testing
@testable import WisimiCore

private final class CatalogHTTPStub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (Int, Data))?

    static func setHandler(_ newHandler: (@Sendable (URLRequest) throws -> (Int, Data))?) {
        lock.lock()
        handler = newHandler
        lock.unlock()
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let currentHandler = Self.handler
        Self.lock.unlock()

        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (status, data) = try currentHandler(request)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: nil,
                headerFields: nil
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite("AIModelCatalogService", .serialized)
struct AIModelCatalogServiceTests {
    private static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CatalogHTTPStub.self]
        return URLSession(configuration: config)
    }

    @Test
    func modelPricingHintsAndCapabilityHelpers() {
        let freeModel = AIModelInfo(
            id: "free/model",
            name: "Free",
            contextLength: 512,
            promptPricePerToken: 0,
            completionPricePerToken: 0,
            audioPricePerToken: 0,
            inputModalities: [],
            outputModalities: [],
            supportedParameters: []
        )
        #expect(freeModel.supportsTextChat)
        #expect(!freeModel.supportsAudioInput)
        #expect(freeModel.tokenPriceHint(includingAudio: true) == "每百万 Token · 文本输入 $0 · 音频输入 $0 · 输出 $0")
        #expect(freeModel.tokenPriceHint(includingAudio: false) == "每百万 Token · 文本输入 $0 · 输出 $0")
        #expect(freeModel.contextLengthText == "512 ctx")

        let microModel = AIModelInfo(
            id: "micro/model",
            name: "Micro",
            contextLength: 32_000,
            promptPricePerToken: 1e-9,
            completionPricePerToken: 1e-9,
            audioPricePerToken: nil,
            inputModalities: ["text", "audio"],
            outputModalities: ["text"],
            supportedParameters: ["reasoning"]
        )
        #expect(microModel.supportsTextChat)
        #expect(microModel.supportsAudioInput)
        #expect(microModel.tokenPriceHint(includingAudio: true) == nil)
        #expect(microModel.tokenPriceHint(includingAudio: false) == "每百万 Token · 文本输入 $0.001 · 输出 $0.001")
        #expect(microModel.contextLengthText == "32K ctx")

        let milliModel = AIModelInfo(
            id: "milli/model",
            name: "Milli",
            contextLength: 2_000_000,
            promptPricePerToken: 0.00000005,
            completionPricePerToken: 0.0000001,
            audioPricePerToken: 0.00000005,
            inputModalities: ["text"],
            outputModalities: ["text"],
            supportedParameters: []
        )
        #expect(milliModel.tokenPriceHint(includingAudio: true) == "每百万 Token · 文本输入 $0.05 · 音频输入 $0.05 · 输出 $0.1")
        #expect(milliModel.tokenPriceHint(includingAudio: false) == "每百万 Token · 文本输入 $0.05 · 输出 $0.1")
        #expect(milliModel.contextLengthText == "2M ctx")

        let unpriced = AIModelInfo(
            id: "unknown/model",
            name: "Unknown",
            contextLength: nil,
            promptPricePerToken: nil,
            completionPricePerToken: nil,
            audioPricePerToken: nil,
            inputModalities: ["image"],
            outputModalities: ["audio"],
            supportedParameters: []
        )
        #expect(!unpriced.supportsTextChat)
        #expect(unpriced.tokenPriceHint(includingAudio: true) == nil)
        #expect(unpriced.tokenPriceHint(includingAudio: false) == nil)
        #expect(unpriced.contextLengthText == nil)
    }

    @Test
    func fetchCachePersistenceAndScopedCatalogIsolation() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisimi-catalog-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            CatalogHTTPStub.setHandler(nil)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let envelopeJSON = """
        {
          "data": [
            {
              "id": "google/gemini-3.8-flash",
              "name": "Gemini 3.8 Flash",
              "context_length": 1048576,
              "pricing": { "prompt": "0.000001", "completion": "0.000002", "audio": "0.000001" },
              "architecture": { "input_modalities": ["text", "audio"], "output_modalities": ["text"] },
              "supported_parameters": ["temperature"]
            }
          ]
        }
        """

        // Failure with no cache returns empty list cleanly
        CatalogHTTPStub.setHandler { _ in (503, Data()) }
        let service = AIModelCatalogService(session: Self.makeSession(), cacheDirectory: tempDir, ttl: 3600)
        #expect(await service.cachedModels().isEmpty)
        #expect(await service.loadModels().isEmpty)

        // Successful fetch stores memory and disk cache for OpenRouter
        CatalogHTTPStub.setHandler { request in
            #expect(request.url?.absoluteString == "https://openrouter.ai/api/v1/models")
            return (200, Data(envelopeJSON.utf8))
        }
        let fetched = await service.loadModels()
        #expect(fetched.count == 1)
        #expect(fetched[0].id == "google/gemini-3.8-flash")
        #expect(fetched[0].supportsAudioInput)

        // New instance picks up disk cache without network call
        CatalogHTTPStub.setHandler { _ in throw URLError(.notConnectedToInternet) }
        let cachedService = AIModelCatalogService(session: Self.makeSession(), cacheDirectory: tempDir, ttl: 3600)
        let diskModels = await cachedService.cachedModels()
        #expect(diskModels == fetched)
        let loadedFromCache = await cachedService.loadModels(forceRefresh: false)
        #expect(loadedFromCache == fetched)

        // Force refresh on failure still falls back to cached models
        let fallbackOnFailure = await cachedService.loadModels(forceRefresh: true)
        #expect(fallbackOnFailure == fetched)

        // Custom OpenAI-compatible profile without API key skips network and stays isolated from OpenRouter cache
        let customProfile = try AIProviderProfile.customOpenAI(baseURLString: "https://relay.example.com/v1")
        #expect(await cachedService.loadModels(for: customProfile, apiKey: nil).isEmpty)

        // Minimal OpenAI /models JSON decodes cleanly with Authorization header
        let minimalJSON = """
        {"data": [{"id": "deepseek-chat"}, {"id": "gpt-4o"}]}
        """
        CatalogHTTPStub.setHandler { request in
            #expect(request.url?.absoluteString == "https://relay.example.com/v1/models")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer relay-key")
            return (200, Data(minimalJSON.utf8))
        }
        let customModels = await cachedService.loadModels(for: customProfile, apiKey: "relay-key")
        #expect(customModels.map(\.id) == ["deepseek-chat", "gpt-4o"])
        #expect(customModels[0].name == "deepseek-chat")
        #expect(customModels[0].supportsTextChat)
        #expect(customModels[0].tokenPriceHint(includingAudio: false) == nil)
        #expect(await cachedService.cachedModels(for: .openRouterDefault) == fetched)
    }
}
