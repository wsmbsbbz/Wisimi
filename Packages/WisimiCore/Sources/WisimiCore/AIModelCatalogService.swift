import CryptoKit
import Foundation

public struct AIModelInfo: Codable, Identifiable, Equatable, Sendable {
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
        guard promptPricePerToken != nil || completionPricePerToken != nil || audioPricePerToken != nil else {
            return false
        }
        return (promptPricePerToken ?? 0) == 0 && (completionPricePerToken ?? 0) == 0 && (audioPricePerToken ?? 0) == 0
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

public actor AIModelCatalogService {
    public static let shared = AIModelCatalogService()

    private let session: URLSession
    private let cacheDirectory: URL
    private let ttl: TimeInterval
    private var memoryCacheByScope: [String: CachedCatalog] = [:]

    public init(
        session: URLSession = .shared,
        cacheDirectory: URL? = nil,
        ttl: TimeInterval = 24 * 3600
    ) {
        self.session = session
        self.cacheDirectory = cacheDirectory
            ?? URL.applicationSupportDirectory.appendingPathComponent("AIModelCatalogCache", isDirectory: true)
        self.ttl = ttl
    }

    public func cachedModels(for profile: AIProviderProfile = .openRouterDefault) -> [AIModelInfo] {
        let scope = profile.cacheScopeKey
        if let memory = memoryCacheByScope[scope] {
            return memory.models
        }
        let fileURL = cacheURL(forScope: scope)
        if let disk = loadDiskCache(from: fileURL) {
            memoryCacheByScope[scope] = disk
            return disk.models
        }
        return []
    }

    public func loadModels(
        for profile: AIProviderProfile = .openRouterDefault,
        apiKey: String? = nil,
        forceRefresh: Bool = false
    ) async -> [AIModelInfo] {
        let scope = profile.cacheScopeKey
        let fileURL = cacheURL(forScope: scope)

        if !forceRefresh {
            let current = memoryCacheByScope[scope] ?? loadDiskCache(from: fileURL)
            if let current {
                memoryCacheByScope[scope] = current
                if Date().timeIntervalSince(current.fetchedAt) < ttl {
                    return current.models
                }
            }
        }

        if !profile.capabilities.supportsRichModelCatalog {
            let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if trimmedKey.isEmpty {
                return cachedModels(for: profile)
            }
        }

        do {
            let models = try await fetchRemoteModels(from: profile.modelsURL, apiKey: apiKey)
            let snapshot = CachedCatalog(fetchedAt: Date(), models: models)
            memoryCacheByScope[scope] = snapshot
            saveDiskCache(snapshot, to: fileURL)
            return models
        } catch {
            if let fallback = memoryCacheByScope[scope] ?? loadDiskCache(from: fileURL) {
                memoryCacheByScope[scope] = fallback
                return fallback.models
            }
            return []
        }
    }

    private func fetchRemoteModels(from endpoint: URL, apiKey: String?) async throws -> [AIModelInfo] {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = 25
        let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedKey.isEmpty {
            request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        let decoded = try JSONDecoder().decode(AIModelsEnvelope.self, from: data)
        return decoded.data.map { item in
            AIModelInfo(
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

    private func cacheURL(forScope scope: String) -> URL {
        let digest = SHA256.hash(data: Data(scope.utf8))
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return cacheDirectory.appendingPathComponent("catalog-\(hex).json")
    }

    private func loadDiskCache(from url: URL) -> CachedCatalog? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(CachedCatalog.self, from: data)
        } catch {
            return nil
        }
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
    let models: [AIModelInfo]
}

private struct AIModelsEnvelope: Decodable {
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
