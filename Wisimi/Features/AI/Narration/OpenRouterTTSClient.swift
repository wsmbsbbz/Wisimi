import Foundation
import WisimiCore

final class OpenRouterTTSClient: TTSProviderSynthesizing {
    private static let endpoint: URL = {
        guard let url = AIProviderProfile.openRouterDefault.audioSpeechURL else {
            preconditionFailure("OpenRouter default profile must provide audioSpeechURL")
        }
        return url
    }()
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func synthesize(_ request: TTSSynthesisRequest, credential: String?, to outputURL: URL) async throws {
        guard let credential, !credential.isEmpty else { throw TTSSynthesisError.missingCredential }
        guard request.model.provider == .openRouter,
              !request.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TTSSynthesisError.unsupportedConfiguration
        }

        let urlRequest = try Self.makeRequest(for: request, credential: credential)
        let startedAt = ContinuousClock.now
        let charCount = request.text.count
        do {
            let (downloadURL, response) = try await session.download(for: urlRequest)
            try Task.checkCancellation()
            let latencyMs = Self.elapsedMilliseconds(since: startedAt)
            guard let http = response as? HTTPURLResponse else {
                Self.logDiagnostic(level: .warning, "model=\(request.model.rawValue) chars=\(charCount) latencyMs=\(latencyMs) outcome=nonHTTPResponse")
                throw TTSSynthesisError.invalidResponse
            }
            guard (200..<300).contains(http.statusCode) else {
                let mapped = Self.error(for: http.statusCode, responseBody: Self.errorBody(at: downloadURL))
                Self.logDiagnostic(level: .warning, "model=\(request.model.rawValue) chars=\(charCount) latencyMs=\(latencyMs) status=\(http.statusCode) error=\(mapped)")
                throw mapped
            }
            if http.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("json") == true {
                Self.logDiagnostic(level: .warning, "model=\(request.model.rawValue) chars=\(charCount) latencyMs=\(latencyMs) status=\(http.statusCode) outcome=unexpectedJSON")
                throw TTSSynthesisError.invalidResponse
            }
            let bytes = try Self.finishDownload(from: downloadURL, to: outputURL)
            Self.logDiagnostic(level: .info, "model=\(request.model.rawValue) chars=\(charCount) latencyMs=\(latencyMs) status=\(http.statusCode) bytes=\(bytes)")
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as TTSSynthesisError {
            throw error
        } catch let error as URLError where error.code == .timedOut {
            let latencyMs = Self.elapsedMilliseconds(since: startedAt)
            Self.logDiagnostic(level: .warning, "model=\(request.model.rawValue) chars=\(charCount) latencyMs=\(latencyMs) outcome=timeout")
            throw TTSSynthesisError.timeout
        } catch {
            let latencyMs = Self.elapsedMilliseconds(since: startedAt)
            Self.logDiagnostic(level: .warning, "model=\(request.model.rawValue) chars=\(charCount) latencyMs=\(latencyMs) outcome=transport")
            throw TTSSynthesisError.transport
        }
    }

    static func makeRequest(for synthesis: TTSSynthesisRequest, credential: String) throws -> URLRequest {
        let voice = synthesis.normalizedVoiceID
        let instructions = synthesis.effectiveInstructions
        let body = OpenRouterSpeechRequest(
            input: synthesis.text,
            model: synthesis.model.rawValue,
            voice: voice.isEmpty ? nil : voice,
            responseFormat: "mp3",
            speed: synthesis.model.supportsSpeechRate ? synthesis.effectiveSpeechRate : nil,
            instructions: instructions?.isEmpty == false ? instructions : nil
        )
        return try AICloudRequestHelper.makeBearerJSONPost(
            url: endpoint,
            bearerToken: credential,
            timeoutInterval: 45,
            body: JSONEncoder().encode(body)
        )
    }

    static func error(for statusCode: Int, responseBody: Data? = nil) -> TTSSynthesisError {
        switch statusCode {
        case 401: .invalidCredential
        case 402: .insufficientCredit
        case 429: .rateLimited
        case 404: .modelUnavailable
        case 400, 422:
            configurationError(for: responseBody)
        case 500...599: .upstream(statusCode: statusCode)
        default: .invalidResponse
        }
    }

    private static func configurationError(for responseBody: Data?) -> TTSSynthesisError {
        guard let responseBody,
              let envelope = try? JSONDecoder().decode(OpenRouterErrorEnvelope.self, from: responseBody) else {
            return .unsupportedConfiguration
        }
        let message = envelope.error.message.lowercased()
        if message.contains("voice") { return .invalidVoice }
        if message.contains("response_format") || message.contains("audio format") || message.contains("format") {
            return .unsupportedAudioFormat
        }
        if message.contains("model") { return .modelUnavailable }
        if message.contains("input") || message.contains("text") { return .invalidInput }
        return .unsupportedConfiguration
    }

    private static func errorBody(at url: URL) -> Data? {
        guard let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber,
              size.intValue <= 64 * 1024 else { return nil }
        return try? Data(contentsOf: url)
    }

    private static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let components = start.duration(to: .now).components
        let ms = components.seconds * 1_000 + components.attoseconds / 1_000_000_000_000_000
        return Int(max(0, ms))
    }

    private static func logDiagnostic(level: DiagnosticLogLevel, _ message: String) {
        DiagnosticLogService.shared.record(level: level, category: "OpenRouterTTS", message: message)
    }

    @discardableResult
    static func finishDownload(from downloadURL: URL, to outputURL: URL) throws -> Int {
        let manager = FileManager.default
        try manager.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if manager.fileExists(atPath: outputURL.path) {
            return existingFileSize(at: outputURL, manager: manager)
        }
        let attributes = try manager.attributesOfItem(atPath: downloadURL.path)
        let byteCount = (attributes[.size] as? NSNumber)?.intValue ?? 0
        guard byteCount > 0 else { throw TTSSynthesisError.emptyAudio }

        let partialURL = outputURL.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).partial")
        defer { try? manager.removeItem(at: partialURL) }
        try manager.copyItem(at: downloadURL, to: partialURL)
        guard TTSCache.containsValidAudio(at: partialURL) else {
            throw TTSSynthesisError.invalidResponse
        }
        do {
            try manager.moveItem(at: partialURL, to: outputURL)
        } catch where manager.fileExists(atPath: outputURL.path) {
            return existingFileSize(at: outputURL, manager: manager)
        }
        return byteCount
    }

    private static func existingFileSize(at url: URL, manager: FileManager) -> Int {
        do {
            let attributes = try manager.attributesOfItem(atPath: url.path)
            return (attributes[.size] as? NSNumber)?.intValue ?? 0
        } catch {
            logDiagnostic(level: .warning, "existingFileStatFailed error=\(type(of: error))")
            return 0
        }
    }
}

private struct OpenRouterSpeechRequest: Encodable {
    let input: String
    let model: String
    let voice: String?
    let responseFormat: String
    let speed: Double?
    let instructions: String?

    enum CodingKeys: String, CodingKey {
        case input, model, voice, speed, instructions
        case responseFormat = "response_format"
    }
}

private struct OpenRouterErrorEnvelope: Decodable {
    struct ErrorPayload: Decodable {
        let message: String
    }

    let error: ErrorPayload
}
