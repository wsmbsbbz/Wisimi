import Foundation
import Security
import Testing
@testable import Wisimi
import WisimiCore

@Suite("TTS, Settings, and Keychain", .serialized)
@MainActor
struct TTSTests {
    @Test func ttsModelsAndCache() {
        #expect(TTSModelID.allCases == [.edge, .fishS3ProFree, .qwenAudioFlash, .seedTTS3])
        #expect(TTSModelID.fishS3ProFree.provider == .openRouter)
        #expect(TTSModelID.qwenAudioFlash.provider == .openRouter)
        #expect(TTSModelID.seedTTS3.provider == .openRouter)
        #expect(TTSModelID.seedTTS3.speechRateRange == (0.5...2))
        #expect(TTSModelID.edge.capabilities.supportsVoiceSelection == false)
        #expect(TTSModelID.fishS3ProFree.capabilities.supportsVoiceSelection == false)
        #expect(TTSModelID.qwenAudioFlash.capabilities.supportsVoiceSelection == false)
        #expect(TTSModelID.seedTTS3.capabilities.supportsVoiceSelection)
        #expect(TTSModelID.seedTTS3.voices.map(\.id) == [
            "multi_female_asmrerikoh_v3_uranus_bigtts",
            "multi_female_roumeinvyou_v3_uranus_bigtts",
            "multi_female_wenrouxiaoya_v3_uranus_bigtts"
        ])
        #expect(TTSModelID.qwenAudioFlash.defaultVoiceID == "longanfengyue_v3.1")
        #expect(TTSModelID(rawValue: "minimax/speech-2.8-turbo") == nil)

        let base = TTSSynthesisRequest(
            model: .seedTTS3,
            voiceID: "multi_female_asmrerikoh_v3_uranus_bigtts",
            text: "你好",
            speechRate: 1
        )
        #expect(TTSCache.url(for: base).pathExtension == "mp3")
        #expect(TTSCache.fingerprint(for: base) == TTSCache.fingerprint(for: base))
        #expect(TTSCache.fingerprint(for: base) != TTSCache.fingerprint(for: TTSSynthesisRequest(model: .edge, voiceID: base.voiceID, text: base.text, speechRate: base.speechRate)))
        #expect(TTSCache.fingerprint(for: base) != TTSCache.fingerprint(for: TTSSynthesisRequest(model: base.model, voiceID: "multi_female_roumeinvyou_v3_uranus_bigtts", text: base.text, speechRate: base.speechRate)))
        #expect(TTSCache.fingerprint(for: base) != TTSCache.fingerprint(for: TTSSynthesisRequest(model: base.model, voiceID: base.voiceID, text: base.text, speechRate: 1.2)))
        #expect(base.effectiveInstructions == nil)
        #expect(TTSSynthesisRequest(model: .seedTTS3, voiceID: "multi_female_roumeinvyou_v3_uranus_bigtts", text: "你好", speechRate: 1).effectiveInstructions != nil)
        #expect(TTSSynthesisRequest(model: .qwenAudioFlash, voiceID: "", text: "你好", speechRate: 1).effectiveInstructions != nil)
        #expect(TTSSynthesisRequest(model: .fishS3ProFree, voiceID: "", text: "你好", speechRate: 1).effectiveInstructions != nil)

        let invalidAudio = FileManager.default.temporaryDirectory.appendingPathComponent("invalid-audio-\(UUID().uuidString).mp3")
        defer { try? FileManager.default.removeItem(at: invalidAudio) }
        try? Data("not audio".utf8).write(to: invalidAudio)
        #expect(!TTSCache.containsValidAudio(at: invalidAudio))
        TTSCache.removeIfInvalid(at: invalidAudio)
        #expect(!FileManager.default.fileExists(atPath: invalidAudio.path))

        var session = TTSCircuitBreaker()
        session.recordFailure(.rateLimited)
        session.recordFailure(.timeout)
        #expect(!session.isCircuitOpen)
        session.recordFailure(.upstream(statusCode: 503))
        #expect(session.isCircuitOpen)
        session.reset()
        #expect(!session.isCircuitOpen && session.consecutiveTransientFailures == 0)
        session.recordFailure(.invalidCredential)
        #expect(session.isCircuitOpen)
        #expect(TTSRetryPolicy.maximumAttempts == 2)
    }

    @Test func edgeOnlineTTSAndSignature() {
        let payload = Data([1, 2, 3])
        let header = Data("Path:audio\r\nX:1".utf8)
        var binaryFrame = Data([UInt8(header.count / 256), UInt8(header.count % 256)])
        binaryFrame.append(header)
        binaryFrame.append(payload)
        #expect(EdgeOnlineTTSClient.audioPayload(from: binaryFrame) == payload)

        let crlfFrame = Data("Path:audio\r\n\r\nabc".utf8)
        #expect(EdgeOnlineTTSClient.audioPayload(from: crlfFrame) == Data("abc".utf8))

        let nonAudioFrame = Data("Path:turn.end\r\n\r\n".utf8)
        #expect(EdgeOnlineTTSClient.audioPayload(from: nonAudioFrame) == nil)
        #expect(EdgeOnlineTTSClient.ssmlRate(for: 1.0) == 0)
        #expect(EdgeOnlineTTSClient.ssmlRate(for: 1.25) == 25)
        let edgeRate1 = TTSSynthesisRequest(model: .edge, voiceID: TTSModelID.edge.defaultVoiceID, text: "hello", speechRate: 1.0)
        let edgeRate125 = TTSSynthesisRequest(model: .edge, voiceID: TTSModelID.edge.defaultVoiceID, text: "hello", speechRate: 1.25)
        #expect(TTSCache.url(for: edgeRate1) != TTSCache.url(for: edgeRate125))
        #expect(EdgeOnlineTTSClient.ssmlMessage(requestID: "id", text: "hello", speechRate: 1.25).contains("rate=\"+25%\""))
        #expect(EdgeSpeechSignature.token(at: 1_700_000_000) == "2CD23A2CA0B2595A-F3C846C370E05F9CC83ACC5F995C5F5D87A4D0F14CE8936A0F902E64099E38A2")
        #expect(EdgeSpeechSignature.token(at: 1_791_907_200) == "15F3FF629419C5C3-25518D01D8A232E310AF58C808C2B58F6FF62947805FB0F70E013DDA9E88D169")
        #expect(EdgeSpeechSignature.token(at: 1_791_907_499) == EdgeSpeechSignature.token(at: 1_791_907_200))
        #expect(EdgeSpeechSignature.token(at: 1_791_907_500) == "C9D9CBAF94BE118A-2DDDC327EE532F5937C271B3010E916D04F12E19E00586E8E98938789716A033")
    }

    @Test func openRouterTTSClientRequestsAndValidation() throws {
        let seedPlainRequest = TTSSynthesisRequest(
            model: .seedTTS3,
            voiceID: "multi_female_asmrerikoh_v3_uranus_bigtts",
            text: "晚安，请休息",
            speechRate: 1.2
        )
        let seedPlainURLRequest = try OpenRouterTTSClient.makeRequest(for: seedPlainRequest, credential: "redacted-self-check")
        let seedPlainBody = try #require(seedPlainURLRequest.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        #expect(seedPlainURLRequest.url?.path == "/api/v1/audio/speech")
        #expect(Set(seedPlainBody.keys) == ["input", "model", "voice", "response_format", "speed"])
        #expect(seedPlainBody["model"] as? String == "bytedance-seed/seed-tts-3-0")
        #expect(seedPlainBody["voice"] as? String == "multi_female_asmrerikoh_v3_uranus_bigtts")
        #expect(seedPlainBody["speed"] as? Double == 1.2)
        #expect(seedPlainBody["input"] as? String == "晚安，请休息")
        #expect(seedPlainBody["response_format"] as? String == "mp3")
        #expect(seedPlainBody["instructions"] == nil)
        #expect(seedPlainBody["provider"] == nil)

        let seedInstRequest = TTSSynthesisRequest(
            model: .seedTTS3,
            voiceID: "multi_female_roumeinvyou_v3_uranus_bigtts",
            text: "晚安",
            speechRate: 1.0
        )
        let seedInstURLRequest = try OpenRouterTTSClient.makeRequest(for: seedInstRequest, credential: "redacted-self-check")
        let seedInstBody = try #require(seedInstURLRequest.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        #expect(Set(seedInstBody.keys) == ["input", "model", "voice", "response_format", "speed", "instructions"])
        #expect((seedInstBody["instructions"] as? String)?.isEmpty == false)

        let qwenRequest = TTSSynthesisRequest(
            model: .qwenAudioFlash,
            voiceID: "invalid-voice",
            text: "晚安",
            speechRate: 1.1
        )
        let qwenURLRequest = try OpenRouterTTSClient.makeRequest(for: qwenRequest, credential: "redacted-self-check")
        let qwenBody = try #require(qwenURLRequest.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        #expect(qwenBody["model"] as? String == "qwen/qwen-audio-3.1-tts-flash")
        #expect(qwenBody["voice"] as? String == TTSModelID.qwenAudioFlash.defaultVoiceID)
        #expect((qwenBody["instructions"] as? String)?.isEmpty == false)

        let fishRequest = TTSSynthesisRequest(
            model: .fishS3ProFree,
            voiceID: "ignored-voice",
            text: "晚安",
            speechRate: 1.0
        )
        let fishURLRequest = try OpenRouterTTSClient.makeRequest(for: fishRequest, credential: "redacted-self-check")
        let fishBody = try #require(fishURLRequest.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        #expect(Set(fishBody.keys) == ["input", "model", "response_format", "speed", "instructions"])
        #expect(fishBody["model"] as? String == "fish-audio/s3-pro:free")
        #expect(fishBody["voice"] == nil)
        #expect(OpenRouterTTSClient.error(for: 401) == .invalidCredential)
        #expect(OpenRouterTTSClient.error(for: 402) == .insufficientCredit)
        #expect(OpenRouterTTSClient.error(for: 429) == .rateLimited)
        #expect(OpenRouterTTSClient.error(for: 503).isTransient)

        let voiceError = Data(#"{"error":{"message":"Voice is not supported"}}"#.utf8)
        let formatError = Data(#"{"error":{"message":"Invalid response_format"}}"#.utf8)
        #expect(OpenRouterTTSClient.error(for: 400, responseBody: voiceError) == .invalidVoice)
        #expect(OpenRouterTTSClient.error(for: 422, responseBody: formatError) == .unsupportedAudioFormat)

        let invalidMP3Source = FileManager.default.temporaryDirectory.appendingPathComponent("openrouter-invalid-\(UUID().uuidString).mp3")
        let invalidMP3Destination = FileManager.default.temporaryDirectory.appendingPathComponent("openrouter-invalid-finished-\(UUID().uuidString).mp3")
        defer {
            try? FileManager.default.removeItem(at: invalidMP3Source)
            try? FileManager.default.removeItem(at: invalidMP3Destination)
        }
        try Data("not an mp3".utf8).write(to: invalidMP3Source)
        #expect(throws: (any Error).self) {
            try OpenRouterTTSClient.finishDownload(from: invalidMP3Source, to: invalidMP3Destination)
        }
        #expect(!FileManager.default.fileExists(atPath: invalidMP3Destination.path))
    }

    @Test func ttsCoordinatorFallbackAndCaching() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let edge = SpeechStub(), paid = SpeechStub()
        let synthesis = TTSCoordinator(edge: edge, cloudProvider: paid, cacheDirectory: directory)
        func request(_ text: String, model: TTSModelID = .qwenAudioFlash) -> TTSSynthesisRequest {
            TTSSynthesisRequest(model: model, voiceID: model.defaultVoiceID, text: text, speechRate: 1)
        }

        paid.shouldSuspend = true
        let prefetch = Task { try await synthesis.audio(for: request("shared"), credential: "test") }
        try await waitUntil { paid.pending != nil }
        let current = Task { try await synthesis.audio(for: request("shared"), credential: "test") }
        try await Task.sleep(for: .milliseconds(50))
        #expect(paid.requests.count == 1)
        paid.pending?.resume(); paid.pending = nil
        let prefetched = try await prefetch.value
        let playing = try await current.value
        #expect(prefetched.url == playing.url)

        paid.shouldSuspend = false
        paid.requests = []
        let first = try await synthesis.audio(for: request("cached"), credential: "test")
        #expect(TTSCache.containsValidAudio(at: first.url))
        _ = try await synthesis.audio(for: request("cached"), credential: nil)
        #expect(paid.requests.count == 1 && edge.requests.isEmpty)
        #expect(synthesis.cachedAudio(for: request("cached"), hasCredential: false) == first.url)

        let missing = try await synthesis.audio(for: request("missing"), credential: nil)
        #expect(missing.notice != nil && edge.requests.count == 1)
        let repeated = try await synthesis.audio(for: request("missing-again"), credential: "")
        #expect(repeated.notice == nil)
        #expect(synthesis.cachedAudio(for: request("missing"), hasCredential: false) == missing.url)
        #expect(synthesis.cachedAudio(for: request("missing"), hasCredential: true) == nil)
        #expect(synthesis.cachedAudio(for: request("unknown"), hasCredential: false) == nil)

        paid.failures = [TTSSynthesisError.rateLimited]
        _ = try await synthesis.audio(for: request("retry"), credential: "test")
        #expect(paid.requests.filter { $0.text == "retry" }.count == 2)

        paid.failures = [TTSSynthesisError.invalidCredential]
        _ = try await synthesis.audio(for: request("invalid"), credential: "test")
        let count = paid.requests.count
        _ = try await synthesis.audio(for: request("circuit"), credential: "test")
        #expect(paid.requests.count == count)
        synthesis.reset()
        _ = try await synthesis.audio(for: request("reset"), credential: "test")
        #expect(paid.requests.count == count + 1)

        for i in 0..<3 {
            paid.failures = [TTSSynthesisError.timeout, TTSSynthesisError.transport]
            _ = try await synthesis.audio(for: request("transient-\(i)"), credential: "test")
        }
        let failedCount = paid.requests.count
        _ = try await synthesis.audio(for: request("after-transient"), credential: "test")
        #expect(paid.requests.count == failedCount)
        synthesis.reset()
        paid.failures = [TTSSynthesisError.invalidVoice]
        _ = try await synthesis.audio(for: request("configuration"), credential: "test")
        paid.failures = [URLError(.timedOut), URLError(.timedOut)]
        _ = try await synthesis.audio(for: request("transport"), credential: "test")
        paid.failures = [CancellationError()]
        do {
            _ = try await synthesis.audio(for: request("cancelled"), credential: "test")
            Issue.record("Cancellation must not trigger fallback")
        } catch is CancellationError {}

        edge.invalidAudio = true
        do {
            _ = try await synthesis.audio(for: request("invalid-audio", model: .edge), credential: nil)
            Issue.record("Invalid audio must not be cached")
        } catch let error as TTSSynthesisError {
            #expect(error == .invalidResponse)
        }
        #expect(synthesis.cachedAudio(for: request("invalid-audio", model: .edge), hasCredential: false) == nil)

        edge.invalidAudio = false
        let attempts = edge.requests.count
        for _ in 0..<5 {
            do {
                _ = try await synthesis.audio(for: request("invalid-audio", model: .edge), credential: nil)
            } catch let error as TTSSynthesisError {
                #expect(error == .invalidResponse)
            }
        }
        #expect(edge.requests.count == attempts)
        synthesis.reset()
        _ = try await synthesis.audio(for: request("invalid-audio", model: .edge), credential: nil)
        let edgeCount = edge.requests.count
        _ = try await synthesis.audio(for: request("invalid-audio", model: .edge), credential: nil)
        #expect(edge.requests.count == edgeCount)

        paid.invalidAudio = true
        let paidInvalidFallback = try await synthesis.audio(for: request("paid-invalid-audio"), credential: "test")
        #expect(paidInvalidFallback.isFallback)
        #expect(edge.requests.count == edgeCount + 1)
        paid.invalidAudio = false
        synthesis.reset()

        paid.shouldSuspend = true
        let old = Task { try await synthesis.audio(for: request("old-session"), credential: "test") }
        try await waitUntil { paid.pending != nil }
        synthesis.reset()
        paid.pending?.resume(); paid.pending = nil
        do {
            _ = try await old.value
            Issue.record("Old session must be cancelled")
        } catch is CancellationError {}
        #expect(synthesis.cachedAudio(for: request("old-session"), hasCredential: true) == nil)

        paid.shouldSuspend = false
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await synthesis.audio(for: request("cancelled-before-cache"), credential: nil)
        }
        do {
            _ = try await cancelled.value
            Issue.record("Cancelled request must fail")
        } catch is CancellationError {}
    }

    @Test func ttsMixSettingsAndConnectionTest() async throws {
        defer { HTTPStub.reset() }
        let suite = "RefactorSettings-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AINarrationSettings(defaults: defaults)
        #expect(settings.isEnabled == false)
        #expect(settings.volume == 0.5)
        #expect(settings.maxSpeechRate == 1.25)
        #expect(settings.model == .edge)
        #expect(settings.voiceID == TTSModelID.edge.defaultVoiceID)

        var changes: [TTSSynthesisRequest] = []
        let observerID = settings.addChangeObserver { change in
            if case .configuration = change {
                changes.append(settings.configuration.request(text: "test"))
            }
        }
        defer { settings.removeChangeObserver(observerID) }
        settings.model = .seedTTS3
        #expect(changes.count == 1 && changes[0].normalizedVoiceID == TTSModelID.seedTTS3.defaultVoiceID)
        settings.maxSpeechRate = 9
        #expect(settings.maxSpeechRate == 2)
        let count = changes.count
        settings.maxSpeechRate = 9
        #expect(changes.count == count)
        settings.volume = -1
        #expect(settings.volume == 0)
        settings.isEnabled = true
        let restored = AINarrationSettings(defaults: defaults)
        #expect(restored.configuration == settings.configuration && restored.isEnabled && restored.volume == 0)

        let keychain = InMemoryKeychain()
        let credentialStore = AICredentialStore(
            service: "wisimi.refactor-token.\(UUID().uuidString)",
            operations: keychain.operations
        )
        defer { try? credentialStore.delete(for: .openRouter) }
        let http = URLSessionConfiguration.ephemeral
        http.protocolClasses = [HTTPStub.self]
        let session = URLSession(configuration: http)
        let configURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisimi-tts-account-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: configURL) }
        let accountStore = AIProviderAccountStore(
            credentialStore: credentialStore,
            session: session,
            configURL: configURL
        )
        let connection = AINarrationSettings(
            defaults: defaults,
            accountStore: accountStore
        )

        connection.model = .edge
        HTTPStub.respond = { _ in (200, "") }
        HTTPStub.payload = Data(#"{"data":{"label":"test","limit":10,"limit_remaining":10,"usage":0,"is_free_tier":false}}"#.utf8)
        await accountStore.verifyAndSave(providerID: .openRouter, candidateToken: " test ")
        #expect(connection.isPaidTTSAvailable && connection.model == .edge)
        #expect(try credentialStore.load(for: .openRouter) == "test")

        connection.model = .qwenAudioFlash
        #expect(connection.model == .qwenAudioFlash)

        HTTPStub.respond = { _ in (200, #"{"data":[{"id":"gpt-4o"}]}"#) }
        HTTPStub.payload = nil
        await accountStore.verifyAndSave(
            providerID: .customOpenAI,
            baseURLString: "https://relay.example.com/v1",
            candidateToken: "sk-custom-tts-guard"
        )
        #expect(!connection.isPaidTTSAvailable)
        #expect(connection.model == .edge)
        #expect(try connection.paidTTSToken() == nil)

        // Switch back to OpenRouter restores paid TTS availability
        accountStore.selectProvider(.openRouter)
        #expect(connection.isPaidTTSAvailable && connection.model == .edge)

        try accountStore.deleteToken(for: .openRouter)
        #expect(!connection.isPaidTTSAvailable && connection.model == .edge)
    }

    @Test(.tags(.deviceSmoke))
    func keychainItemAndErrorMapping() throws {
        let keychain = InMemoryKeychain()
        let store = KeychainItem(
            service: "wisimi.refactor.\(UUID().uuidString)",
            account: "test",
            operations: keychain.operations
        )
        defer { try? store.delete() }
        #expect(try store.load() == nil)
        try store.save(Data("first".utf8))
        try store.save(Data("second".utf8))
        #expect(try store.load() == Data("second".utf8))
        try store.delete()
        try store.delete()
        #expect(try store.load() == nil)

        let restricted = KeychainItem(
            service: store.service,
            account: store.account,
            accessibility: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            synchronizable: false,
            operations: keychain.operations
        )
        try restricted.save(Data("retained".utf8))

        var failure: OSStatus = errSecAuthFailed
        let operations = KeychainOperations(
            read: { _ in (failure, nil) },
            update: { _, _ in failure },
            add: { _ in errSecAuthFailed },
            delete: { _ in failure }
        )
        let failing = KeychainItem(service: store.service, account: "errors", operations: operations)
        do {
            _ = try failing.load()
            Issue.record("Read failure must be reported")
        } catch let error as KeychainError { #expect(error.errorDescription != nil) }
        do {
            try failing.save(Data())
            Issue.record("Update failure must be reported")
        } catch let error as KeychainError { #expect(error.status == errSecAuthFailed) }
        failure = errSecItemNotFound
        do {
            try failing.save(Data())
            Issue.record("Add failure must be reported")
        } catch let error as KeychainError { #expect(error.status == errSecAuthFailed) }
        failure = errSecAuthFailed
        do {
            try failing.delete()
            Issue.record("Delete failure must be reported")
        } catch let error as KeychainError { #expect(error.status == errSecAuthFailed) }
        #expect(try restricted.load() == Data("retained".utf8))
    }

    @Test func aiCredentialStore() throws {
        let keychain = InMemoryKeychain()
        let basic = AICredentialStore(
            service: "wisimi.ai.self-check.\(UUID().uuidString)",
            operations: keychain.operations
        )
        defer {
            try? basic.delete(for: .openRouter)
            try? basic.delete(for: .customOpenAI)
        }
        #expect(!basic.isConfigured(for: .openRouter))
        try basic.save("self-check-first", for: .openRouter)
        try basic.save("relay-secret", for: .customOpenAI)
        #expect(basic.isConfigured(for: .openRouter))
        #expect(basic.isConfigured(for: .customOpenAI))
        try basic.save("self-check-replaced", for: .openRouter)
        #expect(try basic.load(for: .openRouter) == "self-check-replaced")
        #expect(try basic.load(for: .customOpenAI) == "relay-secret")
        try basic.delete(for: .openRouter)
        #expect(!basic.isConfigured(for: .openRouter))
        #expect(basic.isConfigured(for: .customOpenAI))

        let service = "wisimi.refactor-token-errors.\(UUID().uuidString)"
        let token = AICredentialStore(service: service, operations: keychain.operations)
        defer { try? token.delete(for: .openRouter) }
        var storedAccessibility: CFString?
        var storedValue: Data? = Data("existing-token".utf8)
        let background = AICredentialStore(
            service: service,
            operations: KeychainOperations(
                read: { _ in (errSecSuccess, storedValue) },
                update: { _, attributes in
                    storedAccessibility = attributes[kSecAttrAccessible as String] as! CFString?
                    storedValue = attributes[kSecValueData as String] as? Data
                    return errSecSuccess
                },
                add: { _ in errSecSuccess },
                delete: { _ in errSecSuccess }
            )
        )
        try background.prepareForBackgroundAccess()
        #expect(storedAccessibility == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
        #expect(storedValue == Data("existing-token".utf8))

        let blockedConfigURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisimi-blocked-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: blockedConfigURL) }
        let blockedStore = AIProviderAccountStore(
            credentialStore: AICredentialStore(operations: KeychainOperations(
                read: { _ in (errSecInteractionNotAllowed, nil) },
                update: { _, _ in errSecInteractionNotAllowed },
                add: { _ in errSecInteractionNotAllowed },
                delete: { _ in errSecInteractionNotAllowed }
            )),
            configURL: blockedConfigURL
        )
        let blockedSettings = AINarrationSettings(accountStore: blockedStore)
        do {
            _ = try blockedSettings.paidTTSToken()
            Issue.record("Locked Keychain must not be treated as missing token")
        } catch let error as AICredentialStoreError { #expect(error.errorDescription != nil) }
        do {
            try token.save("  ", for: .openRouter)
            Issue.record("Empty token must fail")
        } catch let error as AICredentialStoreError { #expect(error.errorDescription != nil) }

        let raw = KeychainItem(service: service, account: AIProviderID.openRouter.rawValue, synchronizable: false, operations: keychain.operations)
        try raw.save(Data([0xff]))
        do {
            _ = try token.load(for: .openRouter)
            Issue.record("Malformed stored token must fail")
        } catch let error as AICredentialStoreError { #expect(error.errorDescription != nil) }

        let failure = KeychainOperations(
            read: { _ in (errSecAuthFailed, nil) },
            update: { _, _ in errSecAuthFailed },
            add: { _ in errSecAuthFailed },
            delete: { _ in errSecAuthFailed }
        )
        let failed = AICredentialStore(service: service, operations: failure)
        do {
            _ = try failed.load(for: .openRouter)
            Issue.record("Load error must be mapped")
        } catch let error as AICredentialStoreError { #expect(error.errorDescription != nil) }
        do {
            try failed.save("test", for: .openRouter)
            Issue.record("Save error must be mapped")
        } catch let error as AICredentialStoreError { #expect(error.errorDescription != nil) }
        do {
            try failed.delete(for: .openRouter)
            Issue.record("Delete error must be mapped")
        } catch let error as AICredentialStoreError { #expect(error.errorDescription != nil) }
    }
}
