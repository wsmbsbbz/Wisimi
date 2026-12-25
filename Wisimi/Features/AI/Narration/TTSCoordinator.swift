import Foundation
import WisimiCore

/// Owns synthesis jobs and session results; playback owns the audio clock.
@MainActor
final class TTSCoordinator {
    struct Audio {
        let url: URL
    }

    private let edge: any TTSProviderSynthesizing
    private let cacheDirectory: URL?
    private var generation = UUID()
    private var jobs: [String: Task<Audio, Error>] = [:]
    private var results: [String: Result<Audio, Error>] = [:]

    init(edge: (any TTSProviderSynthesizing)? = nil, cacheDirectory: URL? = nil) {
        self.edge = edge ?? EdgeTTSProvider()
        self.cacheDirectory = cacheDirectory
    }

    func reset() {
        cancelPending()
        results = [:]
    }

    func cancelPending() {
        generation = UUID()
        for job in jobs.values { job.cancel() }
        jobs = [:]
    }

    func cachedAudio(for request: TTSSynthesisRequest) -> URL? {
        if let cached = cached(request) { return cached }
        if case .success(let audio) = results[TTSCache.fingerprint(for: request)],
           TTSCache.containsValidAudio(at: audio.url) { return audio.url }
        return nil
    }

    func audio(for request: TTSSynthesisRequest) async throws -> Audio {
        try Task.checkCancellation()
        let id = generation
        let key = TTSCache.fingerprint(for: request)
        if let result = results[key] {
            if case .success(let audio) = result, !TTSCache.containsValidAudio(at: audio.url) {
                results[key] = nil
            } else {
                return try result.get()
            }
        }
        let job: Task<Audio, Error>
        if let existing = jobs[key] {
            job = existing
        } else {
            job = Task { [self] in
                do {
                    let audio = try await resolveAudio(for: request, generation: id)
                    try checkActive(id)
                    results[key] = .success(audio)
                    jobs[key] = nil
                    return audio
                } catch {
                    if id == generation {
                        jobs[key] = nil
                        if Self.shouldCacheFailure(error) {
                            results[key] = .failure(error)
                        }
                    }
                    throw error
                }
            }
            jobs[key] = job
        }
        let audio = try await job.value
        try checkActive(id)
        return audio
    }

    private func resolveAudio(for request: TTSSynthesisRequest, generation id: UUID) async throws -> Audio {
        try checkActive(id)
        if let url = cached(request) {
            DiagnosticLogService.shared.record(
                level: .debug,
                category: "TTSCoordinator",
                message: "cacheHit model=\(request.model.rawValue) chars=\(request.text.count)"
            )
            return Audio(url: url)
        }
        return Audio(url: try await generate(request, generation: id))
    }

    private func cached(_ request: TTSSynthesisRequest) -> URL? {
        let url = TTSCache.url(for: request, directory: cacheDirectory)
        guard TTSCache.containsValidAudio(at: url) else {
            TTSCache.removeIfInvalid(at: url)
            return nil
        }
        return url
    }

    private func generate(_ request: TTSSynthesisRequest, generation id: UUID) async throws -> URL {
        let url = TTSCache.url(for: request, directory: cacheDirectory)
        let temporary = url.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try await edge.synthesize(request, to: temporary)
        try checkActive(id)
        guard TTSCache.containsValidAudio(at: temporary) else {
            throw TTSSynthesisError.invalidResponse
        }
        if let existing = cached(request) { return existing }
        try FileManager.default.moveItem(at: temporary, to: url)
        let targetDirectory = cacheDirectory
        Task.detached(priority: .utility) {
            TTSCache.pruneIfNeeded(in: targetDirectory)
        }
        return url
    }

    private static func shouldCacheFailure(_ error: Error) -> Bool {
        if error is CancellationError || Task.isCancelled { return false }
        if let ttsError = error as? TTSSynthesisError {
            switch ttsError {
            case .unsupportedConfiguration, .invalidResponse, .emptyAudio:
                return true
            case .timeout, .transport:
                return false
            }
        }
        return false
    }

    private func checkActive(_ id: UUID) throws {
        try Task.checkCancellation()
        guard id == generation else { throw CancellationError() }
    }
}
