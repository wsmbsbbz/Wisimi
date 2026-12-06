import Foundation

public struct OpenRouterModelInfo: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let contextLength: Int?
    public let promptPricePerToken: Double?
    public let completionPricePerToken: Double?
    public let audioPricePerToken: Double?
    public let inputModalities: [String]
    public let outputModalities: [String]
    public let supportedParameters: [String]

    public init(
        id: String,
        name: String,
        contextLength: Int?,
        promptPricePerToken: Double?,
        completionPricePerToken: Double?,
        audioPricePerToken: Double?,
        inputModalities: [String],
        outputModalities: [String],
        supportedParameters: [String]
    ) {
        self.id = id
        self.name = name
        self.contextLength = contextLength
        self.promptPricePerToken = promptPricePerToken
        self.completionPricePerToken = completionPricePerToken
        self.audioPricePerToken = audioPricePerToken
        self.inputModalities = inputModalities
        self.outputModalities = outputModalities
        self.supportedParameters = supportedParameters
    }

    public var supportsTextChat: Bool {
        let supportsTextIn = inputModalities.isEmpty || inputModalities.contains("text")
        let supportsTextOut = outputModalities.isEmpty || outputModalities.contains("text")
        return supportsTextIn && supportsTextOut
    }

    public var supportsAudioInput: Bool {
        inputModalities.contains("audio")
    }

    public var isFree: Bool {
        (promptPricePerToken ?? 0) == 0 && (completionPricePerToken ?? 0) == 0 && (audioPricePerToken ?? 0) == 0
    }

    /// Estimates hourly multimodal audio subtitle cost in USD (~115.2K audio tokens + ~25K bilingual output tokens/hour).
    public func estimatedMultimodalCostUSD(forDurationSeconds duration: TimeInterval) -> Double? {
        guard let prompt = promptPricePerToken, let completion = completionPricePerToken else {
            return nil
        }
        let audioRate = audioPricePerToken ?? prompt
        guard audioRate >= 0, completion >= 0 else { return nil }
        let hours = max(duration, 60) / 3600.0
        let audioTokens = 115_200.0 * hours
        let outputTokens = 25_000.0 * hours
        return audioTokens * audioRate + outputTokens * completion
    }

    public var hourlyMultimodalSubtitlePriceHint: String? {
        guard let cost = estimatedMultimodalCostUSD(forDurationSeconds: 3600) else { return nil }
        if cost == 0 { return "免费" }
        if cost < 0.001 { return "约 <$0.001/小时" }
        if cost < 0.01 { return String(format: "约 $%.3f/小时", cost) }
        return String(format: "约 $%.2f/小时", cost)
    }

    /// Estimates translation cost in USD using a 60-minute ASMR baseline (~17K prompt + ~8.5K completion tokens).
    public func estimatedTranslationCostUSD(forDurationSeconds duration: TimeInterval) -> Double? {
        guard let prompt = promptPricePerToken, let completion = completionPricePerToken else {
            return nil
        }
        let hours = max(duration, 60) / 3600.0
        let promptTokens = 17_000.0 * hours
        let completionTokens = 8_500.0 * hours
        return promptTokens * prompt + completionTokens * completion
    }

    public var hourlyTranslationPriceHint: String? {
        guard let cost = estimatedTranslationCostUSD(forDurationSeconds: 3600) else { return nil }
        if cost == 0 { return "免费" }
        if cost < 0.001 { return "约 <$0.001/小时" }
        if cost < 0.01 { return String(format: "约 $%.3f/小时", cost) }
        return String(format: "约 $%.2f/小时", cost)
    }

    public var contextLengthText: String? {
        guard let contextLength, contextLength > 0 else { return nil }
        if contextLength >= 1_000_000 {
            return "\(contextLength / 1_000_000)M ctx"
        }
        if contextLength >= 1_000 {
            return "\(contextLength / 1_000)K ctx"
        }
        return "\(contextLength) ctx"
    }
}

