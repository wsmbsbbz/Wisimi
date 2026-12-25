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

    public init(
        id: String,
        name: String,
        contextLength: Int?,
        promptPricePerToken: Double?,
        completionPricePerToken: Double?,
        audioPricePerToken: Double?,
        inputModalities: [String],
        outputModalities: [String]
    ) {
        self.id = id
        self.name = name
        self.contextLength = contextLength
        self.promptPricePerToken = promptPricePerToken
        self.completionPricePerToken = completionPricePerToken
        self.audioPricePerToken = audioPricePerToken
        self.inputModalities = inputModalities
        self.outputModalities = outputModalities
    }

    public var supportsTextChat: Bool {
        let supportsTextIn = inputModalities.isEmpty || inputModalities.contains("text")
        let supportsTextOut = outputModalities.isEmpty || outputModalities.contains("text")
        return supportsTextIn && supportsTextOut
    }

    public var supportsAudioInput: Bool {
        inputModalities.contains("audio")
    }

    public func tokenPriceHint(includingAudio: Bool) -> String? {
        func rate(_ value: Double?) -> String? {
            guard let value, value.isFinite, value >= 0 else { return nil }
            return String(format: "$%g", value * 1_000_000)
        }

        guard let input = rate(promptPricePerToken), let output = rate(completionPricePerToken) else { return nil }
        var prices = "文本输入 \(input)"
        if includingAudio {
            guard let audio = rate(audioPricePerToken) else { return nil }
            prices += " · 音频输入 \(audio)"
        }
        return "每百万 Token · \(prices) · 输出 \(output)"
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

public enum AIModelCatalogError: LocalizedError, Equatable, Sendable {
    case unauthorized(Int)
    case httpStatus(Int)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .unauthorized(let code): "API Key 无效或已过期（HTTP \(code)）"
        case .httpStatus(let code): "模型目录接口返回异常（HTTP \(code)）"
        case .invalidResponse: "模型目录响应格式异常"
        }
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

    public func fetchModels(
        for profile: AIProviderProfile = .openRouterDefault,
        apiKey: String? = nil,
        forceRefresh: Bool = false
    ) async throws -> [AIModelInfo] {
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

        let models = try await fetchRemoteModels(from: profile.modelsURL, apiKey: apiKey)
        let snapshot = CachedCatalog(fetchedAt: Date(), models: models)
        memoryCacheByScope[scope] = snapshot
        saveDiskCache(snapshot, to: fileURL)
        return models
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
        guard let http = response as? HTTPURLResponse else {
            throw AIModelCatalogError.invalidResponse
        }
        switch http.statusCode {
        case 200..<300:
            break
        case 401, 403:
            throw AIModelCatalogError.unauthorized(http.statusCode)
        default:
            throw AIModelCatalogError.httpStatus(http.statusCode)
        }
        let decoded: AIModelsEnvelope
        do {
            decoded = try JSONDecoder().decode(AIModelsEnvelope.self, from: data)
        } catch {
            throw AIModelCatalogError.invalidResponse
        }
        return decoded.data.map { item in
            AIModelInfo(
                id: item.id,
                name: item.name ?? item.id,
                contextLength: item.contextLength,
                promptPricePerToken: item.pricing?.prompt.flatMap(Double.init),
                completionPricePerToken: item.pricing?.completion.flatMap(Double.init),
                audioPricePerToken: item.pricing?.audio.flatMap(Double.init),
                inputModalities: item.architecture?.inputModalities ?? [],
                outputModalities: item.architecture?.outputModalities ?? []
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

        enum CodingKeys: String, CodingKey {
            case id, name, pricing, architecture
            case contextLength = "context_length"
        }
    }

    let data: [ModelPayload]
}
