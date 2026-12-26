import Foundation
import Security
import Testing
@testable import Wisimi
import WisimiCore

@Suite("TTS, Settings, and Keychain", .serialized)
@MainActor
struct TTSTests {
    @Test func ttsModelsAndCache() {
        #expect(TTSModelID.allCases == [.edge])
        #expect(TTSModelID.edge.speechRateRange == (1...1.25))
        #expect(TTSModelID.edge.capabilities.supportsVoiceSelection == false)
        #expect(TTSModelID.edge.defaultVoiceID == "zh-CN-XiaoxiaoNeural")
        #expect(TTSModelID(rawValue: "fish-audio/s3-pro:free") == nil)
        #expect(TTSModelID(rawValue: "qwen/qwen-audio-3.1-tts-flash") == nil)
        #expect(TTSModelID(rawValue: "bytedance-seed/seed-tts-3-0") == nil)
        #expect(TTSModelID(rawValue: "minimax/speech-2.8-turbo") == nil)

        let base = TTSSynthesisRequest(
            model: .edge,
            voiceID: TTSModelID.edge.defaultVoiceID,
            text: "你好",
            speechRate: 1
        )
        #expect(TTSCache.url(for: base).pathExtension == "mp3")
        #expect(TTSCache.fingerprint(for: base) == TTSCache.fingerprint(for: base))
        #expect(TTSCache.fingerprint(for: base) != TTSCache.fingerprint(for: TTSSynthesisRequest(model: .edge, voiceID: base.voiceID, text: "再见", speechRate: base.speechRate)))
        #expect(TTSCache.fingerprint(for: base) != TTSCache.fingerprint(for: TTSSynthesisRequest(model: .edge, voiceID: base.voiceID, text: base.text, speechRate: 1.2)))

        let invalidAudio = FileManager.default.temporaryDirectory.appendingPathComponent("invalid-audio-\(UUID().uuidString).mp3")
        defer { try? FileManager.default.removeItem(at: invalidAudio) }
        try? Data("not audio".utf8).write(to: invalidAudio)
        #expect(!TTSCache.containsValidAudio(at: invalidAudio))
        TTSCache.removeIfInvalid(at: invalidAudio)
        #expect(!FileManager.default.fileExists(atPath: invalidAudio.path))

        // Cache pruning evicts oldest .mp3 files beyond maxFiles
        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("tts-prune-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        for index in 0..<4 {
            let file = cacheDir.appendingPathComponent("item-\(index).mp3")
            try? Data(repeating: UInt8(index), count: 16).write(to: file)
            try? FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: Double(1000 + index))],
                ofItemAtPath: file.path
            )
        }
        TTSCache.pruneIfNeeded(in: cacheDir, maxBytes: 1_000_000, maxFiles: 2)
        #expect(!FileManager.default.fileExists(atPath: cacheDir.appendingPathComponent("item-0.mp3").path))
        #expect(!FileManager.default.fileExists(atPath: cacheDir.appendingPathComponent("item-1.mp3").path))
        #expect(FileManager.default.fileExists(atPath: cacheDir.appendingPathComponent("item-2.mp3").path))
        #expect(FileManager.default.fileExists(atPath: cacheDir.appendingPathComponent("item-3.mp3").path))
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

    @Test func ttsCoordinatorDeduplicationAndCaching() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let edge = SpeechStub()
        let synthesis = TTSCoordinator(edge: edge, cacheDirectory: directory)
        func request(_ text: String) -> TTSSynthesisRequest {
            TTSSynthesisRequest(model: .edge, voiceID: TTSModelID.edge.defaultVoiceID, text: text, speechRate: 1)
        }

        edge.shouldSuspend = true
        let prefetch = Task { try await synthesis.audio(for: request("shared")) }
        try await waitUntil { edge.pending != nil }
        let current = Task { try await synthesis.audio(for: request("shared")) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(edge.requests.count == 1)
        edge.pending?.resume(); edge.pending = nil
        let prefetched = try await prefetch.value
        let playing = try await current.value
        #expect(prefetched.url == playing.url)

        edge.shouldSuspend = false
        edge.requests = []
        let first = try await synthesis.audio(for: request("cached"))
        #expect(TTSCache.containsValidAudio(at: first.url))
        _ = try await synthesis.audio(for: request("cached"))
        #expect(edge.requests.count == 1)
        #expect(synthesis.cachedAudio(for: request("cached")) == first.url)
        #expect(synthesis.cachedAudio(for: request("unknown")) == nil)

        edge.invalidAudio = true
        do {
            _ = try await synthesis.audio(for: request("invalid-audio"))
            Issue.record("Invalid audio must not be cached")
        } catch let error as TTSSynthesisError {
            #expect(error == .invalidResponse)
        }
        #expect(synthesis.cachedAudio(for: request("invalid-audio")) == nil)

        edge.invalidAudio = false
        let attempts = edge.requests.count
        for _ in 0..<5 {
            do {
                _ = try await synthesis.audio(for: request("invalid-audio"))
            } catch let error as TTSSynthesisError {
                #expect(error == .invalidResponse)
            }
        }
        #expect(edge.requests.count == attempts)
        synthesis.reset()
        _ = try await synthesis.audio(for: request("invalid-audio"))
        let edgeCount = edge.requests.count
        _ = try await synthesis.audio(for: request("invalid-audio"))
        #expect(edge.requests.count == edgeCount)

        edge.shouldSuspend = true
        let old = Task { try await synthesis.audio(for: request("old-session")) }
        try await waitUntil { edge.pending != nil }
        synthesis.reset()
        edge.pending?.resume(); edge.pending = nil
        do {
            _ = try await old.value
            Issue.record("Old session must be cancelled")
        } catch is CancellationError {}
        #expect(synthesis.cachedAudio(for: request("old-session")) == nil)

        edge.shouldSuspend = false
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await synthesis.audio(for: request("cancelled-before-cache"))
        }
        do {
            _ = try await cancelled.value
            Issue.record("Cancelled request must fail")
        } catch is CancellationError {}

        // Transient transport error must NOT be negative-cached for the whole session
        edge.invalidAudio = false
        edge.failures = [TTSSynthesisError.transport]
        do {
            _ = try await synthesis.audio(for: request("transient-retry"))
            Issue.record("Expected transient transport error")
        } catch let error as TTSSynthesisError {
            #expect(error == .transport)
        }
        let recovered = try await synthesis.audio(for: request("transient-retry"))
        #expect(TTSCache.containsValidAudio(at: recovered.url))
    }

    @Test func ttsMixSettings() throws {
        let suite = "RefactorSettings-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AINarrationSettings(defaults: defaults)
        #expect(settings.isEnabled == false)
        #expect(settings.isAIFilterEnabled == true)
        #expect(settings.volume == 0.5)
        #expect(settings.maxSpeechRate == 1.25)
        #expect(settings.model == .edge)
        #expect(settings.voiceID == TTSModelID.edge.defaultVoiceID)

        var changes: [TTSSynthesisRequest] = []
        var filterChanges: [Bool] = []
        let observerID = settings.addChangeObserver { change in
            switch change {
            case .configuration:
                changes.append(settings.configuration.request(text: "test"))
            case .isAIFilterEnabled(let enabled):
                filterChanges.append(enabled)
            case .volume, .isEnabled:
                break
            }
        }
        defer { settings.removeChangeObserver(observerID) }
        settings.maxSpeechRate = 1.0
        #expect(changes.count == 1 && changes[0].effectiveSpeechRate == 1.0)
        settings.maxSpeechRate = 0.2
        #expect(settings.maxSpeechRate == 1.0)
        let count = changes.count
        settings.maxSpeechRate = 0.2
        #expect(changes.count == count)
        settings.volume = -1
        #expect(settings.volume == 0)
        settings.isEnabled = true
        settings.isAIFilterEnabled = false
        settings.isAIFilterEnabled = false
        #expect(filterChanges == [false])
        let restored = AINarrationSettings(defaults: defaults)
        #expect(restored.configuration == settings.configuration && restored.isEnabled && restored.volume == 0 && !restored.isAIFilterEnabled)
        settings.isAIFilterEnabled = true
        #expect(filterChanges == [false, true])
        #expect(AINarrationSettings(defaults: defaults).isAIFilterEnabled)

        // Legacy persisted OpenRouter model falls back cleanly to .edge
        defaults.set("qwen/qwen-audio-3.1-tts-flash", forKey: "TTSMixSettings.model")
        let fallbackRestored = AINarrationSettings(defaults: defaults)
        #expect(fallbackRestored.model == .edge)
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

        let blockedStore = AICredentialStore(operations: KeychainOperations(
            read: { _ in (errSecInteractionNotAllowed, nil) },
            update: { _, _ in errSecInteractionNotAllowed },
            add: { _ in errSecInteractionNotAllowed },
            delete: { _ in errSecInteractionNotAllowed }
        ))
        do {
            _ = try blockedStore.load(for: .openRouter)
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