public actor OpenRouterCatalogService {
    public static let shared = OpenRouterCatalogService()

    private static let modelsEndpoint = URL(string: "https://openrouter.ai/api/v1/models")

    private let session: URLSession
    private let cacheURL: URL
    private let ttl: TimeInterval
    private var memoryCache: CachedCatalog?

    public init(
        session: URLSession = .shared,
        cacheURL: URL? = nil,
        ttl: TimeInterval = 24 * 3600
    ) {
        self.session = session
        self.cacheURL = cacheURL ?? URL.applicationSupportDirectory.appendingPathComponent("OpenRouterModelsCache.json")
        self.ttl = ttl
    }

    public func cachedModels() -> [OpenRouterModelInfo] {
        if let memoryCache {
            return memoryCache.models
        }
        if let disk = loadDiskCache(from: cacheURL) {
            memoryCache = disk
            return disk.models
        }
        return []
    }

    public func loadModels(forceRefresh: Bool = false) async -> [OpenRouterModelInfo] {
        if !forceRefresh {
            let current = memoryCache ?? loadDiskCache(from: cacheURL)
            if let current {
                memoryCache = current
                if Date().timeIntervalSince(current.fetchedAt) < ttl {
                    return current.models
                }
            }
        }

        do {
            guard let endpoint = Self.modelsEndpoint else { return [] }
            let models = try await fetchRemoteModels(from: endpoint)
            let snapshot = CachedCatalog(fetchedAt: Date(), models: models)
            memoryCache = snapshot
            saveDiskCache(snapshot, to: cacheURL)
            return models
        } catch {
            if let fallback = memoryCache ?? loadDiskCache(from: cacheURL) {
                memoryCache = fallback
                return fallback.models
            }
            return []
        }
    }

    private func fetchRemoteModels(from endpoint: URL) async throws -> [OpenRouterModelInfo] {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = 25

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        let decoded = try JSONDecoder().decode(OpenRouterModelsEnvelope.self, from: data)
        return decoded.data.map { item in
            OpenRouterModelInfo(
                id: item.id,
                name: item.name ?? item.id,
                contextLength: item.contextLength,
                promptPricePerToken: item.pricing?.prompt.flatMap(Double.init),
                completionPricePerToken: item.pricing?.completion.flatMap(Double.init),
                audioPricePerToken: item.pricing?.audio.flatMap(Double.init),
                inputModalities: item.architecture?.inputModalities ?? [],
                outputModalities: item.architecture?.outputModalities ?? [],
                supportedParameters: item.supportedParameters ?? []
            )
        }
    }

    private func loadDiskCache(from url: URL) -> CachedCatalog? {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(CachedCatalog.self, from: data)
    }

    private func saveDiskCache(_ cache: CachedCatalog, to url: URL) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(cache)
            try data.write(to: url, options: .atomic)
        } catch {
            // Cache write failures should never break callers.
        }
    }
}

private struct CachedCatalog: Codable, Sendable {
    let fetchedAt: Date
    let models: [OpenRouterModelInfo]
}

private struct OpenRouterModelsEnvelope: Decodable {
    struct ModelPayload: Decodable {
        struct Pricing: Decodable {
            let prompt: String?
            let completion: String?
            let audio: String?
        }

        struct Architecture: Decodable {
            let inputModalities: [String]?
            let outputModalities: [String]?

            enum CodingKeys: String, CodingKey {
                case inputModalities = "input_modalities"
                case outputModalities = "output_modalities"
            }
        }

        let id: String
        let name: String?
        let contextLength: Int?
        let pricing: Pricing?
        let architecture: Architecture?
        let supportedParameters: [String]?

        enum CodingKeys: String, CodingKey {
            case id, name, pricing, architecture
            case contextLength = "context_length"
            case supportedParameters = "supported_parameters"
        }
    }

    let data: [ModelPayload]
}
