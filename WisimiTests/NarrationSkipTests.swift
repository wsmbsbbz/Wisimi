import AVFoundation
import Foundation
import Testing
@testable import Wisimi
import WisimiCore

@Suite("Narration Skip Classifier and Store", .serialized)
struct NarrationSkipTests {
    private static func makeEndpoint(apiKey: String = "sk-test-token") throws -> AIResolvedEndpoint {
        try AIResolvedEndpoint(profile: .openRouterDefault, apiKey: apiKey)
    }

    private static func makeChatResponse(
        content: String?,
        finishReason: String? = "stop",
        statusCode: Int = 200
    ) throws -> (Data, URLResponse) {
        var choice: [String: Any] = [:]
        var message: [String: Any] = [:]
        if let content {
            message["content"] = content
        }
        choice["message"] = message
        if let finishReason {
            choice["finish_reason"] = finishReason
        }
        let body: [String: Any] = [
            "choices": [choice],
            "usage": ["prompt_tokens": 120, "completion_tokens": 12]
        ]
        let data = try JSONSerialization.data(withJSONObject: body)
        let response = try #require(HTTPURLResponse(
            url: AIProviderProfile.openRouterDefault.chatCompletionsURL,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        ))
        return (data, response)
    }

    @Test func cloudClassifierPayloadFilteringAndEmptyBatchBypass() async throws {
        let transport = StubAITransport()
        let classifier = CloudNarrationSkipClassifier(transport: transport)
        let endpoint = try Self.makeEndpoint()

        let emptySkipped = try await classifier.classifySkipIndices(
            batch: ["", "   ", "\n\t"],
            contextLines: ["前一句"],
            modelID: "deepseek/deepseek-chat",
            endpoint: endpoint
        )
        #expect(emptySkipped.isEmpty)
        #expect(await transport.sentRequests.isEmpty)

        await transport.enqueue(.success(try Self.makeChatResponse(
            content: "```json\n{\"skip\":[0, 1, 4, 99, -1]}\n```"
        )))

        let skipped = try await classifier.classifySkipIndices(
            batch: ["", "嗯啊", "   ", "晚安", "哈啊"],
            contextLines: ["太早的上下文", "前两句", "前一句"],
            modelID: "deepseek/deepseek-chat",
            endpoint: endpoint
        )
        #expect(skipped == Set([1, 4]))

        let requests = await transport.sentRequests
        #expect(requests.count == 1)
        let req = try #require(requests.first)
        #expect(req.url == endpoint.profile.chatCompletionsURL)
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test-token")

        let reqBody = try #require(req.httpBody)
        let reqJSON = try #require(JSONSerialization.jsonObject(with: reqBody) as? [String: Any])
        #expect(reqJSON["model"] as? String == "deepseek/deepseek-chat")
        #expect(reqJSON["temperature"] as? Double == 0.0)
        #expect(reqJSON["provider"] == nil)

        let messages = try #require(reqJSON["messages"] as? [[String: Any]])
        #expect(messages.count == 2)
        let userContent = try #require(messages[1]["content"] as? String)
        let payload = try #require(JSONSerialization.jsonObject(with: Data(userContent.utf8)) as? [String: Any])
        #expect(payload["context"] as? [String] == ["前两句", "前一句"])
        let items = try #require(payload["items"] as? [[String: Any]])
        #expect(items.count == 3)
        #expect(items.compactMap { $0["i"] as? Int } == [1, 3, 4])
        #expect(items.compactMap { $0["text"] as? String } == ["嗯啊", "晚安", "哈啊"])

        await transport.enqueue(.success(try Self.makeChatResponse(content: #"{"skip":[0,1,2,3,4,5,6,7,8]}"#)))
        let highRatioSkipped = try await classifier.classifySkipIndices(
            batch: (0..<10).map { "啊\($0)" },
            contextLines: [],
            modelID: "deepseek/deepseek-chat",
            endpoint: endpoint
        )
        #expect(highRatioSkipped.count == 9)
    }

    @Test func cloudClassifierErrorBoundaries() async throws {
        let transport = StubAITransport()
        let classifier = CloudNarrationSkipClassifier(transport: transport)
        let endpoint = try Self.makeEndpoint()

        let failOpenPayloads: [(Data, URLResponse)] = [
            try Self.makeChatResponse(content: #"{"skip":[0]}"#, finishReason: "content_filter"),
            (
                Data(#"{"choices":[]}"#.utf8),
                try #require(HTTPURLResponse(url: endpoint.profile.chatCompletionsURL, statusCode: 200, httpVersion: nil, headerFields: nil))
            ),
            try Self.makeChatResponse(content: nil),
            try Self.makeChatResponse(content: "   "),
            try Self.makeChatResponse(content: "I cannot fulfill this request due to content policy."),
            try Self.makeChatResponse(content: "not json at all"),
            try Self.makeChatResponse(content: "{}")
        ]

        for payload in failOpenPayloads {
            await transport.enqueue(.success(payload))
            do {
                _ = try await classifier.classifySkipIndices(
                    batch: ["嗯啊"],
                    contextLines: [],
                    modelID: "deepseek/deepseek-chat",
                    endpoint: endpoint
                )
                Issue.record("Expected batchFailOpen error")
            } catch let error as NarrationSkipBatchError {
                guard case .batchFailOpen = error else {
                    Issue.record("Expected batchFailOpen, got \(error)")
                    continue
                }
            }
        }

        for statusCode in [401, 402, 404, 429, 500, 503] {
            let response = try #require(HTTPURLResponse(
                url: endpoint.profile.chatCompletionsURL,
                statusCode: statusCode,
                httpVersion: nil,
                headerFields: nil
            ))
            await transport.enqueue(.success((Data(), response)))
            do {
                _ = try await classifier.classifySkipIndices(
                    batch: ["嗯啊"],
                    contextLines: [],
                    modelID: "deepseek/deepseek-chat",
                    endpoint: endpoint
                )
                Issue.record("Expected abortTrack for HTTP \(statusCode)")
            } catch let error as NarrationSkipBatchError {
                #expect(error == .abortTrack(reason: "http\(statusCode)"))
            }
        }

        for urlError in [URLError(.timedOut), URLError(.notConnectedToInternet)] {
            await transport.enqueue(.failure(urlError))
            do {
                _ = try await classifier.classifySkipIndices(
                    batch: ["嗯啊"],
                    contextLines: [],
                    modelID: "deepseek/deepseek-chat",
                    endpoint: endpoint
                )
                Issue.record("Expected abortTrack for \(urlError)")
            } catch let error as NarrationSkipBatchError {
                guard case .abortTrack = error else {
                    Issue.record("Expected abortTrack, got \(error)")
                    continue
                }
            }
        }

        await transport.enqueue(.failure(URLError(.cancelled)))
        await #expect(throws: CancellationError.self) {
            _ = try await classifier.classifySkipIndices(
                batch: ["嗯啊"],
                contextLines: [],
                modelID: "deepseek/deepseek-chat",
                endpoint: endpoint
            )
        }
    }

    @Test func storeMissingCredentialAndTransientAbortDoNotNegativeCache() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisimi-skip-cred-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let endpointState = MutableEndpointState()
        let classifier = StubSkipClassifier()
        let store = NarrationSkipStore(
            localWorksDirectory: root.appendingPathComponent("LocalWorks", isDirectory: true),
            cachesDirectory: root.appendingPathComponent("Caches", isDirectory: true),
            classifier: classifier,
            endpointProvider: { try await endpointState.resolve() }
        )

        let lines = ["早安", "嗯啊"]
        let modelID = "deepseek/deepseek-chat"
        let fp = NarrationSkipFingerprint.compute(narrationLines: lines, modelID: modelID)
        let workID = UUID()

        let missingResult = await store.classify(
            narrationLines: lines,
            fingerprint: fp,
            localWorkID: workID,
            modelID: modelID,
            prioritizedLineIndex: 0
        )
        #expect(missingResult == nil)
        #expect(await classifier.calls.isEmpty)
        let sidecar = store.sidecarURL(fingerprint: fp, localWorkID: workID)
        #expect(!FileManager.default.fileExists(atPath: sidecar.path))

        await endpointState.setEndpoint(try Self.makeEndpoint())
        await classifier.enqueue(.failure(NarrationSkipBatchError.abortTrack(reason: "http500")))

        let aborted = await store.classify(
            narrationLines: lines,
            fingerprint: fp,
            localWorkID: workID,
            modelID: modelID,
            prioritizedLineIndex: 0
        )
        #expect(aborted == nil)
        #expect(!FileManager.default.fileExists(atPath: sidecar.path))

        await classifier.enqueue(.success(Set([1])))
        let recovered = await store.classify(
            narrationLines: lines,
            fingerprint: fp,
            localWorkID: workID,
            modelID: modelID,
            prioritizedLineIndex: 0
        )
        #expect(recovered?.skippedIndices == Set([1]))
        #expect(FileManager.default.fileExists(atPath: sidecar.path))
    }

    @Test func storeBatchFailOpenAtomicPersistenceAndSidecarInvalidation() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisimi-skip-persist-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let localDir = root.appendingPathComponent("LocalWorks", isDirectory: true)
        let cachesDir = root.appendingPathComponent("Caches", isDirectory: true)
        let endpoint = try Self.makeEndpoint()
        let classifier = StubSkipClassifier()

        let store = NarrationSkipStore(
            localWorksDirectory: localDir,
            cachesDirectory: cachesDir,
            classifier: classifier,
            endpointProvider: { endpoint }
        )

        let lines = (0..<150).map { "第\($0)句" }
        let modelID = "deepseek/deepseek-chat"
        let fp = NarrationSkipFingerprint.compute(narrationLines: lines, modelID: modelID)
        let workID = UUID()

        await classifier.enqueue(.success(Set([2, 5])))
        await classifier.enqueue(.failure(NarrationSkipBatchError.batchFailOpen(reason: "contentFilter")))

        let callbackRecorder = BatchCallbackRecorder()
        let map = await store.classify(
            narrationLines: lines,
            fingerprint: fp,
            localWorkID: workID,
            modelID: modelID,
            prioritizedLineIndex: 120
        ) { updated in
            callbackRecorder.record(updated)
        }

        let completed = try #require(map)
        #expect(completed.skippedIndices == Set([102, 105]))
        #expect(completed.completedBatches == 2)
        #expect(completed.totalBatches == 2)
        #expect(completed.isComplete)
        #expect(await callbackRecorder.snapshots == [Set([102, 105])])

        let calls = await classifier.calls
        #expect(calls.count == 2)
        #expect(calls[0].batch.count == 50)
        #expect(calls[0].batch.first == "第100句")
        #expect(calls[0].contextLines == ["第98句", "第99句"])
        #expect(calls[1].batch.count == 100)
        #expect(calls[1].batch.first == "第0句")
        #expect(calls[1].contextLines.isEmpty)

        let localSidecar = store.sidecarURL(fingerprint: fp, localWorkID: workID)
        #expect(localSidecar.path.hasPrefix(localDir.appendingPathComponent(workID.uuidString).appendingPathComponent("narration-skip").path))
        #expect(FileManager.default.fileExists(atPath: localSidecar.path))

        let freshClassifier = StubSkipClassifier()
        let freshStore = NarrationSkipStore(
            localWorksDirectory: localDir,
            cachesDirectory: cachesDir,
            classifier: freshClassifier,
            endpointProvider: { endpoint }
        )
        let reloaded = await freshStore.classify(
            narrationLines: lines,
            fingerprint: fp,
            localWorkID: workID,
            modelID: modelID,
            prioritizedLineIndex: 0
        )
        #expect(reloaded?.skippedIndices == Set([102, 105]))
        #expect(await freshClassifier.calls.isEmpty)

        let mismatchedModel = await freshStore.cachedMap(
            fingerprint: fp,
            localWorkID: workID,
            modelID: "other/model"
        )
        #expect(mismatchedModel == nil)

        try Data("corrupt-json".utf8).write(to: localSidecar)
        #expect(await freshStore.cachedMap(fingerprint: fp, localWorkID: workID, modelID: modelID) == nil)

        try FileManager.default.removeItem(at: localSidecar)
        #expect(await store.cachedMap(fingerprint: fp, localWorkID: workID, modelID: modelID) == nil)

        await classifier.enqueue(.success(Set([0])))
        let onlineLines = ["嗯哼", "你好"]
        let onlineFP = NarrationSkipFingerprint.compute(narrationLines: onlineLines, modelID: modelID)
        let onlineMap = await store.classify(
            narrationLines: onlineLines,
            fingerprint: onlineFP,
            localWorkID: nil,
            modelID: modelID,
            prioritizedLineIndex: 0
        )
        #expect(onlineMap?.skippedIndices == Set([0]))
        let onlineSidecar = store.sidecarURL(fingerprint: onlineFP, localWorkID: nil)
        #expect(onlineSidecar.path.hasPrefix(cachesDir.appendingPathComponent("narration-skip").path))
        #expect(FileManager.default.fileExists(atPath: onlineSidecar.path))
    }

    @Test func storeDeduplicatesConcurrentRequestsForSameFingerprint() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisimi-skip-dedup-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let endpoint = try Self.makeEndpoint()
        let classifier = StubSkipClassifier()
        await classifier.setSuspendBeforeReturning(true)
        await classifier.enqueue(.success(Set([1])))

        let store = NarrationSkipStore(
            localWorksDirectory: root.appendingPathComponent("LocalWorks", isDirectory: true),
            cachesDirectory: root.appendingPathComponent("Caches", isDirectory: true),
            classifier: classifier,
            endpointProvider: { endpoint }
        )

        let lines = ["早安", "嗯啊"]
        let modelID = "deepseek/deepseek-chat"
        let fp = NarrationSkipFingerprint.compute(narrationLines: lines, modelID: modelID)
        let rec1 = BatchCallbackRecorder()
        let rec2 = BatchCallbackRecorder()

        let task1 = Task {
            await store.classify(
                narrationLines: lines,
                fingerprint: fp,
                localWorkID: nil,
                modelID: modelID,
                prioritizedLineIndex: 0
            ) { rec1.record($0) }
        }
        try await waitUntilMainActor { await classifier.hasPendingWaiter }

        let task2 = Task {
            await store.classify(
                narrationLines: lines,
                fingerprint: fp,
                localWorkID: nil,
                modelID: modelID,
                prioritizedLineIndex: 0
            ) { rec2.record($0) }
        }
        try await Task.sleep(for: .milliseconds(30))
        await classifier.releasePending()

        let result1 = await task1.value
        let result2 = await task2.value
        #expect(result1?.skippedIndices == Set([1]))
        #expect(result2?.skippedIndices == Set([1]))
        #expect(await classifier.calls.count == 1)
        #expect(await rec1.snapshots == [Set([1])])
        #expect(await rec2.snapshots == [Set([1])])
    }

    @Test func http200ErrorEnvelopeHTMLAndFinishReasonErrorAbortWithoutNegativeCache() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisimi-skip-http200-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let endpoint = try Self.makeEndpoint()
        let modelID = "deepseek/deepseek-chat"
        let twoBatchLines = (0..<120).map { "第\($0)句" }
        let fp = NarrationSkipFingerprint.compute(narrationLines: twoBatchLines, modelID: modelID)
        let okResponse = try #require(HTTPURLResponse(
            url: endpoint.profile.chatCompletionsURL,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        ))

        let abortCases: [(name: String, payload: (Data, URLResponse), expectedReason: String)] = [
            (
                "errorEnvelope",
                (Data(#"{"error":{"message":"upstream overloaded","code":502}}"#.utf8), okResponse),
                "invalidEnvelope"
            ),
            (
                "htmlCaptivePortal",
                (Data("<html>captive portal</html>".utf8), okResponse),
                "invalidEnvelope"
            ),
            (
                "finishReasonErrorLower",
                try Self.makeChatResponse(content: #"{"skip":[]}"#, finishReason: "error"),
                "finishReasonError"
            ),
            (
                "finishReasonErrorUpper",
                try Self.makeChatResponse(content: #"{"skip":[]}"#, finishReason: "ERROR"),
                "finishReasonError"
            )
        ]

        for abortCase in abortCases {
            let directTransport = StubAITransport()
            let directClassifier = CloudNarrationSkipClassifier(transport: directTransport)
            await directTransport.enqueue(.success(abortCase.payload))
            do {
                _ = try await directClassifier.classifySkipIndices(
                    batch: ["嗯啊"],
                    contextLines: [],
                    modelID: modelID,
                    endpoint: endpoint
                )
                Issue.record("Expected abortTrack for \(abortCase.name)")
            } catch let error as NarrationSkipBatchError {
                #expect(error == .abortTrack(reason: abortCase.expectedReason))
            }

            let workID = UUID()
            let storeTransport = StubAITransport()
            await storeTransport.enqueue(.success(abortCase.payload))
            await storeTransport.enqueue(.success(try Self.makeChatResponse(content: #"{"skip":[0]}"#)))
            let store = NarrationSkipStore(
                localWorksDirectory: root.appendingPathComponent("LocalWorks", isDirectory: true),
                cachesDirectory: root.appendingPathComponent("Caches", isDirectory: true),
                classifier: CloudNarrationSkipClassifier(transport: storeTransport),
                endpointProvider: { endpoint }
            )
            let result = await store.classify(
                narrationLines: twoBatchLines,
                fingerprint: fp,
                localWorkID: workID,
                modelID: modelID,
                prioritizedLineIndex: 0
            )
            #expect(result == nil)
            #expect(await storeTransport.sentRequests.count == 1)
            let sidecar = store.sidecarURL(fingerprint: fp, localWorkID: workID)
            #expect(!FileManager.default.fileExists(atPath: sidecar.path))
            #expect(await store.cachedMap(fingerprint: fp, localWorkID: workID, modelID: modelID) == nil)
        }

        let filterDirectTransport = StubAITransport()
        let filterDirectClassifier = CloudNarrationSkipClassifier(transport: filterDirectTransport)
        await filterDirectTransport.enqueue(.success(
            try Self.makeChatResponse(content: #"{"skip":[0]}"#, finishReason: "CONTENT_FILTER")
        ))
        do {
            _ = try await filterDirectClassifier.classifySkipIndices(
                batch: ["嗯啊"],
                contextLines: [],
                modelID: modelID,
                endpoint: endpoint
            )
            Issue.record("Expected batchFailOpen for CONTENT_FILTER")
        } catch let error as NarrationSkipBatchError {
            #expect(error == .batchFailOpen(reason: "contentFilter"))
        }

        let filterWorkID = UUID()
        let filterStoreTransport = StubAITransport()
        await filterStoreTransport.enqueue(.success(
            try Self.makeChatResponse(content: #"{"skip":[0]}"#, finishReason: "CONTENT_FILTER")
        ))
        await filterStoreTransport.enqueue(.success(
            try Self.makeChatResponse(content: #"{"skip":[1]}"#, finishReason: "stop")
        ))
        let filterStore = NarrationSkipStore(
            localWorksDirectory: root.appendingPathComponent("LocalWorks", isDirectory: true),
            cachesDirectory: root.appendingPathComponent("Caches", isDirectory: true),
            classifier: CloudNarrationSkipClassifier(transport: filterStoreTransport),
            endpointProvider: { endpoint }
        )
        let filterResult = await filterStore.classify(
            narrationLines: twoBatchLines,
            fingerprint: fp,
            localWorkID: filterWorkID,
            modelID: modelID,
            prioritizedLineIndex: 0
        )
        let completed = try #require(filterResult)
        #expect(await filterStoreTransport.sentRequests.count == 2)
        #expect(completed.skippedIndices == Set([101]))
        #expect(completed.completedBatches == 2)
        #expect(completed.totalBatches == 2)
        let filterSidecar = filterStore.sidecarURL(fingerprint: fp, localWorkID: filterWorkID)
        #expect(FileManager.default.fileExists(atPath: filterSidecar.path))
    }
}

private func waitUntilMainActor(_ condition: @escaping @Sendable () async -> Bool) async throws {
    for _ in 0..<200 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw TestWaitError.timedOut
}

@MainActor
private final class BatchCallbackRecorder {
    private(set) var snapshots: [Set<Int>] = []

    func record(_ indices: Set<Int>) {
        snapshots.append(indices)
    }
}

private actor MutableEndpointState {
    private var endpoint: AIResolvedEndpoint?
    private(set) var resolveCount = 0

    func setEndpoint(_ endpoint: AIResolvedEndpoint?) {
        self.endpoint = endpoint
    }

    func resolve() throws -> AIResolvedEndpoint {
        resolveCount += 1
        guard let endpoint else {
            throw AISubtitleError.cloudCredentialMissing
        }
        return endpoint
    }
}

private actor StubAITransport: AIRequestTransport {
    private(set) var sentRequests: [URLRequest] = []
    private var responses: [Result<(Data, URLResponse), Error>] = []

    func enqueue(_ result: Result<(Data, URLResponse), Error>) {
        responses.append(result)
    }

    func send(_ request: URLRequest, taskKey _: String) async throws -> (Data, URLResponse) {
        sentRequests.append(request)
        guard !responses.isEmpty else {
            throw URLError(.badServerResponse)
        }
        return try responses.removeFirst().get()
    }
}

private actor StubSkipClassifier: NarrationSkipClassifying {
    struct Call: Sendable {
        let batch: [String]
        let contextLines: [String]
        let modelID: String
    }

    private(set) var calls: [Call] = []
    private(set) var cancelledCount = 0
    private var responses: [Result<Set<Int>, Error>] = []
    private var suspendBeforeReturning = false
    private var pendingContinuation: CheckedContinuation<Void, Error>?

    var hasPendingWaiter: Bool {
        pendingContinuation != nil
    }

    func enqueue(_ result: Result<Set<Int>, Error>) {
        responses.append(result)
    }

    func setSuspendBeforeReturning(_ value: Bool) {
        suspendBeforeReturning = value
    }

    func releasePending() {
        pendingContinuation?.resume()
        pendingContinuation = nil
    }

    private func cancelPending() {
        guard let continuation = pendingContinuation else { return }
        cancelledCount += 1
        pendingContinuation = nil
        continuation.resume(throwing: CancellationError())
    }

    func classifySkipIndices(
        batch: [String],
        contextLines: [String],
        modelID: String,
        endpoint _: AIResolvedEndpoint
    ) async throws -> Set<Int> {
        calls.append(Call(batch: batch, contextLines: contextLines, modelID: modelID))
        if suspendBeforeReturning {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled {
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    pendingContinuation = cont
                }
            } onCancel: {
                Task { await self.cancelPending() }
            }
        }
        guard !responses.isEmpty else {
            return []
        }
        return try responses.removeFirst().get()
    }
}

@Suite("WorkAudioPlayer Narration Skip Integration", .serialized)
@MainActor
struct WorkAudioPlayerNarrationSkipTests {
    private static let testModelID = "deepseek/deepseek-chat"

    private static func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisimi-player-skip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func makeEndpoint() throws -> AIResolvedEndpoint {
        try AIResolvedEndpoint(profile: .openRouterDefault, apiKey: "sk-player-test")
    }

    private static func makeLocalTrack(title: String, url: URL, type: String = "audio") throws -> TrackNode {
        let json = """
        {"type":"\(type)","title":"\(title)","hash":"\(UUID().uuidString)","duration":30,"mediaDownloadUrl":"\(url.absoluteString)"}
        """
        return try JSONDecoder().decode(TrackNode.self, from: Data(json.utf8))
    }

    private static func makeWork(id: UUID) -> WorkPresentation {
        WorkPresentation(
            reference: .local(id),
            title: "旁白过滤测试作品",
            circle: "测试社团",
            duration: 30,
            rating: nil,
            sales: nil,
            catalogCode: nil,
            hasSubtitle: true,
            coverURL: nil,
            tags: [],
            voiceActors: []
        )
    }

    private static func makePlayer(
        root: URL,
        defaults: UserDefaults,
        edge: any TTSProviderSynthesizing,
        skipStore: NarrationSkipStore,
        storage: AISubtitleStorage? = nil,
        subtitlePreviewProvider: SubtitleTrackController.PreviewLoader? = nil,
        narrationSkipCredentialKeyProvider: (@MainActor () -> String)? = nil
    ) -> WorkAudioPlayer {
        let settings = AINarrationSettings(defaults: defaults)
        settings.model = .edge
        let coordinator = TTSCoordinator(
            edge: edge,
            cacheDirectory: root.appendingPathComponent("tts-cache", isDirectory: true)
        )
        let source = WorkSource(
            client: makeStubClient(),
            library: LocalWorkLibrary(directory: root.appendingPathComponent("LocalWorks", isDirectory: true), requiresSecurityScope: false)
        )
        let player = WorkAudioPlayer(
            source: source,
            narrationSettings: settings,
            subtitleStorage: storage ?? AISubtitleStorage(directory: root.appendingPathComponent("LocalWorks", isDirectory: true)),
            snapshotStore: PlaybackSnapshotStore(defaults: defaults),
            synthesis: coordinator,
            subtitlePreviewProvider: subtitlePreviewProvider,
            narrationSkipStore: skipStore,
            narrationSkipModelProvider: { Self.testModelID },
            narrationSkipCredentialKeyProvider: narrationSkipCredentialKeyProvider ?? { "openRouter|0" }
        )
        player.isOutputPlaying = { _ in true }
        return player
    }

    @Test func doesNotTriggerDuringActivePreviewAndTriggersOnceFinalized() async throws {
        let root = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "WSM49-Preview-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let audioURL = root.appendingPathComponent("01.mp3")
        try FileManager.default.copyItem(at: TestFixtures.silenceMP3URL, to: audioURL)
        let track = try Self.makeLocalTrack(title: "01.mp3", url: audioURL)
        let workID = UUID()
        let storage = AISubtitleStorage(directory: root.appendingPathComponent("LocalWorks", isDirectory: true))
        let edge = SpeechStub()
        let classifier = StubSkipClassifier()
        await classifier.enqueue(.success(Set([0])))
        let endpoint = try Self.makeEndpoint()
        let skipStore = NarrationSkipStore(
            localWorksDirectory: root.appendingPathComponent("LocalWorks", isDirectory: true),
            cachesDirectory: root.appendingPathComponent("Caches", isDirectory: true),
            classifier: classifier,
            endpointProvider: { endpoint }
        )
        let player = Self.makePlayer(root: root, defaults: defaults, edge: edge, skipStore: skipStore, storage: storage)
        player.applyRestoredPlayback(
            context: (queue: [track], siblings: [track], index: 0),
            work: Self.makeWork(id: workID),
            coverURL: nil,
            resumePosition: 0
        )
        await player.loadTask?.value
        player.player.replaceCurrentItem(with: nil)
        player.narrationSettings.isEnabled = true
        player.simulatePlayback(position: 0.5, duration: 30, state: .playing)

        let previewLines = [
            SubtitleLine(start: 0, end: 3, originalText: "んっ", translatedText: "嗯啊"),
            SubtitleLine(start: 4, end: 8, originalText: "おはよう", translatedText: "早安")
        ]
        let previewSnap = AISubtitlePreviewSnapshot(
            jobID: UUID(),
            localWorkID: workID,
            trackKey: AISubtitleKey.trackKey(for: track),
            trackID: track.id,
            trackTitle: track.title,
            mediaURLString: audioURL.absoluteString,
            kind: .prefixTranscription,
            expectsChineseTranslation: true,
            lines: previewLines,
            generatedThrough: 10,
            completedUnits: 1,
            totalUnits: 2,
            sequence: 1
        )
        player.handleSubtitleEvent(.incremental(previewSnap))
        #expect(player.isDisplayingActivePreview)
        player.syncNarration()
        try await Task.sleep(for: .milliseconds(60))
        #expect(await classifier.calls.isEmpty)

        let record = AISubtitleTrackRecord(
            trackKey: AISubtitleKey.trackKey(for: track),
            trackTitle: track.title,
            fileName: "01.ai.zh.vtt",
            bilingual: true,
            source: .asr,
            languageCode: "ja",
            degradedCueCount: 0,
            updatedAt: Date()
        )
        try await storage.save(
            lines: previewLines,
            header: AISubtitleVTTHeader(bilingual: true, source: .asr, languageCode: "ja"),
            record: record,
            localWorkID: workID
        )
        player.handleSubtitleEvent(.finalized(
            localWorkID: workID,
            trackID: track.id,
            trackKey: AISubtitleKey.trackKey(for: track),
            trackTitle: track.title,
            mediaURLString: audioURL.absoluteString
        ))
        try await waitUntil { !player.isDisplayingActivePreview && player.narrationSkippedIndices == Set([0]) }
        #expect(await classifier.calls.count == 1)
        #expect(player.isSubtitleSkippedByAIFilter(at: 0))
        #expect(!player.isSubtitleSkippedByAIFilter(at: 1))
        player.pauseCurrent()
    }

    @Test func cachedSkipMapPreventsEdgeTTSRequestsForSkippedLines() async throws {
        let root = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "WSM49-Cached-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let audioURL = root.appendingPathComponent("02.mp3")
        let vttURL = root.appendingPathComponent("02.vtt")
        try FileManager.default.copyItem(at: TestFixtures.silenceMP3URL, to: audioURL)
        let lines = [
            SubtitleLine(start: 0, end: 2.5, text: "嗯啊"),
            SubtitleLine(start: 3, end: 5.5, text: "晚上好"),
            SubtitleLine(start: 6, end: 8.5, text: "哈啊")
        ]
        try VTTWriter.render(lines).write(to: vttURL, atomically: true, encoding: .utf8)

        let audioTrack = try Self.makeLocalTrack(title: "02.mp3", url: audioURL)
        let subTrack = try Self.makeLocalTrack(title: "02.vtt", url: vttURL, type: "text")
        let workID = UUID()
        let localDir = root.appendingPathComponent("LocalWorks", isDirectory: true)
        let cachesDir = root.appendingPathComponent("Caches", isDirectory: true)
        let endpoint = try Self.makeEndpoint()

        let seedingClassifier = StubSkipClassifier()
        await seedingClassifier.enqueue(.success(Set([0, 2])))
        let seedingStore = NarrationSkipStore(
            localWorksDirectory: localDir,
            cachesDirectory: cachesDir,
            classifier: seedingClassifier,
            endpointProvider: { endpoint }
        )
        let narrationLines = NarrationSkipFingerprint.narrationLines(for: lines)
        let fp = NarrationSkipFingerprint.compute(narrationLines: narrationLines, modelID: Self.testModelID)
        _ = await seedingStore.classify(
            narrationLines: narrationLines,
            fingerprint: fp,
            localWorkID: workID,
            modelID: Self.testModelID,
            prioritizedLineIndex: 0
        )

        let playbackClassifier = StubSkipClassifier()
        let skipStore = NarrationSkipStore(
            localWorksDirectory: localDir,
            cachesDirectory: cachesDir,
            classifier: playbackClassifier,
            endpointProvider: { endpoint }
        )
        let edge = SpeechStub()
        let player = Self.makePlayer(root: root, defaults: defaults, edge: edge, skipStore: skipStore)
        player.narrationSettings.isEnabled = true
        player.applyRestoredPlayback(
            context: (queue: [audioTrack], siblings: [audioTrack, subTrack], index: 0),
            work: Self.makeWork(id: workID),
            coverURL: nil,
            resumePosition: 0.5
        )
        await player.loadTask?.value
        player.player.replaceCurrentItem(with: nil)

        player.simulatePlayback(position: 0.5, duration: 30, state: .playing)
        player.updateSubtitle()
        player.syncNarration()
        player.prefetchUpcomingNarration()
        try await waitUntil { edge.requests.map(\.text) == ["晚上好"] }

        player.simulatePlayback(position: 3.5, duration: 30, state: .playing)
        player.updateSubtitle()
        player.syncNarration()
        try await Task.sleep(for: .milliseconds(40))

        player.simulatePlayback(position: 6.5, duration: 30, state: .playing)
        player.updateSubtitle()
        player.syncNarration()
        try await Task.sleep(for: .milliseconds(40))

        #expect(edge.requests.map(\.text) == ["晚上好"])
        #expect(await playbackClassifier.calls.isEmpty)
        player.pauseCurrent()
    }

    @Test func firstPlayDoesNotBlockOnSlowClassifierAndBatchReturnCancelsPendingPrefetch() async throws {
        let root = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "WSM49-Slow-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let audioURL = root.appendingPathComponent("03.mp3")
        try FileManager.default.copyItem(at: TestFixtures.silenceMP3URL, to: audioURL)
        let track = try Self.makeLocalTrack(title: "03.mp3", url: audioURL)
        let workID = UUID()
        let endpoint = try Self.makeEndpoint()

        let classifier = StubSkipClassifier()
        await classifier.setSuspendBeforeReturning(true)
        await classifier.enqueue(.success(Set([0, 2])))
        let skipStore = NarrationSkipStore(
            localWorksDirectory: root.appendingPathComponent("LocalWorks", isDirectory: true),
            cachesDirectory: root.appendingPathComponent("Caches", isDirectory: true),
            classifier: classifier,
            endpointProvider: { endpoint }
        )
        let edge = SelectiveSuspendTTSStub(suspendedTexts: ["哈啊"])
        let player = Self.makePlayer(root: root, defaults: defaults, edge: edge, skipStore: skipStore)
        player.applyRestoredPlayback(
            context: (queue: [track], siblings: [track], index: 0),
            work: Self.makeWork(id: workID),
            coverURL: nil,
            resumePosition: 0
        )
        await player.loadTask?.value
        player.player.replaceCurrentItem(with: nil)

        let lines = [
            SubtitleLine(start: 0, end: 5, text: "嗯啊"),
            SubtitleLine(start: 6, end: 10, text: "好好睡吧"),
            SubtitleLine(start: 11, end: 15, text: "哈啊")
        ]
        player.setSubtitleState(lines: lines, sources: [.original], active: .original)
        player.narrationSettings.isEnabled = true
        player.simulatePlayback(position: 1.0, duration: 30, state: .playing)
        player.updateSubtitle()

        player.syncNarration()
        player.prefetchUpcomingNarration()
        try await waitUntil {
            edge.requestedTexts.contains("嗯啊")
                && player.narrationPlayer.currentItem != nil
                && player.prefetchTasks.keys.contains(where: { $0.subtitleID == lines[2].id })
        }
        try await waitUntilMainActor { await classifier.hasPendingWaiter }

        await classifier.releasePending()
        try await waitUntil {
            player.narrationSkippedIndices == Set([0, 2])
                && player.narrationPlayer.currentItem == nil
                && !player.prefetchTasks.keys.contains(where: { $0.subtitleID == lines[2].id })
        }
        #expect(player.currentNarrationID() == nil)
        edge.releaseAll()
        player.pauseCurrent()
    }

    @Test func disablingAIFilterClearsSkipsAndSourceSwitchResetsState() async throws {
        let root = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "WSM49-Toggle-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let audioURL = root.appendingPathComponent("04.mp3")
        let origVTT = root.appendingPathComponent("04.vtt")
        let aiVTT = root.appendingPathComponent("04.ai.zh.vtt")
        try FileManager.default.copyItem(at: TestFixtures.silenceMP3URL, to: audioURL)
        try VTTWriter.render([
            SubtitleLine(start: 0, end: 5, text: "原配台词")
        ]).write(to: origVTT, atomically: true, encoding: .utf8)
        try VTTWriter.render([
            SubtitleLine(start: 0, end: 5, text: "嗯啊")
        ]).write(to: aiVTT, atomically: true, encoding: .utf8)

        let audioTrack = try Self.makeLocalTrack(title: "04.mp3", url: audioURL)
        let origSub = try Self.makeLocalTrack(title: "04.vtt", url: origVTT, type: "text")
        let aiSub = try Self.makeLocalTrack(title: "04.ai.zh.vtt", url: aiVTT, type: "text")
        let workID = UUID()
        let endpoint = try Self.makeEndpoint()

        let classifier = StubSkipClassifier()
        await classifier.enqueue(.success(Set([0])))
        await classifier.enqueue(.success(Set<Int>()))
        let skipStore = NarrationSkipStore(
            localWorksDirectory: root.appendingPathComponent("LocalWorks", isDirectory: true),
            cachesDirectory: root.appendingPathComponent("Caches", isDirectory: true),
            classifier: classifier,
            endpointProvider: { endpoint }
        )
        let edge = SpeechStub()
        let player = Self.makePlayer(root: root, defaults: defaults, edge: edge, skipStore: skipStore)
        player.applyRestoredPlayback(
            context: (queue: [audioTrack], siblings: [audioTrack, origSub, aiSub], index: 0),
            work: Self.makeWork(id: workID),
            coverURL: nil,
            resumePosition: 0.5
        )
        await player.loadTask?.value
        player.player.replaceCurrentItem(with: nil)
        #expect(player.activeSubtitleSource == .aiGenerated)

        player.narrationSettings.isEnabled = true
        player.simulatePlayback(position: 0.5, duration: 30, state: .playing)
        player.syncNarration()
        try await waitUntil { player.narrationSkippedIndices == Set([0]) && player.narrationPlayer.currentItem == nil }

        let beforeDisableCount = edge.requests.filter { $0.text == "嗯啊" }.count
        player.synthesis.reset()
        edge.requests = []
        player.narrationSettings.isAIFilterEnabled = false
        #expect(player.narrationSkippedIndices.isEmpty)
        try await waitUntil { player.narrationPlayer.currentItem != nil }
        #expect(beforeDisableCount <= 1)

        player.narrationSettings.isAIFilterEnabled = true
        try await waitUntil { player.narrationSkippedIndices == Set([0]) && player.narrationPlayer.currentItem == nil }

        player.selectSubtitleSource(.original)
        #expect(player.activeSubtitleSource == .original)
        #expect(player.narrationSkippedIndices.isEmpty)
        try await waitUntil { edge.requests.contains(where: { $0.text == "原配台词" }) }
        player.pauseCurrent()
    }

    @Test func missingCredentialAndOfflineErrorsFailOpenWithoutBlockingNarration() async throws {
        let root = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "WSM49-FailOpen-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let audioURL = root.appendingPathComponent("05.mp3")
        try FileManager.default.copyItem(at: TestFixtures.silenceMP3URL, to: audioURL)
        let track = try Self.makeLocalTrack(title: "05.mp3", url: audioURL)
        let workID = UUID()

        let classifier = StubSkipClassifier()
        await classifier.enqueue(.failure(NarrationSkipBatchError.abortTrack(reason: "urlError-1009")))
        let endpointState = MutableEndpointState()
        let skipStore = NarrationSkipStore(
            localWorksDirectory: root.appendingPathComponent("LocalWorks", isDirectory: true),
            cachesDirectory: root.appendingPathComponent("Caches", isDirectory: true),
            classifier: classifier,
            endpointProvider: { try await endpointState.resolve() }
        )
        let edge = SpeechStub()
        let player = Self.makePlayer(root: root, defaults: defaults, edge: edge, skipStore: skipStore)
        player.applyRestoredPlayback(
            context: (queue: [track], siblings: [track], index: 0),
            work: Self.makeWork(id: workID),
            coverURL: nil,
            resumePosition: 0
        )
        await player.loadTask?.value
        player.player.replaceCurrentItem(with: nil)

        player.setSubtitleState(lines: [SubtitleLine(start: 0, end: 5, text: "嗯啊")], sources: [.original], active: .original)
        player.narrationSettings.isEnabled = true
        player.simulatePlayback(position: 1.0, duration: 30, state: .playing)
        player.updateSubtitle()
        player.syncNarration()
        try await waitUntil { edge.requests.map(\.text) == ["嗯啊"] && player.narrationPlayer.currentItem != nil }
        #expect(player.narrationState == .enabled)
        #expect(player.narrationSettings.runtimeNotice == nil)

        await endpointState.setEndpoint(try Self.makeEndpoint())
        player.reloadNarrationConfiguration()
        try await waitUntilMainActor { await classifier.calls.count == 1 }
        player.syncNarration()
        player.syncNarration()
        try await Task.sleep(for: .milliseconds(40))
        #expect(await classifier.calls.count == 1)
        #expect(player.narrationState == .enabled)
        #expect(player.narrationSettings.runtimeNotice == nil)
        player.pauseCurrent()
    }

    @Test func incrementalPreviewWhileOriginalStaysActiveDoesNotCancelInFlightSkipClassification() async throws {
        let root = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "WSM49-OrigPreview-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let audioURL = root.appendingPathComponent("06.mp3")
        let vttURL = root.appendingPathComponent("06.vtt")
        try FileManager.default.copyItem(at: TestFixtures.silenceMP3URL, to: audioURL)
        let originalLines = [
            SubtitleLine(start: 0, end: 3, text: "嗯啊"),
            SubtitleLine(start: 4, end: 8, text: "早安")
        ]
        try VTTWriter.render(originalLines).write(to: vttURL, atomically: true, encoding: .utf8)

        let audioTrack = try Self.makeLocalTrack(title: "06.mp3", url: audioURL)
        let subTrack = try Self.makeLocalTrack(title: "06.vtt", url: vttURL, type: "text")
        let workID = UUID()
        let endpoint = try Self.makeEndpoint()

        let classifier = StubSkipClassifier()
        await classifier.setSuspendBeforeReturning(true)
        await classifier.enqueue(.success(Set([0])))
        let skipStore = NarrationSkipStore(
            localWorksDirectory: root.appendingPathComponent("LocalWorks", isDirectory: true),
            cachesDirectory: root.appendingPathComponent("Caches", isDirectory: true),
            classifier: classifier,
            endpointProvider: { endpoint }
        )
        let edge = SpeechStub()
        let player = Self.makePlayer(root: root, defaults: defaults, edge: edge, skipStore: skipStore)
        player.applyRestoredPlayback(
            context: (queue: [audioTrack], siblings: [audioTrack, subTrack], index: 0),
            work: Self.makeWork(id: workID),
            coverURL: nil,
            resumePosition: 0.5
        )
        await player.loadTask?.value
        player.player.replaceCurrentItem(with: nil)
        #expect(player.activeSubtitleSource == .original)
        #expect(player.subtitles.count == 2)

        player.narrationSettings.isEnabled = true
        player.simulatePlayback(position: 0.5, duration: 30, state: .playing)
        player.updateSubtitle()
        player.syncNarration()
        try await waitUntilMainActor { await classifier.hasPendingWaiter }
        let initialRevision = player.subtitleRevision
        let initialTask = try #require(player.narrationSkipTask)

        let jobID = UUID()
        for sequence in 1...2 {
            let previewSnap = AISubtitlePreviewSnapshot(
                jobID: jobID,
                localWorkID: workID,
                trackKey: AISubtitleKey.trackKey(for: audioTrack),
                trackID: audioTrack.id,
                trackTitle: audioTrack.title,
                mediaURLString: audioURL.absoluteString,
                kind: .prefixTranscription,
                expectsChineseTranslation: true,
                lines: [
                    SubtitleLine(start: 0, end: 3, originalText: "んっ\(sequence)", translatedText: nil)
                ],
                generatedThrough: TimeInterval(sequence * 5),
                completedUnits: sequence,
                totalUnits: 4,
                sequence: UInt64(sequence)
            )
            player.handleSubtitleEvent(.incremental(previewSnap))
        }

        try await Task.sleep(for: .milliseconds(40))
        #expect(player.activeSubtitleSource == .original)
        #expect(!player.isDisplayingActivePreview)
        #expect(player.subtitleRevision == initialRevision)
        #expect(!initialTask.isCancelled)
        #expect(await classifier.calls.count == 1)
        #expect(await classifier.cancelledCount == 0)
        #expect(await classifier.hasPendingWaiter)

        await classifier.releasePending()
        try await waitUntil { player.narrationSkippedIndices == Set([0]) && player.narrationPlayer.currentItem == nil }
        #expect(await classifier.calls.count == 1)
        #expect(await classifier.cancelledCount == 0)
        #expect(player.isSubtitleSkippedByAIFilter(at: 0))
        #expect(!player.isSubtitleSkippedByAIFilter(at: 1))
        player.pauseCurrent()
    }

    @Test func midLoadSyncProgressDoesNotLeakEdgeTTSForCachedSkippedLines() async throws {
        let root = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "WSM49-MidLoadRace-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let audioURL = root.appendingPathComponent("07.mp3")
        let vttURL = root.appendingPathComponent("07.vtt")
        try FileManager.default.copyItem(at: TestFixtures.silenceMP3URL, to: audioURL)
        let lines = [
            SubtitleLine(start: 0, end: 2.5, text: "嗯啊"),
            SubtitleLine(start: 3, end: 5.5, text: "哈啊"),
            SubtitleLine(start: 6, end: 8.5, text: "晚上好")
        ]
        try VTTWriter.render(lines).write(to: vttURL, atomically: true, encoding: .utf8)

        let audioTrack = try Self.makeLocalTrack(title: "07.mp3", url: audioURL)
        let subTrack = try Self.makeLocalTrack(title: "07.vtt", url: vttURL, type: "text")
        let workID = UUID()
        let localDir = root.appendingPathComponent("LocalWorks", isDirectory: true)
        let cachesDir = root.appendingPathComponent("Caches", isDirectory: true)
        let endpoint = try Self.makeEndpoint()

        let seedingClassifier = StubSkipClassifier()
        await seedingClassifier.enqueue(.success(Set([0, 1])))
        let seedingStore = NarrationSkipStore(
            localWorksDirectory: localDir,
            cachesDirectory: cachesDir,
            classifier: seedingClassifier,
            endpointProvider: { endpoint }
        )
        let narrationLines = NarrationSkipFingerprint.narrationLines(for: lines)
        let fp = NarrationSkipFingerprint.compute(narrationLines: narrationLines, modelID: Self.testModelID)
        let seeded = await seedingStore.classify(
            narrationLines: narrationLines,
            fingerprint: fp,
            localWorkID: workID,
            modelID: Self.testModelID,
            prioritizedLineIndex: 0
        )
        #expect(seeded?.skippedIndices == Set([0, 1]))

        let playbackClassifier = StubSkipClassifier()
        let skipStore = NarrationSkipStore(
            localWorksDirectory: localDir,
            cachesDirectory: cachesDir,
            classifier: playbackClassifier,
            endpointProvider: { endpoint }
        )
        let edge = SpeechStub()
        let recorder = MidLoadSyncRecorder()
        let player = Self.makePlayer(
            root: root,
            defaults: defaults,
            edge: edge,
            skipStore: skipStore,
            subtitlePreviewProvider: { _, _ in
                Task { @MainActor in
                    recorder.triggerMidLoadSync()
                }
                return nil
            }
        )
        recorder.player = player
        player.setDebugMetadata(
            queue: [audioTrack],
            siblings: [audioTrack, subTrack],
            currentIndex: 0,
            workReference: .local(workID),
            workTitle: "旁白过滤测试作品",
            circleName: "测试社团"
        )
        player.narrationSettings.isEnabled = true
        player.simulatePlayback(position: 0.5, duration: 30, state: .playing)
        player.subtitleLoadGeneration &+= 1
        let expectedGeneration = player.subtitleLoadGeneration

        await player.loadSubtitlesForCurrentTrack(
            track: audioTrack,
            siblings: [audioTrack, subTrack],
            localWorkID: workID,
            expectedGeneration: expectedGeneration
        )

        try await waitUntil { edge.requests.map(\.text) == ["晚上好"] }
        try await Task.sleep(for: .milliseconds(40))

        #expect(recorder.midLoadSyncRan)
        #expect(recorder.subtitlesAtMidLoadSync == 0)
        #expect(edge.requests.map(\.text) == ["晚上好"])
        #expect(await playbackClassifier.calls.isEmpty)
        #expect(player.narrationSkippedIndices == Set([0, 1]))
        #expect(player.narrationPlayer.currentItem == nil)
        player.pauseCurrent()
    }

    @Test func credentialKeyChangeAutomaticallyRetriggersSkipClassificationDuringPlayback() async throws {
        let root = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "WSM49-CredKey-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let audioURL = root.appendingPathComponent("08.mp3")
        try FileManager.default.copyItem(at: TestFixtures.silenceMP3URL, to: audioURL)
        let track = try Self.makeLocalTrack(title: "08.mp3", url: audioURL)
        let workID = UUID()

        let classifier = StubSkipClassifier()
        await classifier.enqueue(.success(Set([0])))
        let endpointState = MutableEndpointState()
        let skipStore = NarrationSkipStore(
            localWorksDirectory: root.appendingPathComponent("LocalWorks", isDirectory: true),
            cachesDirectory: root.appendingPathComponent("Caches", isDirectory: true),
            classifier: classifier,
            endpointProvider: { try await endpointState.resolve() }
        )
        let edge = SpeechStub()
        let credentialKey = CredentialKeyBox("openRouter|0")
        let player = Self.makePlayer(
            root: root,
            defaults: defaults,
            edge: edge,
            skipStore: skipStore,
            narrationSkipCredentialKeyProvider: { credentialKey.value }
        )
        player.applyRestoredPlayback(
            context: (queue: [track], siblings: [track], index: 0),
            work: Self.makeWork(id: workID),
            coverURL: nil,
            resumePosition: 0
        )
        await player.loadTask?.value
        player.player.replaceCurrentItem(with: nil)

        player.setSubtitleState(lines: [SubtitleLine(start: 0, end: 5, text: "嗯啊")], sources: [.original], active: .original)
        player.narrationSettings.isEnabled = true
        player.simulatePlayback(position: 1.0, duration: 30, state: .playing)
        player.updateSubtitle()
        player.syncNarration()

        try await waitUntilMainActor { await endpointState.resolveCount == 1 }
        try await waitUntil {
            player.narrationSkipTask == nil
                && edge.requests.map(\.text) == ["嗯啊"]
                && player.narrationPlayer.currentItem != nil
        }
        #expect(await classifier.calls.isEmpty)
        #expect(player.narrationSkippedIndices.isEmpty)

        player.syncNarration()
        try await Task.sleep(for: .milliseconds(40))
        #expect(await endpointState.resolveCount == 1)

        credentialKey.value = "openRouter|1"
        await endpointState.setEndpoint(try Self.makeEndpoint())
        player.syncNarration()

        try await waitUntil { player.narrationSkippedIndices == Set([0]) && player.narrationPlayer.currentItem == nil }
        #expect(await endpointState.resolveCount == 2)
        #expect(await classifier.calls.count == 1)
        #expect(player.isSubtitleSkippedByAIFilter(at: 0))

        player.syncNarration()
        try await Task.sleep(for: .milliseconds(40))
        #expect(await classifier.calls.count == 1)
        player.pauseCurrent()
    }

    @Test func credentialKeyChangeWhileInFlightDoesNotCoalesceOntoStaleRun() async throws {
        let root = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "WSM49-CredKeyInFlight-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let audioURL = root.appendingPathComponent("09.mp3")
        try FileManager.default.copyItem(at: TestFixtures.silenceMP3URL, to: audioURL)
        let track = try Self.makeLocalTrack(title: "09.mp3", url: audioURL)
        let workID = UUID()

        let oldEndpoint = try AIResolvedEndpoint(profile: .openRouterDefault, apiKey: "sk-old-stale")
        let newEndpoint = try AIResolvedEndpoint(profile: .openRouterDefault, apiKey: "sk-new-valid")
        let endpointState = MutableEndpointState()
        await endpointState.setEndpoint(oldEndpoint)

        let classifier = KeyedSuspendSkipClassifier()
        defer { Task { await classifier.cancelAll() } }

        let skipStore = NarrationSkipStore(
            localWorksDirectory: root.appendingPathComponent("LocalWorks", isDirectory: true),
            cachesDirectory: root.appendingPathComponent("Caches", isDirectory: true),
            classifier: classifier,
            endpointProvider: { try await endpointState.resolve() }
        )
        let edge = SpeechStub()
        let credentialKey = CredentialKeyBox("openRouter|0")
        let player = Self.makePlayer(
            root: root,
            defaults: defaults,
            edge: edge,
            skipStore: skipStore,
            narrationSkipCredentialKeyProvider: { credentialKey.value }
        )
        player.applyRestoredPlayback(
            context: (queue: [track], siblings: [track], index: 0),
            work: Self.makeWork(id: workID),
            coverURL: nil,
            resumePosition: 0
        )
        await player.loadTask?.value
        player.player.replaceCurrentItem(with: nil)

        let lines = [SubtitleLine(start: 0, end: 5, text: "嗯啊")]
        player.setSubtitleState(lines: lines, sources: [.original], active: .original)
        player.narrationSettings.isEnabled = true
        player.simulatePlayback(position: 1.0, duration: 30, state: .playing)
        player.updateSubtitle()
        player.syncNarration()

        try await waitUntilMainActor { await classifier.hasPending(apiKey: "sk-old-stale") }
        #expect(await classifier.recordedAPIKeys == ["sk-old-stale"])

        // Keep the stale-credential in-flight entry alive across the player's cancellation
        // so any coalescing bug reproduces deterministically regardless of onCancel timing.
        let narrationLines = NarrationSkipFingerprint.narrationLines(for: lines)
        let fp = NarrationSkipFingerprint.compute(narrationLines: narrationLines, modelID: Self.testModelID)
        let staleWaiter = Task {
            await skipStore.classify(
                narrationLines: narrationLines,
                fingerprint: fp,
                localWorkID: workID,
                modelID: Self.testModelID,
                prioritizedLineIndex: 0,
                credentialKey: "openRouter|0"
            )
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await classifier.recordedAPIKeys == ["sk-old-stale"])

        credentialKey.value = "openRouter|1"
        await endpointState.setEndpoint(newEndpoint)
        player.syncNarration()

        try await waitUntilMainActor { await classifier.hasPending(apiKey: "sk-new-valid") }
        #expect(await classifier.recordedAPIKeys == ["sk-old-stale", "sk-new-valid"])

        await classifier.resume(
            apiKey: "sk-old-stale",
            with: .failure(NarrationSkipBatchError.abortTrack(reason: "http401"))
        )
        let staleResult = await staleWaiter.value
        #expect(staleResult == nil)
        #expect(await classifier.hasPending(apiKey: "sk-new-valid"))

        await classifier.resume(apiKey: "sk-new-valid", with: .success(Set([0])))
        try await waitUntil {
            player.narrationSkippedIndices == Set([0])
                && player.narrationPlayer.currentItem == nil
                && player.narrationSkipTask == nil
        }
        #expect(await endpointState.resolveCount == 2)
        #expect(await classifier.recordedAPIKeys == ["sk-old-stale", "sk-new-valid"])
        #expect(player.isSubtitleSkippedByAIFilter(at: 0))
        #expect(await skipStore.cachedMap(fingerprint: fp, localWorkID: workID, modelID: Self.testModelID)?.skippedIndices == Set([0]))
        player.pauseCurrent()
    }
}

@MainActor
private final class CredentialKeyBox {
    var value: String

    init(_ value: String) {
        self.value = value
    }
}

private actor KeyedSuspendSkipClassifier: NarrationSkipClassifying {
    private(set) var recordedAPIKeys: [String] = []
    private var pending: [String: [CheckedContinuation<Set<Int>, Error>]] = [:]

    func hasPending(apiKey: String) -> Bool {
        !(pending[apiKey]?.isEmpty ?? true)
    }

    func resume(apiKey: String, with result: Result<Set<Int>, Error>) {
        guard var queue = pending[apiKey], !queue.isEmpty else { return }
        let continuation = queue.removeFirst()
        pending[apiKey] = queue.isEmpty ? nil : queue
        continuation.resume(with: result)
    }

    func cancelAll() {
        let active = pending
        pending.removeAll()
        for queue in active.values {
            for continuation in queue {
                continuation.resume(throwing: CancellationError())
            }
        }
    }

    func classifySkipIndices(
        batch _: [String],
        contextLines _: [String],
        modelID _: String,
        endpoint: AIResolvedEndpoint
    ) async throws -> Set<Int> {
        recordedAPIKeys.append(endpoint.apiKey)
        return try await withCheckedThrowingContinuation { continuation in
            pending[endpoint.apiKey, default: []].append(continuation)
        }
    }
}

@MainActor
private final class MidLoadSyncRecorder {
    weak var player: WorkAudioPlayer?
    private(set) var midLoadSyncRan = false
    private(set) var subtitlesAtMidLoadSync: Int?

    func triggerMidLoadSync() {
        midLoadSyncRan = true
        subtitlesAtMidLoadSync = player?.subtitles.count
        player?.syncProgress(flushingWorkProgress: false)
    }
}

@MainActor
private final class SelectiveSuspendTTSStub: TTSProviderSynthesizing {
    let suspendedTexts: Set<String>
    private(set) var requestedTexts: [String] = []
    private var continuations: [UUID: CheckedContinuation<Void, Error>] = [:]

    init(suspendedTexts: Set<String>) {
        self.suspendedTexts = suspendedTexts
    }

    func releaseAll() {
        let pending = continuations.values
        continuations.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }

    private func cancelWaiter(_ id: UUID) {
        continuations.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    func synthesize(_ request: TTSSynthesisRequest, to outputURL: URL) async throws {
        requestedTexts.append(request.text)
        if suspendedTexts.contains(request.text) {
            let waiterID = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled {
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    continuations[waiterID] = cont
                }
            } onCancel: {
                Task { @MainActor in self.cancelWaiter(waiterID) }
            }
        }
        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(contentsOf: TestFixtures.silenceMP3URL).write(to: outputURL, options: .atomic)
    }
}
