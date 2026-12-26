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

    func setEndpoint(_ endpoint: AIResolvedEndpoint?) {
        self.endpoint = endpoint
    }

    func resolve() throws -> AIResolvedEndpoint {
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
        pendingContinuation?.resume(throwing: CancellationError())
        pendingContinuation = nil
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
