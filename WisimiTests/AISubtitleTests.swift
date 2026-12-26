import AVFoundation
import CoreMedia
import Foundation
import Speech
import Testing
import os
@testable import Wisimi
import WisimiCore

@Suite("AI Subtitles", .serialized)
@MainActor
struct AISubtitleTests {
    @Test func subtitleUsagePreservesUnknownCountsAndReportedTotals() {
        let chat = #"{"usage":{"prompt_tokens":213,"completion_tokens":526,"completion_tokens_details":{"reasoning_tokens":487},"prompt_tokens_details":{"cached_tokens":0}}}"#
        #expect(SubtitleTokenUsage.parse(Data(chat.utf8)) == SubtitleTokenUsage(input: 213, output: 526, reasoning: 487, cached: 0))
        let responses = #"{"usage":{"input_tokens":155,"output_tokens":48,"output_tokens_details":{"reasoning_tokens":0},"input_tokens_details":{"cached_tokens":10}}}"#
        #expect(SubtitleTokenUsage.parse(Data(responses.utf8)) == SubtitleTokenUsage(input: 155, output: 48, reasoning: 0, cached: 10))
        let gemini = #"{"usageMetadata":{"promptTokenCount":50,"candidatesTokenCount":11,"thoughtsTokenCount":32,"cachedContentTokenCount":4}}"#
        #expect(SubtitleTokenUsage.parse(Data(gemini.utf8)) == SubtitleTokenUsage(input: 50, output: 11, reasoning: 32, cached: 4))
        let partial = #"{"usage":{"input_tokens":577,"output_tokens":413}}"#
        #expect(SubtitleTokenUsage.parse(Data(partial.utf8)) == SubtitleTokenUsage(input: 577, output: 413, reasoning: nil, cached: nil))
        let malformed = #"{"usage":{"prompt_tokens":true,"completion_tokens":-1}}"#
        #expect(SubtitleTokenUsage.parse(Data(malformed.utf8)) == SubtitleTokenUsage(input: nil, output: nil, reasoning: nil, cached: nil))
        #expect(SubtitleTokenUsage.parse(Data("{}".utf8)) == nil)
        #expect(SubtitleTokenUsage.parse(Data("invalid".utf8)) == nil)
    }

    @Test func buildUserPromptInjectsSanitizedContextAndNeverEmitsRawTitles() {
        let chunk = EncodedAudioChunk(
            index: 0,
            totalCount: 2,
            startOffset: 0,
            duration: 15,
            overlapLeadSeconds: 0,
            m4aData: Data([1]),
            speechIntervals: []
        )
        let context = AISubtitleWorkContext(
            workTitle: "SECRET_RAW_WORK_TITLE",
            trackTitle: "SECRET_RAW_TRACK_TITLE",
            circle: "  月影\tスタジオ  ",
            voiceActors: ["花澤香菜", "花澤香菜", "早見沙織"],
            tags: ["耳かき", "癒し", "安眠", "Whisper", "ASMR", "small"],
            referenceExcerpt: "登場人物：アカリ\n\t優しいお姉さん\n"
        )
        let prompt = OpenAICompatibleAudioWireAdapter.buildUserPrompt(
            chunk: chunk,
            language: .japanese,
            translateToChinese: true,
            style: .naturalSpoken,
            context: context,
            previousCues: []
        )
        #expect(prompt.contains("Optional work metadata & reference excerpt"))
        #expect(prompt.contains("- Circle: 月影 スタジオ"))
        #expect(prompt.contains("- Voice actors: 花澤香菜, 早見沙織"))
        #expect(prompt.contains("- Tags: 耳かき, 癒し, 安眠, Whisper, ASMR, small"))
        #expect(prompt.contains("- Reference excerpt: 登場人物：アカリ 優しいお姉さん"))
        #expect(!prompt.contains("SECRET_RAW_WORK_TITLE"))
        #expect(!prompt.contains("SECRET_RAW_TRACK_TITLE"))
    }

    @Test func contextEnforcesStrictLengthAndCountBudgets() throws {
        let context = AISubtitleWorkContext(
            workTitle: "W",
            trackTitle: "T",
            circle: String(repeating: "社", count: 90),
            voiceActors: (0..<10).map { "声優\($0)-" + String(repeating: "名", count: 60) },
            tags: (0..<12).map { "タグ\($0)-" + String(repeating: "音", count: 40) },
            referenceExcerpt: String(repeating: "安眠の音声です。", count: 80)
        )
        let lines = context.formattedPromptLines()
        #expect(lines.count == 5)
        let circleValue = try #require(lines[1].split(separator: ": ", maxSplits: 1).last.map(String.init))
        #expect(circleValue.count == AISubtitleWorkContext.maxCircleLength)
        #expect(circleValue.hasSuffix("..."))

        let actorsValue = try #require(lines[2].split(separator: ": ", maxSplits: 1).last.map(String.init))
        let actors = actorsValue.components(separatedBy: ", ")
        #expect(actors.count == AISubtitleWorkContext.maxVoiceActorsCount)
        #expect(actors.allSatisfy { $0.count == AISubtitleWorkContext.maxVoiceActorLength && $0.hasSuffix("...") })

        let tagsValue = try #require(lines[3].split(separator: ": ", maxSplits: 1).last.map(String.init))
        let tags = tagsValue.components(separatedBy: ", ")
        #expect(tags.count == AISubtitleWorkContext.maxTagsCount)
        #expect(tags.allSatisfy { $0.count == AISubtitleWorkContext.maxTagLength && $0.hasSuffix("...") })

        let excerptValue = try #require(lines[4].split(separator: ": ", maxSplits: 1).last.map(String.init))
        #expect(excerptValue.count == AISubtitleWorkContext.maxReferenceExcerptLength)
        #expect(excerptValue.hasSuffix("..."))
    }

    @Test func emptyContextProducesZeroExtraPromptBytes() {
        let chunk = EncodedAudioChunk(
            index: 0,
            totalCount: 1,
            startOffset: 0,
            duration: 12,
            overlapLeadSeconds: 0,
            m4aData: Data([1]),
            speechIntervals: [SpeechInterval(start: 1, end: 4)]
        )
        let minimalContext = AISubtitleWorkContext(workTitle: "Raw Work", trackTitle: "Raw Track.mp3")
        let baseline = OpenAICompatibleAudioWireAdapter.buildUserPrompt(
            chunk: chunk,
            language: .japanese,
            translateToChinese: true,
            style: .naturalSpoken,
            context: minimalContext,
            previousCues: []
        )
        #expect(!baseline.contains("Optional work metadata"))
        #expect(!baseline.contains("Raw Work"))
        #expect(!baseline.contains("Raw Track.mp3"))
    }

    @Test func localWorkLibrarySubtitleWorkContextReadsMetadataAndBoundsREADME() async throws {
        let root = try Self.makeTempDir("subtitle-context")
        defer { try? FileManager.default.removeItem(at: root) }

        let workID = UUID()
        let workDir = root.appendingPathComponent(workID.uuidString, isDirectory: true)
        let filesDir = workDir.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: filesDir, withIntermediateDirectories: true)

        let metadata = LocalWorkMetadata(
            title: "Test Work",
            circle: "Calm Studio",
            tags: ["耳かき", "安眠"],
            voiceActors: ["テスト声優"]
        )
        let entry = LocalWorkEntry(
            id: workID,
            importedAt: Date(),
            folderName: "Test Work",
            metadata: metadata,
            hasSubtitle: false,
            metadataWarning: nil
        )
        let manifest = LocalWorkManifest(entry: entry, tracks: [])
        try JSONEncoder().encode(manifest).write(to: workDir.appendingPathComponent("index.json"), options: .atomic)

        try "ignore-me".write(to: filesDir.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let readmeContent = "README_HEADER キャラクター：ユキ\n" + String(repeating: "静かな森で休む物語です。\n", count: 1_200)
        #expect(readmeContent.utf8.count > 32_768)
        try readmeContent.write(to: filesDir.appendingPathComponent("README.txt"), atomically: true, encoding: .utf8)

        let library = LocalWorkLibrary(directory: root, requiresSecurityScope: false)
        let ctx = await library.subtitleWorkContext(for: workID, workTitle: "Raw Title", trackTitle: "01.mp3")
        #expect(ctx.circle == "Calm Studio")
        #expect(ctx.voiceActors == ["テスト声優"])
        #expect(ctx.tags == ["耳かき", "安眠"])
        let excerpt = try #require(ctx.referenceExcerpt)
        #expect(excerpt.hasPrefix("README_HEADER"))
        #expect(!excerpt.contains("ignore-me"))
        #expect(excerpt.utf8.count <= 16_384)

        let promptLines = ctx.formattedPromptLines()
        #expect(promptLines.contains("- Circle: Calm Studio"))
        #expect(promptLines.contains("- Tags: 耳かき, 安眠"))
        let excerptLine = try #require(promptLines.first { $0.hasPrefix("- Reference excerpt: ") })
        let excerptValue = String(excerptLine.dropFirst("- Reference excerpt: ".count))
        #expect(excerptValue.count <= AISubtitleWorkContext.maxReferenceExcerptLength)

        let missing = await library.subtitleWorkContext(for: UUID(), workTitle: "Missing", trackTitle: "02.mp3")
        #expect(missing == AISubtitleWorkContext(workTitle: "Missing", trackTitle: "02.mp3"))
    }

    @Test func localWorkLibrarySubtitleWorkContextSkipsSymlinks() async throws {
        let root = try Self.makeTempDir("subtitle-context-symlink")
        defer { try? FileManager.default.removeItem(at: root) }

        let outsideFile = root.appendingPathComponent("secret.txt")
        try "OUTSIDE_SECRET_NOTE".write(to: outsideFile, atomically: true, encoding: .utf8)
        let outsideDir = root.appendingPathComponent("outside_dir", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        try "OUTSIDE_DIR_NOTE".write(to: outsideDir.appendingPathComponent("readme.txt"), atomically: true, encoding: .utf8)

        let workID = UUID()
        let workDir = root.appendingPathComponent(workID.uuidString, isDirectory: true)
        let filesDir = workDir.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: filesDir, withIntermediateDirectories: true)

        let entry = LocalWorkEntry(
            id: workID,
            importedAt: Date(),
            folderName: "Symlink Work",
            metadata: LocalWorkMetadata(title: "Symlink Work", circle: "Safe Circle", tags: ["耳かき"], voiceActors: ["CV A"]),
            hasSubtitle: false,
            metadataWarning: nil
        )
        try JSONEncoder().encode(LocalWorkManifest(entry: entry, tracks: [])).write(to: workDir.appendingPathComponent("index.json"), options: .atomic)

        try FileManager.default.createSymbolicLink(at: filesDir.appendingPathComponent("README.txt"), withDestinationURL: outsideFile)
        try FileManager.default.createSymbolicLink(at: filesDir.appendingPathComponent("linked_dir"), withDestinationURL: outsideDir)

        let library = LocalWorkLibrary(directory: root, requiresSecurityScope: false)
        let ctx = await library.subtitleWorkContext(for: workID, workTitle: "Symlink Work", trackTitle: "01.mp3")
        #expect(ctx.referenceExcerpt == nil)
        #expect(ctx.circle == "Safe Circle")
    }

    @Test @MainActor func subtitleStoreForwardsLibraryContextIntoMultimodalEngine() async throws {
        let root = try Self.makeTempDir("subtitle-store-context")
        defer { try? FileManager.default.removeItem(at: root) }

        let workID = UUID()
        let workDir = root.appendingPathComponent(workID.uuidString, isDirectory: true)
        let filesDir = workDir.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: filesDir, withIntermediateDirectories: true)
        let audioURL = filesDir.appendingPathComponent("01.wav")
        try Data("audio".utf8).write(to: audioURL)
        try "登場人物：ミオ".write(to: filesDir.appendingPathComponent("README.txt"), atomically: true, encoding: .utf8)

        let entry = LocalWorkEntry(
            id: workID,
            importedAt: Date(),
            folderName: "Context Work",
            metadata: LocalWorkMetadata(title: "Raw Work", circle: "Moon Studio", tags: ["安眠", "R-18"], voiceActors: ["声優A"]),
            hasSubtitle: false,
            metadataWarning: nil
        )
        try JSONEncoder().encode(LocalWorkManifest(entry: entry, tracks: [])).write(to: workDir.appendingPathComponent("index.json"), options: .atomic)

        let recorder = ContextCapturingMultimodalStub()
        let library = LocalWorkLibrary(directory: root, requiresSecurityScope: false)
        let store = AISubtitleStore(
            storage: AISubtitleStorage(directory: root.appendingPathComponent("subs", isDirectory: true)),
            transcriber: StubTranscriber(lines: []),
            multimodalEngine: recorder,
            appleTranslator: StubTranslator { lines in TranslationBatchResult(lines: lines, degradedCount: 0) },
            cloudTranslator: StubTranslator { lines in TranslationBatchResult(lines: lines, degradedCount: 0) },
            backgroundExecutor: StubBackgroundExecutor(),
            queueURL: root.appendingPathComponent("queue.json"),
            library: library,
            isAppBackgroundedProvider: { false },
            networkReadinessProvider: { true }
        )
        let track = TrackNode(type: "audio", title: "01.wav", hash: "hash-ctx", duration: 1, children: nil, mediaStreamUrl: audioURL.absoluteString, mediaDownloadUrl: nil, size: 5)
        store.enqueue(
            items: [AISubtitleRequestItem(localWorkID: workID, workTitle: "Raw Work", track: track, existingSubtitleURL: nil, mode: .transcribeAudio)],
            sourceLanguage: .japanese,
            translateToChinese: false,
            asrEngine: .cloudAI,
            translationEngine: .appleOffline
        )
        try await waitUntil { store.jobs.first?.status == .completed && store.processingTask == nil }
        let captured = try #require(await recorder.capturedContext)
        #expect(captured.circle == "Moon Studio")
        #expect(captured.voiceActors == ["声優A"])
        #expect(captured.tags == ["安眠", "R-18"])
        #expect(captured.referenceExcerpt == "登場人物：ミオ")
    }

    @Test func skipChunk80KeepsAll722CuesAndResumesAt81() async throws {
        let root = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let audio = root.appendingPathComponent("track.wav")
        try Data().write(to: audio)
        let windows = (0..<106).map {
            PlannedAudioWindow(index: $0, startOffset: Double($0 * 20), duration: 20, overlapLeadSeconds: 0, speechIntervals: [])
        }
        let original = (0..<722).map { SubtitleLine(start: Double($0), end: Double($0) + 0.5, text: "已有字幕\($0)") }
        let checkpoint = AISubtitleChunkCheckpoint(completedChunkCount: 79, totalChunkCount: 106, accumulatedLines: original, translateToChinese: false)
        let storage = AISubtitleStorage(directory: root)
        let work = UUID()
        try await storage.saveChunkCheckpoint(checkpoint, for: work, trackKey: "track")
        let recorder = RecordingAIRequestTransport(responseJSON: try Self.chatCompletionJSON(
            content: #"{"cues":[{"start":1,"end":2,"orig":"こんにちは"}]}"#, finishReason: "stop"
        ))
        let engine = CloudMultimodalSubtitleEngine(
            transport: recorder,
            endpointProvider: { try AIResolvedEndpoint(profile: .openRouterDefault, apiKey: "stub") },
            scanWindows: { _, _ in ScannedAudioPlan(windows: windows, totalDuration: 2120, vadSegments: []) },
            encodeChunk: { _, window, total, _ in
                EncodedAudioChunk(index: window.index, totalCount: total, startOffset: window.startOffset,
                                  duration: 20, overlapLeadSeconds: 0, m4aData: Data([1]), speechIntervals: [])
            },
            shouldExtractWordTokens: { false }
        )
        for skip in [true, false] {
            let saved = await storage.loadChunkCheckpoint(for: work, trackKey: "track")
            let output = try await engine.generateSubtitles(
                audioURL: audio, language: .japanese, translateToChinese: false, options: .default,
                context: AISubtitleWorkContext(workTitle: "W", trackTitle: "T"), checkpoint: saved, skipNextChunk: skip,
                onCheckpoint: { value in
                    if value.completedChunkCount == 80 { #expect(value.accumulatedLines == original) }
                    try await storage.saveChunkCheckpoint(value, for: work, trackKey: "track")
                }, onProgress: { _ in }
            )
            #expect(Array(output.prefix(722)) == original)
            let keys = await recorder.taskKeys
            #expect(keys.first?.contains("-c80-") == true)
            #expect(keys.count == 26)
        }
    }

    @Test func reattachRunningUploadWithoutPostingAgain() async throws {
        let root = try Self.makeTempDir()
        defer {
            AISubtitleHTTPStub.reset()
            try? FileManager.default.removeItem(at: root)
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AISubtitleHTTPStub.self]
        let transport = BackgroundAIRequestTransport(cacheDirectory: root, configuration: config)
        let session = transport.getOrCreateSession()
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: try #require(URL(string: "https://example.invalid/translation")))
        request.httpMethod = "POST"
        let key = "tr-openRouter-1-test"
        let id = UUID()
        let body = root.appendingPathComponent("\(key).\(id).req.json")
        try Data("old".utf8).write(to: body)
        let old = session.uploadTask(with: request, fromFile: body)
        old.taskDescription = "\(key):\(id)"
        var calls = 0
        AISubtitleHTTPStub.respond = { _ in
            calls += 1
            return (200, try Self.chatCompletionJSON(content: "", finishReason: "content_filter"))
        }
        old.resume()
        let tasks = await session.allTasks
        #expect(tasks.contains { $0.taskIdentifier == old.taskIdentifier })
        request.httpBody = Data("new".utf8)
        _ = try await transport.send(request, taskKey: key)
        #expect(old.state == .completed)
        let relaunched = BackgroundAIRequestTransport(cacheDirectory: root, configuration: config)
        defer { relaunched.getOrCreateSession().invalidateAndCancel() }
        let (refusal, _) = try await relaunched.send(request, taskKey: key)
        #expect(String(bytes: refusal, encoding: .utf8)?.contains("content_filter") == true)
        relaunched.acknowledgeDelivery(for: key)
        #expect(calls == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test(arguments: [200, 500])
    func cancellationOnDeliveryKeepsOnlyReusableResponses(status: Int) async throws {
        let root = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = CancellingTransport(
            cache: BackgroundAIRequestTransport(cacheDirectory: root),
            status: status,
            body: Data(try Self.chatCompletionJSON(content: #"[{"i":0,"t":"你好"}]"#, finishReason: "stop").utf8)
        )
        let engine = CloudTranslationEngine(transport: transport) {
            try AIResolvedEndpoint(profile: .openRouterDefault, apiKey: "stub")
        }
        let attempt = Task {
            try await engine.translate(
                [SubtitleLine(start: 0, end: 1, text: "hello")],
                sourceLanguage: .english, onProgress: { _ in }
            )
        }
        await #expect(throws: CancellationError.self) { try await attempt.value }
        let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(!files.contains { $0.hasSuffix(".pending.json") })
        if status == 200 {
            let filename = try #require(files.first { $0.hasSuffix(".resp.json") })
            let key = String(filename.dropLast(".resp.json".count))
            let resumed = BackgroundAIRequestTransport(cacheDirectory: root, configuration: .ephemeral)
            defer { resumed.getOrCreateSession().invalidateAndCancel() }
            let request = URLRequest(url: URL(string: "https://example.invalid/translation")!)
            let (data, _) = try await resumed.send(request, taskKey: key)
            #expect(data == transport.body)
        } else {
            #expect(files.isEmpty)
        }
    }

    @Test func middleRefusalResumesAfterOnlyTheRefusedLine() async throws {
        let lines = (0..<4).map { SubtitleLine(start: Double($0), end: Double($0)+0.8, text: "line-\($0)") }
        let recorder = TranslationCheckpointRecorder()
        #expect(RefusalDetector.isRefusalText("I’m sorry, I cannot comply with this request."))
        let first = RecordingAIRequestTransport(responseJSON: try Self.chatCompletionJSON(
            content: #"[{"i":0,"t":"你好"},{"i":1,"t":"抱歉，我无法翻译"},{"i":2,"t":"二"},{"i":3,"t":"三"}]"#, finishReason: "stop"
        ))
        let engine = CloudTranslationEngine(transport: first) { try AIResolvedEndpoint(profile: .openRouterDefault, apiKey: "stub") }
        do {
            _ = try await engine.translate(lines, sourceLanguage: .english, onCheckpoint: { await recorder.append($0) }, onProgress: { _ in })
            Issue.record("Expected refusal")
        } catch let refusal as SubtitleRefusal {
            #expect(refusal.index == 1)
        }
        let checkpoint = try #require(await recorder.items.last)
        #expect(checkpoint.completedCount == 1)
        let second = RecordingAIRequestTransport(responseJSON: try Self.chatCompletionJSON(
            content: #"[{"i":0,"t":"二"},{"i":1,"t":"三"}]"#, finishReason: "stop"
        ))
        let resumed = CloudTranslationEngine(transport: second) { try AIResolvedEndpoint(profile: .openRouterDefault, apiKey: "stub") }
        let result = try await resumed.translate(lines, sourceLanguage: .english, checkpoint: checkpoint, skipNextUnit: true, onProgress: { _ in })
        #expect(result.lines.map(\.translatedText) == ["你好", nil, "二", "三"])
        #expect(result.degradedCount == 1)
        #expect(await second.taskKeys.count == 1)
    }

    @Test func prefetchedTranslationCommitsInOrderAndStopsOnWriteFailure() async throws {
        let lines = (0..<5).map { SubtitleLine(start: Double($0), end: Double($0)+0.8, text: "line-\($0)") }
        let checkpoints = TranslationCheckpointRecorder()
        let started = OSAllocatedUnfairLock(initialState: Set<Int>())
        do {
            _ = try await SubtitleTranslationBatchRunner.run(
                lines: lines, batchSize: 2, engine: .cloudAI, sourceLanguage: .english, checkpoint: nil,
                onCheckpoint: { value in
                    await checkpoints.append(value)
                    if value.completedCount == 4 { throw CocoaError(.fileWriteOutOfSpace) }
                }, onProgress: { _ in }, prefetch: true
            ) { slice, start in
                _ = started.withLock { $0.insert(start) }
                if start == 0 { try await Task.sleep(for: .milliseconds(30)) }
                return (slice, 0, nil)
            }
            Issue.record("Expected checkpoint write error")
        } catch let error as CocoaError {
            #expect(error.code == .fileWriteOutOfSpace)
        }
        #expect(started.withLock { $0 } == [0, 2])
        #expect(await checkpoints.items.map(\.completedCount) == [2, 4])
    }

    @Test func skipOneTranslationOnly() async throws {
        let lines = (0..<30).map { SubtitleLine(start: Double($0), end: Double($0)+0.8, text: "line-\($0)") }
        let starts = OSAllocatedUnfairLock(initialState: [Int]())
        let result = try await SubtitleTranslationBatchRunner.run(
            lines: lines, batchSize: 25, engine: .cloudAI, sourceLanguage: .english,
            checkpoint: nil, skipNextUnit: true, onCheckpoint: { _ in }, onProgress: { _ in }
        ) { slice, start in
            starts.withLock { $0.append(start) }
            return (slice.map { SubtitleLine(id: $0.id, start: $0.start, end: $0.end, originalText: $0.originalText, translatedText: "译文") }, 0, nil)
        }
        #expect(result.degradedCount == 1)
        #expect(starts.withLock { $0 } == [1, 25])
        #expect(result.lines.filter { $0.translatedText == nil } == [lines[0]])
        #expect(result.lines.map(\.id) == lines.map(\.id))
    }
    private static func makeTempDir(_ name: String = UUID().uuidString) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisimi-ai-sub-tests-\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func makeLocalTrack(
        id: String = "track-1",
        title: String = "01.mp3",
        audioURL: URL
    ) throws -> TrackNode {
        let json = """
        {"type":"audio","title":"\(title)","hash":"\(id)","duration":30,"mediaStreamUrl":"\(audioURL.absoluteString)"}
        """
        return try JSONDecoder().decode(TrackNode.self, from: Data(json.utf8))
    }

    @Test func bilingualVTTAndNarrationCleaning() throws {
        let header = AISubtitleVTTHeader(bilingual: true, source: .asr, languageCode: "ja", degradedCount: 1)
        let lines = [
            SubtitleLine(
                start: 1.25,
                end: 4.5,
                originalText: "おやすみなさい（小声）",
                translatedText: "晚安，做个好梦 [轻笑] ♪"
            ),
            SubtitleLine(
                start: 5.0,
                end: 8.0,
                originalText: "（耳かき音）",
                translatedText: nil
            )
        ]

        let rendered = VTTWriter.render(lines, header: header)
        #expect(rendered.contains("WEBVTT"))
        #expect(rendered.contains("NOTE wisimi-ai-subtitle:"))
        #expect(rendered.contains("00:00:01.250 --> 00:00:04.500"))

        let parsed = SubtitleParser.parseDocument(rendered)
        #expect(parsed.header == header)
        #expect(parsed.lines.count == 2)
        #expect(parsed.lines[0].originalText == "おやすみなさい（小声）")
        #expect(parsed.lines[0].translatedText == "晚安，做个好梦 [轻笑] ♪")
        #expect(parsed.lines[0].isBilingual)
        #expect(parsed.lines[0].displayText(for: .originalOnly) == "おやすみなさい（小声）")
        #expect(parsed.lines[0].displayText(for: .chineseOnly) == "晚安，做个好梦 [轻笑] ♪")
        #expect(parsed.lines[0].displayText(for: .bilingual) == "晚安，做个好梦 [轻笑] ♪\nおやすみなさい（小声）")
        #expect(parsed.lines[0].narrationText == "晚安，做个好梦")
        #expect(!parsed.lines[1].isBilingual)
        #expect(parsed.lines[1].narrationText.isEmpty)

        // Legacy VTT & LRC compatibility
        let legacyVTT = "WEBVTT\n\n00:02.000 --> 00:05.000\n第一句\n"
        let legacyParsed = SubtitleParser.parse(legacyVTT)
        #expect(legacyParsed.count == 1)
        #expect(legacyParsed[0].originalText == "第一句")
        #expect(!legacyParsed[0].isBilingual)
    }

    @Test func postProcessorFiltersHallucinationsAndMergesFragments() {
        let raw = [
            SubtitleLine(start: 0.0, end: 0.5, text: "   ...   "),
            SubtitleLine(start: 1.0, end: 1.4, text: "今夜は"),
            SubtitleLine(start: 1.7, end: 2.3, text: "静かですね。"),
            SubtitleLine(start: 2.5, end: 3.1, text: "ゆっくり休んで"),
            // 4 consecutive identical hallucinations -> filtered out
            SubtitleLine(start: 10.0, end: 11.0, text: "ご視聴ありがとうございました"),
            SubtitleLine(start: 11.2, end: 12.2, text: "ご視聴ありがとうございました"),
            SubtitleLine(start: 12.4, end: 13.4, text: "ご視聴ありがとうございました"),
            SubtitleLine(start: 13.6, end: 14.6, text: "ご視聴ありがとうございました"),
            // Excessive internal char repetition -> filtered out
            SubtitleLine(start: 15.0, end: 17.0, text: "ああああああああああああああ")
        ]

        let processed = SubtitlePostProcessor.process(raw)
        #expect(processed.count == 2)
        #expect(processed[0].originalText == "今夜は静かですね。")
        #expect(processed[0].start == 1.0 && processed[0].end == 2.3)
        #expect(processed[1].originalText == "ゆっくり休んで")
    }

    @Test func openRouterTranslationParsingAndStrictRefusal() async throws {
        defer { AISubtitleHTTPStub.reset() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AISubtitleHTTPStub.self]
        let session = URLSession(configuration: config)

        let engine = CloudTranslationEngine(
            session: session,
            endpointProvider: {
                try AIResolvedEndpoint(profile: .openRouterDefault, apiKey: "test-openrouter-key")
            }
        )

        // 1. Normal JSON response wrapped in markdown code fences
        AISubtitleHTTPStub.respond = { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-openrouter-key")
            let body = #"{"choices":[{"message":{"content":"```json\n[{\"i\":0,\"t\":\"你好呀\"},{\"i\":1,\"t\":\"晚安\"}]\n```"},"finish_reason":"stop"}]}"#
            return (200, body)
        }
        let sample = [
            SubtitleLine(start: 0, end: 2, text: "こんにちは"),
            SubtitleLine(start: 2, end: 4, text: "おやすみ")
        ]
        let normalResult = try await engine.translate(sample, sourceLanguage: .japanese) { _ in }
        #expect(normalResult.degradedCount == 0)
        #expect(normalResult.lines.map(\.translatedText) == ["你好呀", "晚安"])

        // 2. Content-filter refusal throws explicitly without silent fallback
        AISubtitleHTTPStub.respond = { _ in
            let body = #"{"choices":[{"message":{"content":"I'm sorry, I cannot translate explicit content."},"finish_reason":"content_filter"}]}"#
            return (200, body)
        }
        do {
            _ = try await engine.translate(sample, sourceLanguage: .japanese) { _ in }
            Issue.record("Expected content_filter to throw explicitly")
        } catch let error as AISubtitleError {
            if case .translationFailed = error {
                // Expected explicit failure
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }

        // 3. Fatal 401 propagates credential error
        AISubtitleHTTPStub.respond = { _ in (401, "{}") }
        await #expect(throws: AISubtitleError.cloudInvalidCredential) {
            _ = try await engine.translate(sample, sourceLanguage: .japanese) { _ in }
        }
    }

    @Test func storageCRUDAndIntermediateCache() async throws {
        let root = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let storage = AISubtitleStorage(directory: root)
        let workID = UUID()
        let key = "track-abc"
        let lines = [
            SubtitleLine(start: 0, end: 3, originalText: "おはよう", translatedText: "早安")
        ]
        let header = AISubtitleVTTHeader(bilingual: true, source: .asr, languageCode: "ja")
        let record = AISubtitleTrackRecord(
            trackKey: key,
            trackTitle: "01.mp3",
            fileName: "\(key).vtt",
            bilingual: true,
            source: .asr,
            languageCode: "ja",
            degradedCueCount: 0,
            updatedAt: Date()
        )

        #expect(await !storage.hasAnySubtitle(for: workID))
        try await storage.save(lines: lines, header: header, record: record, localWorkID: workID)
        #expect(await storage.hasAnySubtitle(for: workID))
        #expect(AISubtitleStorage.hasStoredSubtitles(in: root.appendingPathComponent(workID.uuidString)))

        let loaded = try await storage.loadSubtitles(for: workID, trackKey: key)
        #expect(loaded?.count == 1)
        #expect(loaded?.first?.translatedText == "早安")

        try await storage.saveIntermediate(lines: [SubtitleLine(start: 0, end: 2, text: "中間")], for: workID, trackKey: key)
        let cached = await storage.loadIntermediate(for: workID, trackKey: key)
        #expect(cached?.first?.originalText == "中間")
        await storage.clearIntermediate(for: workID, trackKey: key)
        #expect(await storage.loadIntermediate(for: workID, trackKey: key) == nil)

        try await storage.remove(localWorkID: workID, trackKey: key)
        #expect(await !storage.hasAnySubtitle(for: workID))
    }

    @Test func storeQueueLifecycleCrashRecoveryAndLibrarySync() async throws {
        let root = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let importInput = root.appendingPathComponent("input/生肉作品", isDirectory: true)
        try FileManager.default.createDirectory(at: importInput, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: TestFixtures.silenceMP3URL, to: importInput.appendingPathComponent("01.mp3"))

        let libraryDir = root.appendingPathComponent("LocalWorks", isDirectory: true)
        let library = LocalWorkLibrary(directory: libraryDir, requiresSecurityScope: false)
        let plan = try await library.inspect(importInput)
        let imported = try await library.importWork(plan)
        #expect(!imported.hasSubtitle)

        let loadedWork = try await library.loadWork(imported.id)
        let track = try #require(loadedWork.tracks.first)

        let storage = AISubtitleStorage(directory: libraryDir)
        let queueURL = root.appendingPathComponent("AISubtitleQueue.json")

        let transcriber = StubTranscriber(lines: [
            SubtitleLine(start: 0, end: 4, text: "ただいま")
        ])
        let translator = StubTranslator(resultHandler: { lines in
            let out = lines.map {
                SubtitleLine(id: $0.id, start: $0.start, end: $0.end, originalText: $0.originalText, translatedText: "我回来了")
            }
            return TranslationBatchResult(lines: out, degradedCount: 1)
        })

        var updatedEvents: [(UUID, String)] = []
        let store = AISubtitleStore(
            storage: storage,
            transcriber: transcriber,
            appleTranslator: translator,
            cloudTranslator: translator,
            queueURL: queueURL,
            library: library,
            onSubtitleEvent: { event in
                if case .finalized(let workID, let trackID, _, _, _) = event {
                    updatedEvents.append((workID, trackID))
                }
            }
        )

        store.enqueue(
            items: [AISubtitleRequestItem(localWorkID: imported.id, track: track, existingSubtitleURL: nil, mode: .transcribeAudio)],
            sourceLanguage: .japanese,
            translateToChinese: true,
            translationEngine: .appleOffline
        )

        try await waitUntil {
            store.jobs.first?.status == .completed && !updatedEvents.isEmpty
        }

        #expect(updatedEvents.count == 1)
        #expect(store.noticeMessage?.contains("1 句") == true)

        let refreshed = try await library.loadWork(imported.id)
        #expect(refreshed.work.hasSubtitle)
        #expect(refreshed.tracks.contains { $0.title == "01.ai.zh.vtt" })

        // Verify crash recovery resets active jobs to .paused and resumes translation using intermediate cache
        let interruptedJob = AISubtitleJob(
            id: UUID(),
            localWorkID: imported.id,
            trackID: track.id,
            trackKey: AISubtitleKey.trackKey(for: track),
            trackTitle: track.title,
            audioURLString: try #require(track.playbackURL?.absoluteString),
            existingSubtitleURLString: nil,
            duration: 30,
            mode: .transcribeAudio,
            sourceLanguage: .japanese,
            translateToChinese: true,
            translationEngine: .appleOffline,
            status: .translating,
            progress: 0.65,
            errorMessage: nil,
            degradedCueCount: 0,
            hasIntermediateTranscript: true,
            createdAt: Date()
        )
        try await storage.saveIntermediate(
            lines: [SubtitleLine(start: 0, end: 3, text: "おかえり")],
            for: imported.id,
            trackKey: interruptedJob.trackKey
        )
        try JSONEncoder().encode([interruptedJob]).write(to: queueURL, options: .atomic)

        let countingTranscriber = StubTranscriber(lines: [SubtitleLine(start: 0, end: 3, text: "SHOULD_NOT_RUN")])
        let recoveredStore = AISubtitleStore(
            storage: storage,
            transcriber: countingTranscriber,
            appleTranslator: translator,
            cloudTranslator: translator,
            queueURL: queueURL,
            library: library
        )
        #expect(recoveredStore.jobs.count == 1)
        #expect(recoveredStore.jobs[0].status == .paused)
        #expect(recoveredStore.jobs[0].pauseReason == .systemSuspended)
        #expect(recoveredStore.jobs[0].errorMessage == nil)
        #expect(recoveredStore.jobs[0].statusLine == "切回前台后继续")

        recoveredStore.resume(jobID: interruptedJob.id)
        try await waitUntil {
            recoveredStore.jobs.first?.status == .completed
        }
        #expect(await countingTranscriber.callCount == 0)

        // Test pause, cancel, retryFailed and .translateExistingSubtitle mode
        let subURL = root.appendingPathComponent("02.vtt")
        try "WEBVTT\n\n00:00.000 --> 00:04.000\nこんにちは\n".write(to: subURL, atomically: true, encoding: .utf8)
        let track2 = try JSONDecoder().decode(
            TrackNode.self,
            from: Data("""
            {"type":"audio","title":"02.mp3","hash":"track-2","duration":20,"mediaStreamUrl":"\(try #require(track.playbackURL).absoluteString)"}
            """.utf8)
        )
        let failingTranslator = StubTranslator(resultHandler: { _ in
            throw AISubtitleError.translationFailed("临时失败")
        })
        let retryStore = AISubtitleStore(
            storage: storage,
            transcriber: countingTranscriber,
            appleTranslator: failingTranslator,
            cloudTranslator: failingTranslator,
            queueURL: root.appendingPathComponent("AISubtitleQueueRetry.json"),
            library: library
        )
        retryStore.enqueue(
            items: [AISubtitleRequestItem(localWorkID: imported.id, track: track2, existingSubtitleURL: subURL, mode: .translateExistingSubtitle)],
            sourceLanguage: .japanese,
            translateToChinese: true,
            translationEngine: .appleOffline
        )
        try await waitUntil { retryStore.jobs.first?.status == .failed }
        #expect(retryStore.summary(forLocalWork: imported.id).failedCount == 1)
        retryStore.retryFailed(localWorkID: imported.id)
        if let jobID = retryStore.jobs.first?.id {
            retryStore.pause(jobID: jobID)
            retryStore.cancel(jobID: jobID)
        }
        #expect(retryStore.jobs.isEmpty)

        // Verify stale sandbox container URLs re-resolve cleanly via LocalWorkLibrary on retry/resume
        let staleAudioURL = "file:///var/mobile/Containers/Data/Application/OLD-SANDBOX-UUID/Library/Application%20Support/LocalWorks/\(imported.id.uuidString)/files/01.mp3"
        let staleJob = AISubtitleJob(
            id: UUID(),
            localWorkID: imported.id,
            trackID: track.id,
            trackKey: AISubtitleKey.trackKey(for: track),
            trackTitle: track.title,
            audioURLString: staleAudioURL,
            existingSubtitleURLString: nil,
            duration: 30,
            mode: .transcribeAudio,
            sourceLanguage: .japanese,
            translateToChinese: true,
            translationEngine: .appleOffline,
            status: .failed,
            progress: 0,
            errorMessage: AISubtitleError.missingAudioFile.localizedDescription,
            degradedCueCount: 0,
            hasIntermediateTranscript: false,
            createdAt: Date()
        )
        try JSONEncoder().encode([staleJob]).write(to: queueURL, options: .atomic)

        let freshTranscriber = StubTranscriber(lines: [SubtitleLine(start: 0, end: 3, text: "おかえりなさい")])
        let staleRecoveryStore = AISubtitleStore(
            storage: storage,
            transcriber: freshTranscriber,
            appleTranslator: translator,
            cloudTranslator: translator,
            queueURL: queueURL,
            library: library
        )
        staleRecoveryStore.retryFailed(localWorkID: imported.id)
        try await waitUntil {
            staleRecoveryStore.jobs.first?.status == .completed
        }
        #expect(await freshTranscriber.callCount == 1)

        try await recoveredStore.deleteSubtitle(localWorkID: imported.id, track: track)
        let afterDelete = try await library.loadWork(imported.id)
        #expect(!afterDelete.work.hasSubtitle)

        try await storage.save(
            lines: [SubtitleLine(start: 0, end: 2, text: "もう一度")],
            header: AISubtitleVTTHeader(bilingual: false, source: .asr, languageCode: "ja", degradedCount: 0),
            record: AISubtitleTrackRecord(
                trackKey: AISubtitleKey.trackKey(for: track),
                trackTitle: track.title,
                fileName: "\(AISubtitleKey.trackKey(for: track)).vtt",
                bilingual: false,
                source: .asr,
                languageCode: "ja",
                degradedCueCount: 0,
                updatedAt: Date()
            ),
            localWorkID: imported.id
        )
        await library.refreshSubtitleAvailability(for: imported.id, storage: storage)
        let refreshedAfterSave = try await library.loadWork(imported.id)
        #expect(refreshedAfterSave.work.hasSubtitle)
        var notifiedTracks: [String] = []
        staleRecoveryStore.onSubtitleEvent = { event in
            if case .reverted(_, let trackID, _, _, _) = event {
                notifiedTracks.append(trackID)
            }
        }
        let revisionBefore = staleRecoveryStore.revision
        await staleRecoveryStore.removeSubtitlesForDeletedTracks(localWorkID: imported.id, tracks: [track])
        #expect(staleRecoveryStore.revision == revisionBefore + 1)
        #expect(notifiedTracks == [track.id])
        let afterBulkDelete = try await library.loadWork(imported.id)
        #expect(!afterBulkDelete.work.hasSubtitle)
    }

    @Test func playerHotReloadAndSourceDisplayModeSwitching() async throws {
        let root = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let workID = UUID()
        let libraryDir = root.appendingPathComponent("LocalWorks", isDirectory: true)
        let storage = AISubtitleStorage(directory: libraryDir)

        let audioURL = root.appendingPathComponent("01.mp3")
        let originalSubURL = root.appendingPathComponent("01.vtt")
        try FileManager.default.copyItem(at: TestFixtures.silenceMP3URL, to: audioURL)
        try "WEBVTT\n\n00:00.000 --> 00:05.000\n元の字幕\n".write(to: originalSubURL, atomically: true, encoding: .utf8)

        let tracksJSON = """
        [
          {"type":"audio","title":"01.mp3","hash":"t1","duration":10,"mediaStreamUrl":"\(audioURL.absoluteString)"},
          {"type":"text","title":"01.vtt","hash":"s1","mediaDownloadUrl":"\(originalSubURL.absoluteString)"}
        ]
        """
        let siblings = try JSONDecoder().decode([TrackNode].self, from: Data(tracksJSON.utf8))
        let work = WorkPresentation(
            reference: .local(workID),
            title: "测试作品",
            circle: nil,
            duration: 10,
            rating: nil,
            sales: nil,
            catalogCode: nil,
            hasSubtitle: true,
            coverURL: nil,
            tags: [],
            voiceActors: []
        )

        let source = WorkSource(client: makeStubClient(), library: LocalWorkLibrary(directory: libraryDir, requiresSecurityScope: false))
        let player = WorkAudioPlayer(source: source, narrationSettings: AINarrationSettings(), subtitleStorage: storage)
        var intents: [Bool] = []
        player.onPlaybackIntentChanged = { intents.append($0) }
        player.updatePlaybackProgress(state: .preparing)
        player.updatePlaybackProgress(state: .playing)
        player.updatePlaybackProgress(state: .paused)
        #expect(intents == [true, false])
        player.onPlaybackIntentChanged = nil
        player.play(queue: siblings.playableTracks, start: siblings[0], siblings: siblings, work: work)

        try await waitUntil { !player.subtitles.isEmpty }
        #expect(player.activeSubtitleSource == .original)
        #expect(player.availableSubtitleSources == [.original])
        #expect(player.subtitles.first?.originalText == "元の字幕")

        // Save AI bilingual subtitle and trigger hot reload while playing
        let key = AISubtitleKey.trackKey(for: siblings[0])
        let aiRecord = AISubtitleTrackRecord(
            trackKey: key,
            trackTitle: "01.mp3",
            fileName: "\(key).vtt",
            bilingual: true,
            source: .translate,
            languageCode: "ja",
            degradedCueCount: 0,
            updatedAt: Date()
        )
        try await storage.save(
            lines: [SubtitleLine(start: 0, end: 5, originalText: "元の字幕", translatedText: "原配中文译文")],
            header: AISubtitleVTTHeader(bilingual: true, source: .translate, languageCode: "ja"),
            record: aiRecord,
            localWorkID: workID
        )

        player.handleSubtitleEvent(.finalized(
            localWorkID: workID,
            trackID: siblings[0].id,
            trackKey: key,
            trackTitle: siblings[0].title,
            mediaURLString: nil
        ))
        try await waitUntil { player.activeSubtitleSource == .aiGenerated }

        #expect(player.availableSubtitleSources == [.original, .aiGenerated])
        #expect(player.hasBilingualSubtitles)
        #expect(player.subtitles.first?.translatedText == "原配中文译文")
        #expect(player.subtitles.first?.narrationText == "原配中文译文")

        player.setSubtitleDisplayMode(.chineseOnly)
        #expect(player.subtitleDisplayMode == .chineseOnly)
        player.selectSubtitleSource(.original)
        #expect(player.activeSubtitleSource == .original)
        #expect(player.subtitles.first?.translatedText == nil)

        if player.playbackState.wantsPlayback {
            player.togglePlayback()
        }
    }

    @Test func aiProviderAccountStoreMultiProviderValidation() async throws {
        defer { AISubtitleHTTPStub.reset() }
        let root = try Self.makeTempDir("account")
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("provider-config.json")

        let keychain = InMemoryKeychain()
        let credentialStore = AICredentialStore(
            service: "wisimi.account-test.\(UUID().uuidString)",
            operations: keychain.operations
        )
        defer {
            try? credentialStore.delete(for: .openRouter)
            try? credentialStore.delete(for: .customOpenAI)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AISubtitleHTTPStub.self]
        let session = URLSession(configuration: config)
        let account = AIProviderAccountStore(
            credentialStore: credentialStore,
            session: session,
            configURL: configURL
        )
        #expect(account.activeProviderID == .openRouter)
        #expect(!account.isActiveConfigured)

        // Missing token fails gracefully
        await account.verifyAndSave()
        if case .invalid = account.validationState {} else { Issue.record("Missing token should fail validation") }

        // Valid /api/v1/key response saves token and decodes quota
        AISubtitleHTTPStub.respond = { request in
            #expect(request.url?.path == "/api/v1/key")
            #expect(request.httpMethod == "GET")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-or-free-check")
            let json = #"{"data":{"label":"my-key","limit":100,"limit_remaining":74.5,"limit_reset":"monthly","usage":25.5,"is_free_tier":false}}"#
            return (200, json)
        }
        await account.verifyAndSave(providerID: .openRouter, candidateToken: " sk-or-free-check ")
        #expect(account.isActiveConfigured)
        #expect(try credentialStore.load(for: .openRouter) == "sk-or-free-check")
        #expect(account.keyInfo?.limitRemaining == 74.5)
        #expect(account.keyInfo?.summaryText.contains("74.50") == true)
        if case .valid(_, let info) = account.validationState {
            #expect(info?.usage == 25.5)
        } else {
            Issue.record("Valid key should enter .valid state")
        }

        // 401 maps to invalid token without deleting previously saved token
        AISubtitleHTTPStub.respond = { _ in (401, "{}") }
        await account.verifyAndSave(providerID: .openRouter, candidateToken: "bad-key")
        if case .invalid(let msg) = account.validationState {
            #expect(msg.contains("无效"))
        } else {
            Issue.record("401 should fail validation")
        }

        // Custom OpenAI-compatible validation via /models returns .invalid on 404
        account.selectProvider(.customOpenAI)
        #expect(account.activeProviderID == .customOpenAI)
        #expect(!account.isActiveConfigured)

        AISubtitleHTTPStub.respond = { request in
            #expect(request.url?.absoluteString == "https://relay.example.com/v1/models")
            return (404, "{}")
        }
        await account.verifyAndSave(
            providerID: .customOpenAI,
            baseURLString: "https://relay.example.com/v1/",
            candidateToken: "sk-relay-1"
        )
        if case .invalid(let msg) = account.validationState {
            #expect(msg.contains("404"))
        } else {
            Issue.record("404 on /models should enter .invalid")
        }

        AISubtitleHTTPStub.respond = { request in
            #expect(request.url?.absoluteString == "https://relay.example.com/v1/models")
            return (200, #"{"data":[{"id":"deepseek-chat"}]}"#)
        }
        await account.verifyAndSave(
            providerID: .customOpenAI,
            baseURLString: "https://relay.example.com/v1/",
            candidateToken: "sk-relay-1"
        )
        #expect(account.isActiveConfigured)
        #expect(account.customBaseURLString == "https://relay.example.com/v1")
        let customEndpoint = try account.resolvedActiveEndpoint()
        #expect(customEndpoint.profile.id == .customOpenAI)
        #expect(customEndpoint.apiKey == "sk-relay-1")
        // OpenRouter key stays intact in its own slot
        #expect(account.isConfigured(for: .openRouter))

        // Persistence across restart restores customOpenAI active provider & URL
        let restored = AIProviderAccountStore(
            credentialStore: credentialStore,
            session: session,
            configURL: configURL
        )
        #expect(restored.activeProviderID == .customOpenAI)
        #expect(restored.customBaseURLString == "https://relay.example.com/v1")
        #expect(restored.isActiveConfigured)

        try account.deleteToken(for: .openRouter)
        #expect(!account.isConfigured(for: .openRouter) && account.keyInfo == nil)
        try account.deleteToken(for: .customOpenAI)
        #expect(!account.isActiveConfigured && account.validationState == .idle)
    }

    @Test func aiProviderAccountStoreCustomModelsProbeAndRefreshEdgeCases() async throws {
        defer { AISubtitleHTTPStub.reset() }
        let root = try Self.makeTempDir("account-edge")
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("provider-config.json")

        let keychain = InMemoryKeychain()
        let credentialStore = AICredentialStore(
            service: "wisimi.account-edge.\(UUID().uuidString)",
            operations: keychain.operations
        )
        defer {
            try? credentialStore.delete(for: .openRouter)
            try? credentialStore.delete(for: .customOpenAI)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AISubtitleHTTPStub.self]
        let session = URLSession(configuration: config)
        let account = AIProviderAccountStore(
            credentialStore: credentialStore,
            session: session,
            configURL: configURL
        )

        // Unlimited / free-tier AIProviderKeyInfo formatting + refreshKeyInfoIfConfigured
        AISubtitleHTTPStub.respond = { _ in
            (200, #"{"data":{"label":null,"limit":null,"limit_remaining":null,"limit_reset":null,"usage":null,"is_free_tier":true}}"#)
        }
        await account.verifyAndSave(providerID: .openRouter, candidateToken: "sk-or-free")
        #expect(account.keyInfo?.summaryText.contains("无限额") == true)
        #expect(account.keyInfo?.summaryText.contains("免费层") == true)

        AISubtitleHTTPStub.respond = { _ in
            (200, #"{"data":{"label":"k","limit":50,"limit_remaining":40.0,"limit_reset":null,"usage":10.0,"is_free_tier":false}}"#)
        }
        await account.refreshKeyInfoIfConfigured()
        #expect(account.keyInfo?.limitRemaining == 40.0)
        if case .valid(let summary, _) = account.validationState {
            #expect(summary.contains("40.00"))
        } else {
            Issue.record("refreshKeyInfoIfConfigured should update valid summary")
        }

        // Custom OpenAI /models 200 with model list & non-JSON body
        account.selectProvider(.customOpenAI)
        AISubtitleHTTPStub.respond = { _ in (200, #"{"data":[{"id":"gpt-4o"},{"id":"deepseek-chat"}]}"#) }
        await account.verifyAndSave(
            providerID: .customOpenAI,
            baseURLString: "https://api.example.com/v1",
            candidateToken: "sk-custom-1"
        )
        if case .valid(let summary, _) = account.validationState {
            #expect(summary.contains("2 个模型"))
        } else {
            Issue.record("200 /models with data should report model count")
        }

        AISubtitleHTTPStub.respond = { _ in (200, "ok") }
        await account.verifyAndSave(providerID: .customOpenAI, baseURLString: "https://api.example.com/v1", candidateToken: nil)
        if case .invalid(let msg) = account.validationState {
            #expect(msg.contains("异常"))
        } else {
            Issue.record("200 /models with non-JSON body must fail validation")
        }

        AISubtitleHTTPStub.respond = { _ in (200, "<html><body>Wi-Fi Login</body></html>") }
        await account.verifyAndSave(providerID: .customOpenAI, baseURLString: "https://api.example.com/v1", candidateToken: nil)
        if case .invalid(let msg) = account.validationState {
            #expect(msg.contains("异常"))
        } else {
            Issue.record("200 /models with HTML body must fail validation")
        }

        // Custom OpenAI 401, 500, and timeout errors
        AISubtitleHTTPStub.respond = { _ in (401, "{}") }
        await account.verifyAndSave(providerID: .customOpenAI, baseURLString: "https://api.example.com/v1", candidateToken: "bad")
        if case .invalid(let msg) = account.validationState { #expect(msg.contains("无效")) } else { Issue.record("Expected invalid on 401") }

        AISubtitleHTTPStub.respond = { _ in (500, "{}") }
        await account.verifyAndSave(providerID: .customOpenAI, baseURLString: "https://api.example.com/v1", candidateToken: "bad")
        if case .invalid(let msg) = account.validationState { #expect(msg.contains("500")) } else { Issue.record("Expected invalid on 500") }

        AISubtitleHTTPStub.respond = { _ in throw URLError(.timedOut) }
        await account.verifyAndSave(providerID: .customOpenAI, baseURLString: "https://api.example.com/v1", candidateToken: "bad")
        if case .invalid(let msg) = account.validationState { #expect(msg.contains("超时")) } else { Issue.record("Expected timeout message") }

        // Corrupt config file falls back cleanly to defaults
        try Data("{corrupt".utf8).write(to: configURL)
        let recovered = AIProviderAccountStore(
            credentialStore: credentialStore,
            session: session,
            configURL: configURL
        )
        #expect(recovered.activeProviderID == .openRouter)
        #expect(recovered.customBaseURLString.isEmpty)
        #expect(recovered.profile(for: .customOpenAI).baseURL.host == "unconfigured.invalid")

        // Missing OpenRouter token reports invalid state before hitting network
        try credentialStore.delete(for: .openRouter)
        await recovered.verifyAndSave(providerID: .openRouter, candidateToken: nil)
        if case .invalid(let msg) = recovered.validationState {
            #expect(msg.contains("API Key"))
        } else {
            Issue.record("Expected missing API key error")
        }

        // OpenRouter empty-summary KeyInfo + 401/500/invalid-JSON/network errors
        #expect(AIProviderKeyInfo(limit: 10, limitRemaining: nil, usage: nil, isFreeTier: false).summaryText == "Key 验证通过")
        AISubtitleHTTPStub.respond = { _ in (401, "{}") }
        await recovered.verifyAndSave(providerID: .openRouter, candidateToken: "sk-or-bad")
        if case .invalid(let msg) = recovered.validationState { #expect(msg.contains("无效")) } else { Issue.record("Expected invalid on OpenRouter 401") }
        AISubtitleHTTPStub.respond = { _ in (503, "{}") }
        await recovered.verifyAndSave(providerID: .openRouter, candidateToken: "sk-or-bad")
        if case .invalid(let msg) = recovered.validationState { #expect(msg.contains("503")) } else { Issue.record("Expected 503 on OpenRouter server error") }
        AISubtitleHTTPStub.respond = { _ in (200, "not-json") }
        await recovered.verifyAndSave(providerID: .openRouter, candidateToken: "sk-or-bad")
        if case .invalid(let msg) = recovered.validationState { #expect(msg.contains("异常")) } else { Issue.record("Expected invalidResponse on malformed JSON") }
        AISubtitleHTTPStub.respond = { _ in throw URLError(.notConnectedToInternet) }
        await recovered.verifyAndSave(providerID: .openRouter, candidateToken: "sk-or-bad")
        if case .invalid(let msg) = recovered.validationState { #expect(msg.contains("网络")) } else { Issue.record("Expected network error") }

        // Custom OpenAI is not considered configured when baseURL is invalid despite saved key
        try credentialStore.save("sk-custom-orphan", for: .customOpenAI)
        #expect(!recovered.isConfigured(for: .customOpenAI))
        try credentialStore.delete(for: .customOpenAI)

        account.removeToken(for: .openRouter)
        #expect(!account.isConfigured(for: .openRouter))
        #expect(account.validationState == .idle)
    }

    @Test func openRouterCatalogCachingAndCostEstimation() async throws {
        defer { AISubtitleHTTPStub.reset() }
        let root = try Self.makeTempDir("catalog")
        defer { try? FileManager.default.removeItem(at: root) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AISubtitleHTTPStub.self]
        let session = URLSession(configuration: config)

        var fetchCount = 0
        AISubtitleHTTPStub.respond = { request in
            #expect(request.url?.path == "/api/v1/models")
            fetchCount += 1
            let json = """
            {"data":[
              {"id":"deepseek/deepseek-chat","name":"DeepSeek Chat","context_length":128000,"pricing":{"prompt":"0.00000027","completion":"0.0000011"},"architecture":{"input_modalities":["text"],"output_modalities":["text"]},"supported_parameters":["temperature"]},
              {"id":"openai/dall-e-3","name":"DALL-E 3","context_length":4000,"pricing":{"prompt":"0","completion":"0"},"architecture":{"input_modalities":["text"],"output_modalities":["image"]}}
            ]}
            """
            return (200, json)
        }

        let service = AIModelCatalogService(session: session, cacheDirectory: root, ttl: 3600)
        let first = try await service.fetchModels()
        #expect(fetchCount == 1)
        #expect(first.count == 2)
        let deepseek = try #require(first.first(where: { $0.id == "deepseek/deepseek-chat" }))
        #expect(deepseek.supportsTextChat)
        #expect(deepseek.contextLengthText == "128K ctx")
        #expect(deepseek.tokenPriceHint(includingAudio: false) == "每百万 Token · 文本输入 $0.27 · 输出 $1.1")
        #expect(first.first(where: { $0.id == "openai/dall-e-3" })?.supportsTextChat == false)

        // Second call hits TTL cache without hitting network
        let second = try await service.fetchModels()
        #expect(fetchCount == 1)
        #expect(second == first)

        // Force refresh surfaces error when offline while cachedModels retains last snapshot
        AISubtitleHTTPStub.respond = { _ in throw URLError(.notConnectedToInternet) }
        do {
            _ = try await service.fetchModels(forceRefresh: true)
            Issue.record("Expected URLError on forced refresh while offline")
        } catch is URLError {}
        #expect(await service.cachedModels() == first)
    }

    @Test func subtitlePreferencesAndModelAvailability() throws {
        let suite = "AISubtitlePrefs-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let prefs = AISubtitlePreferences(defaults: defaults)
        #expect(prefs.defaultSourceLanguage == .japanese)
        #expect(prefs.defaultTranslateToChinese)
        #expect(prefs.defaultServiceMode == .onDeviceOffline)
        #expect(prefs.translationModelPreset == .deepseekChat)
        #expect(prefs.effectiveTranslationModelID(for: .openRouter) == "deepseek/deepseek-chat")
        #expect(prefs.temperature == 0.2)

        prefs.defaultServiceMode = .cloudAI
        #expect(prefs.defaultASREngine == .cloudAI)
        prefs.applySelectedModelSlug("anthropic/claude-3.5-sonnet")
        #expect(prefs.translationModelPreset == .claudeSonnet)

        prefs.applySelectedModelSlug("meta-llama/llama-3.3-70b-instruct")
        #expect(prefs.translationModelPreset == .custom)
        #expect(prefs.effectiveTranslationModelID(for: .openRouter) == "meta-llama/llama-3.3-70b-instruct")

        prefs.temperature = 5.0
        #expect(prefs.temperature == 0.7)
        prefs.providerSort = .price

        // Per-provider customOpenAI model IDs stay isolated from OpenRouter presets
        #expect(prefs.effectiveTranslationModelID(for: .customOpenAI) == AISubtitlePreferences.defaultCustomOpenAITranslationModelID)
        #expect(prefs.effectiveMultimodalModelID(for: .customOpenAI) == AISubtitlePreferences.defaultCustomOpenAIMultimodalModelID)
        prefs.applySelectedModelSlug("gpt-4o-mini", for: .customOpenAI)
        prefs.applySelectedMultimodalModelSlug("gpt-4o-audio-preview", for: .customOpenAI)

        let restored = AISubtitlePreferences(defaults: defaults)
        #expect(restored.defaultASREngine == .cloudAI)
        #expect(restored.effectiveTranslationModelID(for: .openRouter) == "meta-llama/llama-3.3-70b-instruct")
        #expect(restored.effectiveTranslationModelID(for: .customOpenAI) == "gpt-4o-mini")
        #expect(restored.effectiveMultimodalModelID(for: .customOpenAI) == "gpt-4o-audio-preview")
        #expect(restored.translationOptions(for: .customOpenAI).providerID == .customOpenAI)
        #expect(restored.multimodalOptions(for: .customOpenAI).providerID == .customOpenAI)
        #expect(restored.temperature == 0.7)
        #expect(restored.providerSort == .price)

        let catalog = [
            AIModelInfo(
                id: "deepseek/deepseek-chat",
                name: "DeepSeek Chat",
                contextLength: 128_000,
                promptPricePerToken: 0.00000027,
                completionPricePerToken: 0.0000011,
                audioPricePerToken: nil,
                inputModalities: ["text"],
                outputModalities: ["text"]
            )
        ]
        #expect(AIModelCatalog.resolveStatus(slug: "deepseek/deepseek-chat", in: []) == .unknown)
        #expect(AIModelCatalog.resolveStatus(slug: "missing/model", in: catalog) == .notFoundInCatalog)
        if case .available(let info) = AIModelCatalog.resolveStatus(slug: "deepseek/deepseek-chat", in: catalog) {
            #expect(info.id == "deepseek/deepseek-chat")
        } else {
            Issue.record("Expected .available for catalog model")
        }
    }

    @Test func cloudTranslationRequestRespectsCapabilities() throws {
        let options = AITranslationOptions(
            modelID: "qwen/qwen-plus",
            style: .gentleASMR,
            temperature: 0.45,
            providerSort: .price
        )
        let openRouterEndpoint = try AIResolvedEndpoint(profile: .openRouterDefault, apiKey: "sk-or-test")
        let request = try CloudTranslationEngine.makeRequest(
            batch: [SubtitleLine(start: 0, end: 2, text: "おやすみ")],
            contextLines: [],
            sourceLanguage: .japanese,
            options: options,
            endpoint: openRouterEndpoint
        )
        #expect(request.url?.absoluteString == "https://openrouter.ai/api/v1/chat/completions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-or-test")
        let body = try #require(request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        #expect(body["model"] as? String == "qwen/qwen-plus")
        #expect(abs((body["temperature"] as? Double ?? 0) - 0.45) < 0.001)
        let provider = body["provider"] as? [String: Any]
        #expect(provider?["sort"] as? String == "price")
        let messages = body["messages"] as? [[String: Any]]
        let sys = messages?.first?["content"] as? String ?? ""
        #expect(sys.contains("whispered ASMR"))

        let customProfile = try AIProviderProfile.customOpenAI(baseURLString: "https://relay.example.com/v1")
        let customEndpoint = try AIResolvedEndpoint(profile: customProfile, apiKey: "sk-relay")
        let customRequest = try CloudTranslationEngine.makeRequest(
            batch: [SubtitleLine(start: 0, end: 2, text: "おやすみ")],
            contextLines: [],
            sourceLanguage: .japanese,
            options: options,
            endpoint: customEndpoint
        )
        #expect(customRequest.url?.absoluteString == "https://relay.example.com/v1/chat/completions")
        #expect(customRequest.value(forHTTPHeaderField: "Authorization") == "Bearer sk-relay")
        let customBody = try #require(customRequest.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        #expect(customBody["provider"] == nil)
    }

    @Test func pullBasedPCMSequenceDeliversAllFramesWithoutDropping() async throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
        let (sequence, duration) = try await AppleSpeechTranscriber.makePCMInputSequence(
            for: TestFixtures.silenceMP3URL,
            format: format
        )
        #expect(duration > 0)
        var totalFrames = 0
        for try await input in sequence {
            totalFrames += Int(input.bufferDuration.seconds * 16_000)
        }
        #expect(totalFrames > 0)
    }

    @Test(.tags(.deviceSmoke))
    func acousticChunkerPlansSilenceValleysAndOverlapFallback() async throws {
        let root = try Self.makeTempDir("chunker")
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. VAD silence gap inside [15s, 38s] produces clean non-overlapping cut near 28s
        let vadWithGap = [
            SpeechInterval(start: 0.5, end: 26.8),
            SpeechInterval(start: 27.6, end: 52.0)
        ]
        let valleyWindows = AcousticChunker.planWindows(vadSegments: vadWithGap, totalDuration: 55.0)
        #expect(valleyWindows.count == 2)
        #expect(valleyWindows[0].startOffset == 0)
        #expect(abs(valleyWindows[0].endOffset - 27.2) < 0.05)
        #expect(valleyWindows[1].overlapLeadSeconds == 0)
        #expect(abs(valleyWindows[1].startOffset - valleyWindows[0].endOffset) < 0.01)

        // 2. Continuous speech without >=0.20s silence gap triggers 2.5s overlap bridge
        let vadContinuous = [SpeechInterval(start: 0.0, end: 60.0)]
        let overlapWindows = AcousticChunker.planWindows(vadSegments: vadContinuous, totalDuration: 60.0)
        #expect(overlapWindows.count >= 2)
        #expect(abs(overlapWindows[1].overlapLeadSeconds - 2.5) < 0.01)
        #expect(overlapWindows[1].startOffset < overlapWindows[0].endOffset)

        // 3. SileroVADEngine + Accelerate Silero VAD + M4A chunk encoding work on real audio fixtures
        let wavURL = root.appendingPathComponent("tone.wav")
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
        let totalSamples = 32_000 // 2.0s: 0.5s silence + 1.0s tone + 0.5s silence
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(totalSamples))!
        buffer.frameLength = AVAudioFrameCount(totalSamples)
        if let channel = buffer.int16ChannelData?[0] {
            for i in 0..<totalSamples {
                if i >= 8_000 && i < 24_000 {
                    channel[i] = Int16(sin(Double(i) * 0.08) * 12_000)
                } else {
                    channel[i] = 0
                }
            }
        }
        try AVAudioFile(
            forWriting: wavURL,
            settings: format.settings,
            commonFormat: .pcmFormatInt16,
            interleaved: true
        ).write(from: buffer)

        let (vadSegs, vadDur) = try await SileroVADEngine.detectSpeechIntervals(from: wavURL)
        #expect(vadDur > 1.8)
        #expect(vadSegs.allSatisfy { $0.start >= 0 && $0.end <= vadDur + 0.05 })

        let probs: [Float] = [0.1, 0.1, 0.8, 0.8, 0.8, 0.8, 0.8, 0.8, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1]
        let segmented = SileroVADEngine.segmentProbabilities(probs, frameDuration: 0.05, totalDuration: 0.90)
        #expect(segmented.count == 1)
        #expect(segmented[0].start < 0.15 && segmented[0].end > 0.35)

        let scanPlan = try await AcousticChunker.scanAudioWindows(from: wavURL)
        #expect(scanPlan.totalDuration > 1.8 && scanPlan.windows.count == 1)
        let encoded = try await AcousticChunker.encodeM4AChunk(
            from: wavURL,
            window: scanPlan.windows[0],
            totalCount: scanPlan.windows.count
        )
        #expect(!encoded.m4aData.isEmpty)
        #expect(abs(encoded.startOffset - scanPlan.windows[0].startOffset) < 0.05)
    }

    @Test func hybridSubtitleAlignerPhoneticTokenizerAndSplitting() {
        // 1. Full-segment JapanesePhoneticTokenizer avoids isolated-kanji misreading
        let tokens = JapanesePhoneticTokenizer.tokenizeWithRanges("普通に嫉妬してた")
        let joinedRomaji = tokens.map(\.romaji).joined(separator: " ")
        #expect(joinedRomaji.contains("futsuu"))
        #expect(joinedRomaji.contains("shitto"))
        #expect(!joinedRomaji.contains("hiroshi"))

        // 2. dpVADAlignChunk maps block boundaries cleanly without collapsing cue durations
        let intervals = [SpeechInterval(start: 4.70, end: 6.10), SpeechInterval(start: 10.20, end: 12.50)]
        let vadAligned = HybridSubtitleAligner.dpVADAlignChunk(
            [
                SubtitleLine(start: 104.2, end: 106.0, originalText: "ねぇ", translatedText: "呐"),
                SubtitleLine(start: 110.0, end: 112.2, originalText: "聞いて", translatedText: "听我说")
            ],
            vadIntervals: intervals,
            chunkOffset: 100.0
        )
        #expect(abs(vadAligned[0].start - 104.70) < 0.01)
        #expect(abs(vadAligned[0].end - 106.10) < 0.01)
        #expect(abs(vadAligned[1].start - 110.20) < 0.01)
        #expect(abs(vadAligned[1].end - 112.50) < 0.01)

        // 3. HybridSubtitleAligner: phonetic alignment + dense-cluster outlier rejection + whisper VAD fallback
        let wordTokens = [
            WordLevelSpeechToken(start: 1.00, end: 1.35, text: "ほら", romaji: "hora", hiragana: "ほら", confidence: 0.9),
            // Stray prefix token 12s earlier should be ignored by dense cluster filtering; real match at 14.2-15.4
            WordLevelSpeechToken(start: 2.00, end: 2.20, text: "し", romaji: "shi", hiragana: "し", confidence: 0.8),
            WordLevelSpeechToken(start: 14.20, end: 14.65, text: "しっかり", romaji: "shikkari", hiragana: "しっかり", confidence: 0.9),
            WordLevelSpeechToken(start: 14.70, end: 15.40, text: "聞いて", romaji: "kiite", hiragana: "きいて", confidence: 0.9)
        ]
        let fullVAD = [
            SpeechInterval(start: 1.00, end: 1.40),
            SpeechInterval(start: 6.80, end: 8.20), // Soft whisper missed by Apple ASR
            SpeechInterval(start: 14.15, end: 15.50)
        ]
        let cloudCues = [
            SubtitleLine(start: 1.50, end: 2.10, originalText: "ほら", translatedText: "来"),
            SubtitleLine(start: 7.40, end: 8.60, originalText: "（小声）すき", translatedText: "喜欢"),
            SubtitleLine(start: 13.40, end: 15.00, originalText: "しっかり聞いて", translatedText: "好好听着")
        ]
        let vadFallback = [
            SubtitleLine(start: 1.00, end: 1.40, originalText: "ほら", translatedText: "来"),
            SubtitleLine(start: 6.80, end: 8.20, originalText: "（小声）すき", translatedText: "喜欢"),
            SubtitleLine(start: 14.15, end: 15.50, originalText: "しっかり聞いて", translatedText: "好好听着")
        ]
        let hybrid = HybridSubtitleAligner.align(
            cues: cloudCues,
            vadFallbackCues: vadFallback,
            wordTokens: wordTokens,
            vadSegments: fullVAD,
            language: .japanese
        )
        #expect(hybrid.count == 3)
        #expect(abs(hybrid[0].start - 1.00) < 0.05)
        #expect(abs(hybrid[1].start - 6.80) < 0.05 && abs(hybrid[1].end - 8.20) < 0.05) // Whisper fell back to VAD
        #expect(abs(hybrid[2].start - 14.15) < 0.15 && abs(hybrid[2].end - 15.50) < 0.15) // Rejected 2.0s outlier

        // Empty word tokens gracefully degrade to VAD fallback
        let degraded = HybridSubtitleAligner.align(
            cues: cloudCues,
            vadFallbackCues: vadFallback,
            wordTokens: [],
            vadSegments: fullVAD,
            language: .japanese
        )
        #expect(abs(degraded[1].start - 6.80) < 0.01)

        // 4. Overlap deduplication prefers interior cue over truncated edge cue
        let boundary = 110.0
        let prev = [
            SubtitleLine(start: 103.0, end: 106.5, originalText: "最初のセリフ", translatedText: "第一句"),
            SubtitleLine(start: 109.5, end: 112.2, originalText: "それはち", translatedText: "那个就") // right at tail edge
        ]
        let incoming = [
            SubtitleLine(start: 109.4, end: 113.0, originalText: "それはちがうよ", translatedText: "才不是那样哦"),
            SubtitleLine(start: 113.2, end: 115.5, originalText: "次のセリフ", translatedText: "下一句")
        ]
        let merged = SubtitleCueSegmenter.deduplicateOverlap(
            previous: prev,
            incoming: incoming,
            boundaryTime: boundary,
            overlapSeconds: 5.0
        )
        #expect(merged.count == 3)
        #expect(merged.contains { $0.originalText == "それはちがうよ" })
        #expect(!merged.contains { $0.originalText == "それはち" })

        // 5. Non-overlapping monotonic normalization (does not cascade oversized end)
        let dummyChunk = EncodedAudioChunk(
            index: 0,
            totalCount: 1,
            startOffset: 100.0,
            duration: 20.0,
            overlapLeadSeconds: 0,
            m4aData: Data(),
            speechIntervals: []
        )
        let overlappingCues = [
            RawMultimodalCue(start: 1.0, end: 5.0, orig: "一句目", zh: "第一句"),
            RawMultimodalCue(start: 3.0, end: 7.0, orig: "二句目", zh: "第二句")
        ]
        let normalizedCues = OpenAICompatibleAudioWireAdapter.normalizeChunkCues(overlappingCues, chunk: dummyChunk)
        #expect(normalizedCues.count == 2)
        #expect(abs(normalizedCues[1].start - 103.0) < 0.01)
        #expect(normalizedCues[0].end <= normalizedCues[1].start + 0.001)

        // 6. Long cue splitting uses acoustic pause boundaries when available
        let longLine = SubtitleLine(
            start: 0.0,
            end: 9.0,
            originalText: "あんた最近毎日乳首オナニーばっかして、お射精あんましてなかったから。",
            translatedText: "你最近天天光顾着玩弄乳头自慰，都没怎么好好射精吧。"
        )
        let splitVAD = [
            SpeechInterval(start: 0.0, end: 5.4),
            SpeechInterval(start: 6.1, end: 9.0)
        ]
        let split = SubtitleCueSegmenter.splitLongCues(
            [longLine],
            maxCJKCharacters: 28,
            maxDuration: 6.5,
            vadSegments: splitVAD
        )
        #expect(split.count == 2)
        #expect(split[0].isBilingual && split[1].isBilingual)
        #expect(abs(split[0].end - 6.1) < 0.05)
        #expect(abs(split[0].end - split[1].start) < 0.01)
        #expect(split[0].start == 0.0 && split[1].end == 9.0)
    }

    @Test func openRouterMultimodalEnginePayloadCheckpointAndStrictRefusal() async throws {
        defer { AISubtitleHTTPStub.reset() }
        let root = try Self.makeTempDir("multimodal-engine")
        defer { try? FileManager.default.removeItem(at: root) }

        let dummyAudio = root.appendingPathComponent("work.wav")
        try Data([0x52, 0x49, 0x46, 0x46]).write(to: dummyAudio)

        let windows = [
            PlannedAudioWindow(index: 0, startOffset: 0, duration: 28, overlapLeadSeconds: 0, speechIntervals: [SpeechInterval(start: 4.5, end: 6.5)]),
            PlannedAudioWindow(index: 1, startOffset: 25.5, duration: 28, overlapLeadSeconds: 2.5, speechIntervals: [SpeechInterval(start: 5.5, end: 9.0)])
        ]
        let fullVAD = [
            SpeechInterval(start: 4.5, end: 6.5),
            SpeechInterval(start: 31.0, end: 34.5)
        ]

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AISubtitleHTTPStub.self]
        let session = URLSession(configuration: config)

        var requestedChunks: [String] = []
        let checkpoints = CheckpointRecorder()

        // Chunk 1 succeeds, Chunk 2 hits content_filter -> explicit error, checkpoint preserved
        AISubtitleHTTPStub.respond = { request in
            #expect(request.url?.path == "/api/v1/chat/completions")
            let bodyData = request.httpBody ?? Data()
            let json = try JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
            let reasoning = json?["reasoning"] as? [String: Any]
            #expect(reasoning?["effort"] as? String == "minimal")
            let messages = json?["messages"] as? [[String: Any]]
            let userParts = messages?[1]["content"] as? [[String: Any]]
            let userPrompt = userParts?[0]["text"] as? String ?? ""
            let inputAudio = userParts?[1]["input_audio"] as? [String: Any]
            #expect(inputAudio?["format"] as? String == "m4a")
            requestedChunks.append(userPrompt)

            if requestedChunks.count == 1 {
                #expect(userPrompt.contains("Source language hint: Japanese."))
                #expect(userPrompt.contains("Detected voice-activity regions"))
                #expect(userPrompt.contains("[4.50-6.50]"))
                let content = #"{"cues":[{"start":4.2,"end":6.4,"orig":"ねぇ、マゾ。","zh":"呐，小M。"}]}"#
                return (200, try Self.chatCompletionJSON(content: content, finishReason: "stop"))
            } else {
                #expect(userPrompt.contains("ねぇ、マゾ。"))
                #expect(userPrompt.contains("2.5 seconds overlap"))
                return (200, try Self.chatCompletionJSON(content: "", finishReason: "content_filter"))
            }
        }

        let engine = CloudMultimodalSubtitleEngine(
            session: session,
            endpointProvider: {
                try AIResolvedEndpoint(profile: .openRouterDefault, apiKey: "sk-or-test")
            },
            scanWindows: { _, _ in ScannedAudioPlan(windows: windows, totalDuration: 53.5, vadSegments: fullVAD) },
            encodeChunk: { _, window, total, _ in
                EncodedAudioChunk(
                    index: window.index,
                    totalCount: total,
                    startOffset: window.startOffset,
                    duration: window.duration,
                    overlapLeadSeconds: window.overlapLeadSeconds,
                    m4aData: Data([0x00, 0x01, 0x02]),
                    speechIntervals: window.speechIntervals
                )
            },
            extractWordTokens: { _, _ in
                throw AISubtitleError.speechUnavailableOnDevice
            }
        )

        let options = AIMultimodalSubtitleOptions(
            modelID: AIMultimodalAudioModelPreset.gemini38Flash.rawValue,
            style: .gentleASMR,
            temperature: 0.2,
            providerSort: .automatic
        )
        let context = AISubtitleWorkContext(workTitle: "テスト作品", trackTitle: "00_序章.wav")

        do {
            _ = try await engine.generateSubtitles(
                audioURL: dummyAudio,
                language: .japanese,
                translateToChinese: true,
                options: options,
                context: context,
                checkpoint: nil,
                onCheckpoint: { await checkpoints.append($0) },
                onProgress: { _ in }
            )
            Issue.record("Expected content_filter on chunk 2 to throw explicitly without fallback")
        } catch let refusal as SubtitleRefusal {
            #expect(refusal.index == 1)
        }

        let report = await DiagnosticLogService.shared.exportReport(
            appName: "Wisimi", version: "test", build: "test", activeProvider: "OpenRouter"
        )
        #expect(report.contains("blocked=finish_reason=content_filter"))

        let saved = await checkpoints.items
        #expect(saved.count == 1)
        #expect(saved[0].completedChunkCount == 1)
        #expect(abs(saved[0].accumulatedLines[0].start - 4.5) < 0.01) // Snapped to 4.5 speech onset

        // Now resume from saved checkpoint with switched model -> skips chunk 1 and finishes chunk 2
        requestedChunks.removeAll()
        AISubtitleHTTPStub.respond = { request in
            let bodyData = request.httpBody ?? Data()
            let json = try JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
            #expect(json?["model"] as? String == "google/gemini-4-hydrogen")
            let reasoning = json?["reasoning"] as? [String: Any]
            #expect(reasoning?["effort"] as? String == "low")
            let messages = json?["messages"] as? [[String: Any]]
            let userParts = messages?[1]["content"] as? [[String: Any]]
            let userPrompt = userParts?[0]["text"] as? String ?? ""
            requestedChunks.append(userPrompt)
            let content = #"{"cues":[{"start":5.5,"end":9.0,"orig":"続きだよ。","zh":"接下来哦。"}]}"#
            return (200, try Self.chatCompletionJSON(content: content, finishReason: "stop"))
        }

        let switchedOptions = AIMultimodalSubtitleOptions(modelID: AIMultimodalAudioModelPreset.gemini4Hydrogen.rawValue)
        let finalLines = try await engine.generateSubtitles(
            audioURL: dummyAudio,
            language: .japanese,
            translateToChinese: true,
            options: switchedOptions,
            context: context,
            checkpoint: saved[0],
            onCheckpoint: { await checkpoints.append($0) },
            onProgress: { _ in }
        )

        #expect(requestedChunks.count == 1) // Only chunk 2 was requested
        #expect(finalLines.count == 2)
        #expect(finalLines[0].originalText == "ねぇ、マゾ。")
        #expect(finalLines[1].originalText == "続きだよ。")
        #expect(abs(finalLines[1].start - 31.0) < 0.01)
    }

    @Test func openRouterMultimodalProtocolEdgeCases() throws {
        let reversedBraces = Data(#"{"choices":[{"finish_reason":"stop","message":{"content":"} {"}}]}"#.utf8)
        do {
            _ = try OpenAICompatibleAudioWireAdapter.parseResponse(
                data: reversedBraces,
                expectTranslation: false
            )
            Issue.record("Reversed braces should fail JSON decoding without crashing")
        } catch {
            let description = OpenAICompatibleAudioWireAdapter.describeParseError(error, chunkIndex: 1, totalChunks: 1)
            #expect(description == "模型返回 JSON 解析失败")
        }

        let blockedWithBoolCode = Data(#"{"choices":[{"finish_reason":"content_filter","error":{"code":true,"message":123},"message":{"content":""}}]}"#.utf8)
        do {
            _ = try OpenAICompatibleAudioWireAdapter.parseResponse(
                data: blockedWithBoolCode,
                expectTranslation: true
            )
            Issue.record("content_filter should throw blocked error even with non-string error fields")
        } catch {
            let description = OpenAICompatibleAudioWireAdapter.describeParseError(error, chunkIndex: 1, totalChunks: 1)
            #expect(description.contains("安全策略拦截"))
        }

        let nullPartContent = Data(#"{"choices":[{"finish_reason":"stop","message":{"content":[null]}}]}"#.utf8)
        do {
            _ = try OpenAICompatibleAudioWireAdapter.parseResponse(
                data: nullPartContent,
                expectTranslation: false
            )
            Issue.record("[null] content should report malformedResponse")
        } catch {
            let description = OpenAICompatibleAudioWireAdapter.describeParseError(error, chunkIndex: 1, totalChunks: 1)
            #expect(description == "模型返回内容为空或格式异常")
        }

        let nonStringErrorBody = Data(#"{"error":{"message":{"nested":1}}}"#.utf8)
        #expect(OpenAICompatibleAudioWireAdapter.extractAPIErrorMessage(from: nonStringErrorBody) == nil)
    }

    @Test func multimodalCatalogPreferencesAndStoreSinglePassDispatch() async throws {
        defer { AISubtitleHTTPStub.reset() }
        let root = try Self.makeTempDir("multimodal-dispatch")
        defer { try? FileManager.default.removeItem(at: root) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AISubtitleHTTPStub.self]
        let session = URLSession(configuration: config)
        AISubtitleHTTPStub.respond = { request in
            #expect(request.url?.path == "/api/v1/models")
            let json = """
            {"data":[
              {"id":"google/gemini-3.8-flash","name":"Gemini 3.8 Flash","context_length":1048576,"pricing":{"prompt":"0.000000825","completion":"0.000004125","audio":"0.000000825"},"architecture":{"input_modalities":["text","audio"],"output_modalities":["text"]}},
              {"id":"deepseek/deepseek-chat","name":"DeepSeek Chat","context_length":128000,"pricing":{"prompt":"0.00000027","completion":"0.0000011"},"architecture":{"input_modalities":["text"],"output_modalities":["text"]}}
            ]}
            """
            return (200, json)
        }
        let catalog = AIModelCatalogService(session: session, cacheDirectory: root.appendingPathComponent("catalog-dir"), ttl: 3600)
        let models = try await catalog.fetchModels()
        let audioModels = models.filter(\.supportsAudioInput)
        #expect(audioModels.count == 1)
        #expect(audioModels[0].id == "google/gemini-3.8-flash")
        #expect(audioModels[0].tokenPriceHint(includingAudio: true) == "每百万 Token · 文本输入 $0.825 · 音频输入 $0.825 · 输出 $4.125")

        // Preferences persistence for multimodal audio model
        let suite = "AISubtitleMultimodalPrefs-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = AISubtitlePreferences(defaults: defaults)
        #expect(!prefs.keepScreenAwake)
        prefs.keepScreenAwake = true
        #expect(AISubtitlePreferences(defaults: defaults).keepScreenAwake)
        #expect(prefs.defaultASREngine == .appleOffline)
        #expect(prefs.effectiveMultimodalModelID(for: .openRouter) == "google/gemini-3.8-flash")
        prefs.defaultASREngine = .cloudAI
        prefs.applySelectedMultimodalModelSlug("google/gemini-4-hydrogen")
        let restored = AISubtitlePreferences(defaults: defaults)
        #expect(restored.defaultASREngine == .cloudAI)
        #expect(restored.multimodalModelPreset == .gemini4Hydrogen)
        #expect(restored.effectiveMultimodalModelID(for: .openRouter) == "google/gemini-4-hydrogen")

        // AISubtitleStore dispatches .cloudAI jobs to multimodalEngine in single pass (zero calls to appleTranscriber/translator)
        let importInput = root.appendingPathComponent("input/作品", isDirectory: true)
        try FileManager.default.createDirectory(at: importInput, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: TestFixtures.silenceMP3URL, to: importInput.appendingPathComponent("01.mp3"))
        let libraryDir = root.appendingPathComponent("LocalWorks", isDirectory: true)
        let library = LocalWorkLibrary(directory: libraryDir, requiresSecurityScope: false)
        let imported = try await library.importWork(try await library.inspect(importInput))
        let track = try #require((try await library.loadWork(imported.id)).tracks.first)

        let appleStub = StubTranscriber(lines: [SubtitleLine(start: 0, end: 2, text: "apple")])
        let translatorStub = StubTranslator(resultHandler: { _ in
            Issue.record("Single-pass multimodal job must not invoke text translator")
            return TranslationBatchResult(lines: [], degradedCount: 0)
        })
        let multimodalStub = StubMultimodalEngine(lines: [
            SubtitleLine(start: 1, end: 3, originalText: "ねぇ、マゾ。", translatedText: "呐，小M。")
        ])
        let store = AISubtitleStore(
            storage: AISubtitleStorage(directory: libraryDir),
            transcriber: appleStub,
            multimodalEngine: multimodalStub,
            appleTranslator: translatorStub,
            cloudTranslator: translatorStub,
            queueURL: root.appendingPathComponent("queue.json"),
            library: library
        )
        store.enqueue(
            items: [AISubtitleRequestItem(localWorkID: imported.id, workTitle: imported.title, track: track, existingSubtitleURL: nil, mode: .transcribeAudio)],
            sourceLanguage: .japanese,
            translateToChinese: true,
            asrEngine: .cloudAI,
            multimodalOptions: AIMultimodalSubtitleOptions(modelID: "google/gemini-4-hydrogen"),
            translationEngine: .appleOffline
        )
        try await waitUntil { store.jobs.first?.status == .completed }
        #expect(await appleStub.callCount == 0)
        #expect(await multimodalStub.callCount == 1)
        #expect(await multimodalStub.lastModelID == "google/gemini-4-hydrogen")
        #expect(await multimodalStub.lastWorkTitle == imported.title)
        let siblingURL = library.contentDirectory(for: imported.id).appendingPathComponent("01.ai.zh.vtt")
        let loaded = try await AISubtitleStorage(directory: libraryDir).loadSubtitles(at: siblingURL)
        #expect(loaded?.first?.translatedText == "呐，小M。")

        try await store.deleteSubtitle(localWorkID: imported.id, track: track)
        #expect(!FileManager.default.fileExists(atPath: siblingURL.path))
        let afterDelete = try await library.loadWork(imported.id)
        #expect(!afterDelete.tracks.contains { $0.title == "01.ai.zh.vtt" })

        // Verify retryFailed preserves progress on openRouter job and refreshes options from preferences
        let failedJob = AISubtitleJob(
            id: UUID(),
            localWorkID: imported.id,
            workTitle: imported.title,
            trackID: track.id,
            trackKey: AISubtitleKey.trackKey(for: track),
            trackTitle: track.title,
            audioURLString: try #require(track.playbackURL?.absoluteString),
            existingSubtitleURLString: nil,
            duration: 180,
            mode: .transcribeAudio,
            sourceLanguage: .japanese,
            translateToChinese: true,
            asrEngine: .cloudAI,
            multimodalOptions: AIMultimodalSubtitleOptions(modelID: "google/gemini-3.8-flash"),
            translationEngine: .appleOffline,
            status: .failed,
            progress: 0.52,
            errorMessage: "failed",
            degradedCueCount: 0,
            hasIntermediateTranscript: false,
            createdAt: Date()
        )
        let retryQueueURL = root.appendingPathComponent("retry-queue.json")
        try JSONEncoder().encode([failedJob]).write(to: retryQueueURL, options: .atomic)
        let retryPrefs = AISubtitlePreferences(defaults: defaults)
        retryPrefs.applySelectedMultimodalModelSlug("google/gemini-4-hydrogen")
        let retryStore = AISubtitleStore(
            storage: AISubtitleStorage(directory: libraryDir),
            transcriber: appleStub,
            multimodalEngine: multimodalStub,
            appleTranslator: translatorStub,
            cloudTranslator: translatorStub,
            queueURL: retryQueueURL,
            library: library,
            preferences: retryPrefs,
            activeProviderIDProvider: { .openRouter }
        )
        #expect(retryStore.jobs.first?.progress == 0.52)
        retryStore.retryFailed(localWorkID: imported.id)
        try await waitUntil { retryStore.jobs.first?.status == .completed }
        #expect(retryStore.jobs.first?.multimodalOptions.modelID == "google/gemini-4-hydrogen")
        #expect(retryStore.jobs.first?.stageDetail == nil)
    }

    @Test func subtitleDisplayModeCyclesAndJobStatusLineShowsStageDetail() {
        #expect(SubtitleDisplayMode.bilingual.next == .chineseOnly)
        #expect(SubtitleDisplayMode.chineseOnly.next == .originalOnly)
        #expect(SubtitleDisplayMode.originalOnly.next == .bilingual)
        #expect(SubtitleDisplayMode.bilingual.shortLabel == "双语")
        #expect(SubtitleDisplayMode.chineseOnly.shortLabel == "中文")
        #expect(SubtitleDisplayMode.originalOnly.shortLabel == "原文")

        var job = AISubtitleJob(
            id: UUID(),
            localWorkID: UUID(),
            trackID: "t1",
            trackKey: "k1",
            trackTitle: "01.wav",
            audioURLString: "file:///tmp/01.wav",
            existingSubtitleURLString: nil,
            duration: 120,
            mode: .transcribeAudio,
            sourceLanguage: .japanese,
            translateToChinese: true,
            asrEngine: .cloudAI,
            translationEngine: .appleOffline,
            status: .translating,
            progress: 0.45,
            stageDetail: "第 2/4 片 · 已出 31 条",
            errorMessage: nil,
            degradedCueCount: 0,
            hasIntermediateTranscript: false,
            createdAt: Date()
        )
        #expect(job.statusLine == "翻译中 45%")
        #expect(job.activeStageDetail == "第 2/4 片 · 已出 31 条")
        job.stageDetail = nil
        #expect(job.statusLine == "翻译中 45%")
        #expect(job.activeStageDetail == nil)
        job.stageDetail = "第 2/4 片 · 已出 31 条"
        job.status = .transcribing
        #expect(job.statusLine == "听译中 45%")
        #expect(job.activeStageDetail == "第 2/4 片 · 已出 31 条")
        for inactiveStatus in [AISubtitleJobStatus.queued, .paused, .failed, .completed] {
            job.status = inactiveStatus
            #expect(job.activeStageDetail == nil)
        }
    }

    @Test func openRouterTranslationCheckpointResumesRemainingBatch() async throws {
        defer { AISubtitleHTTPStub.reset() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AISubtitleHTTPStub.self]
        let session = URLSession(configuration: config)
        let engine = CloudTranslationEngine(session: session) {
            try AIResolvedEndpoint(profile: .openRouterDefault, apiKey: "sk-or-test")
        }

        let lines = (0..<30).map { i in
            SubtitleLine(start: Double(i), end: Double(i) + 0.8, text: "line-\(i)")
        }

        var requestBatchSizes: [Int] = []
        AISubtitleHTTPStub.respond = { request in
            let data = request.httpBody ?? Data()
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let messages = json?["messages"] as? [[String: Any]]
            let userContent = messages?.last?["content"] as? String ?? "{}"
            let payload = try JSONSerialization.jsonObject(with: Data(userContent.utf8)) as? [String: Any]
            let items = payload?["items"] as? [[String: Any]] ?? []
            requestBatchSizes.append(items.count)

            if requestBatchSizes.count == 1 {
                let translated = items.indices.map { idx in ["i": idx, "t": "译文-\(idx)"] }
                let content = String(bytes: try JSONSerialization.data(withJSONObject: translated), encoding: .utf8) ?? ""
                return (200, try Self.chatCompletionJSON(content: content, finishReason: "stop"))
            }
            return (429, #"{"error":{"message":"rate limited"}}"#)
        }

        let recorded = TranslationCheckpointRecorder()
        do {
            _ = try await engine.translate(
                lines,
                sourceLanguage: .japanese,
                options: .default,
                checkpoint: nil,
                onCheckpoint: { await recorded.append($0) },
                onProgress: { _ in }
            )
            Issue.record("Expected batch 2 HTTP 429 error")
        } catch let error as AISubtitleError {
            #expect(error == .cloudRateLimited)
        }

        let savedCheckpoints = await recorded.items
        #expect(savedCheckpoints.count == 1)
        #expect(savedCheckpoints[0].completedCount == 25)
        #expect(savedCheckpoints[0].totalCount == 30)
        #expect(requestBatchSizes == [25, 5])

        requestBatchSizes.removeAll()
        AISubtitleHTTPStub.respond = { request in
            let data = request.httpBody ?? Data()
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let messages = json?["messages"] as? [[String: Any]]
            let userContent = messages?.last?["content"] as? String ?? "{}"
            let payload = try JSONSerialization.jsonObject(with: Data(userContent.utf8)) as? [String: Any]
            let items = payload?["items"] as? [[String: Any]] ?? []
            requestBatchSizes.append(items.count)
            let translated = items.indices.map { idx in ["i": idx, "t": "续译-\(idx)"] }
            let content = String(bytes: try JSONSerialization.data(withJSONObject: translated), encoding: .utf8) ?? ""
            return (200, try Self.chatCompletionJSON(content: content, finishReason: "stop"))
        }

        let resumed = try await engine.translate(
            lines,
            sourceLanguage: .japanese,
            options: .default,
            checkpoint: savedCheckpoints[0],
            onCheckpoint: { await recorded.append($0) },
            onProgress: { _ in }
        )
        #expect(requestBatchSizes == [5])
        #expect(resumed.lines.count == 30)
        #expect(resumed.lines[0].translatedText == "译文-0")
        #expect(resumed.lines[29].translatedText == "续译-4")
    }

    @Test func backgroundSystemSuspensionAutoResumesWhileUserPauseStaysPaused() async throws {
        let root = try Self.makeTempDir("bg-resume")
        defer { try? FileManager.default.removeItem(at: root) }

        let importInput = root.appendingPathComponent("input/作品", isDirectory: true)
        try FileManager.default.createDirectory(at: importInput, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: TestFixtures.silenceMP3URL, to: importInput.appendingPathComponent("01.mp3"))
        try FileManager.default.copyItem(at: TestFixtures.silenceMP3URL, to: importInput.appendingPathComponent("02.mp3"))

        let libraryDir = root.appendingPathComponent("LocalWorks", isDirectory: true)
        let library = LocalWorkLibrary(directory: libraryDir, requiresSecurityScope: false)
        let imported = try await library.importWork(try await library.inspect(importInput))
        let tracks = try await library.loadWork(imported.id).tracks
        let track1 = try #require(tracks.first)
        let track2 = try #require(tracks.last)

        let bgStub = StubBackgroundExecutor()
        var startedTrack1 = false
        let gatedTranscriber = GatedStubTranscriber(
            lines: [SubtitleLine(start: 0, end: 2, text: "おはよう")],
            onStarted: { startedTrack1 = true }
        )
        let translator = StubTranslator(resultHandler: { lines in
            let out = lines.map {
                SubtitleLine(id: $0.id, start: $0.start, end: $0.end, originalText: $0.originalText, translatedText: "早上好")
            }
            return TranslationBatchResult(lines: out, degradedCount: 0)
        })

        let queueURL = root.appendingPathComponent("bg-queue.json")
        let store = AISubtitleStore(
            storage: AISubtitleStorage(directory: libraryDir),
            transcriber: gatedTranscriber,
            appleTranslator: translator,
            cloudTranslator: translator,
            backgroundExecutor: bgStub,
            queueURL: queueURL,
            library: library,
            networkReadinessProvider: { true }
        )

        store.enqueue(
            items: [
                AISubtitleRequestItem(localWorkID: imported.id, workTitle: imported.title, track: track1, existingSubtitleURL: nil, mode: .transcribeAudio),
                AISubtitleRequestItem(localWorkID: imported.id, workTitle: imported.title, track: track2, existingSubtitleURL: nil, mode: .transcribeAudio)
            ],
            sourceLanguage: .japanese,
            translateToChinese: true,
            translationEngine: .appleOffline
        )
        #expect(bgStub.preparePermissionCount == 1)

        try await waitUntil { startedTrack1 && store.jobs.first(where: { $0.trackID == track1.id })?.status == .transcribing }

        // User explicitly pauses track2 while track1 is active
        let job2ID = try #require(store.jobs.first(where: { $0.trackID == track2.id })?.id)
        store.pause(jobID: job2ID)
        #expect(store.jobs.first(where: { $0.id == job2ID })?.pauseReason == .userInitiated)

        // Simulate OS expiring background window while track1 is running
        bgStub.simulateExpiration()
        let job1ID = try #require(store.jobs.first(where: { $0.trackID == track1.id })?.id)
        let suspendedJob1 = try #require(store.jobs.first(where: { $0.id == job1ID }))
        #expect(suspendedJob1.status == .paused)
        #expect(suspendedJob1.pauseReason == .systemSuspended)
        #expect(suspendedJob1.statusLine == "切回前台后继续")
        #expect(store.summary(forLocalWork: imported.id).systemSuspendedCount == 1)

        // Returning to foreground auto-resumes track1 (systemSuspended) while keeping track2 (userInitiated) paused
        await gatedTranscriber.releaseGate()
        store.handleAppDidBecomeActive()
        try await waitUntil {
            store.jobs.first(where: { $0.id == job1ID })?.status == .completed && store.processingTask == nil
        }

        let finalJob2 = try #require(store.jobs.first(where: { $0.id == job2ID }))
        #expect(finalJob2.status == .paused)
        #expect(finalJob2.pauseReason == .userInitiated)
        #expect(bgStub.endRunSuccessHistory.contains(true))
        #expect(bgStub.completedNotifications.count == 1)

        // Background transient network error suspends instead of failing, and waits for readiness on resume
        let failingCloudEngine = FailingMultimodalStub(error: AISubtitleError.transientNetworkInterrupted("socket reset"))
        let readinessGates = OSAllocatedUnfairLock(initialState: [CheckedContinuation<Bool, Never>]())
        let cloudStore = AISubtitleStore(
            storage: AISubtitleStorage(directory: libraryDir),
            transcriber: StubTranscriber(lines: []),
            multimodalEngine: failingCloudEngine,
            appleTranslator: translator,
            cloudTranslator: translator,
            backgroundExecutor: bgStub,
            queueURL: root.appendingPathComponent("cloud-bg-queue.json"),
            library: library,
            isAppBackgroundedProvider: { true },
            networkReadinessProvider: {
                await withCheckedContinuation { cont in
                    readinessGates.withLock { $0.append(cont) }
                }
            }
        )
        cloudStore.enqueue(
            items: [AISubtitleRequestItem(localWorkID: imported.id, workTitle: imported.title, track: track1, existingSubtitleURL: nil, mode: .transcribeAudio)],
            sourceLanguage: .japanese,
            translateToChinese: true,
            asrEngine: .cloudAI,
            translationEngine: .cloudAI
        )
        try await waitUntil { cloudStore.jobs.first?.status == .paused && cloudStore.jobs.first?.pauseReason == .systemSuspended }
        #expect(cloudStore.jobs.first?.errorMessage == nil)
        #expect(bgStub.lastShouldSuspendOnExpire)

        // Foreground return waits for network readiness gate before resuming
        cloudStore.handleAppDidBecomeActive()
        try await waitUntil { readinessGates.withLock { !$0.isEmpty } }
        #expect(cloudStore.jobs.first?.status == .paused)
        await failingCloudEngine.switchToSuccess([SubtitleLine(start: 0, end: 2, originalText: "おかえり", translatedText: "欢迎回来")])
        readinessGates.withLock { $0.removeFirst() }.resume(returning: true)
        try await waitUntil { cloudStore.jobs.first?.status == .completed && cloudStore.processingTask == nil }
        #expect(bgStub.completedNotifications.count == 2)

        // Playback stopping while active triggers grace window hook
        store.handlePlaybackStateChanged(wantsPlayback: false)
        #expect(bgStub.graceWindowRequestCount == 1)
    }

    @Test
    func backgroundAIRequestTransportCachingCleanupAndRelaunch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wisimi-bg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let key1 = BackgroundAIRequestTransport.scopedTaskKey(prefix: "tr-openRouter-1-0", identifier: "trackA|model1")
        let key2 = BackgroundAIRequestTransport.scopedTaskKey(prefix: "tr-openRouter-1-0", identifier: "trackB|model1")
        #expect(key1 != key2)
        #expect(key1 == BackgroundAIRequestTransport.scopedTaskKey(prefix: "tr-openRouter-1-0", identifier: "trackA|model1"))

        let transport = BackgroundAIRequestTransport(cacheDirectory: root)
        let attempt = UUID()
        let orphanReq = root.appendingPathComponent("\(key1).\(attempt).req.json")
        let other = root.appendingPathComponent("\(key1).\(UUID()).req.json")
        try Data().write(to: other)
        try Data("{}".utf8).write(to: orphanReq)

        let url = URL(string: "https://openrouter.ai/api/v1/chat/completions")!
        let http200 = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!

        transport.appendReceivedData(Data(try Self.chatCompletionJSON(content: #"[{"i":0,"t":"你好"}]"#, finishReason: "stop").utf8), forTaskID: 42)
        transport.handleCompletedTask(taskID: 42, taskDescription: "\(key1):\(attempt)", response: http200, error: nil)

        #expect(!FileManager.default.fileExists(atPath: orphanReq.path))

        let request = URLRequest(url: url)
        let rejected = try #require(HTTPURLResponse(url: url, statusCode: 402, httpVersion: nil, headerFields: nil))
        transport.handleCompletedTask(taskID: 43, taskDescription: "\(key2):\(UUID())", response: rejected, error: nil)
        let jobID = UUID()
        let second = key2 + "-prefetched"
        transport.handleCompletedTask(taskID: 44, taskDescription: "\(second):\(UUID())", response: rejected, error: nil)
        for attempt in 1...2 {
            let restored = BackgroundAIRequestTransport(cacheDirectory: root, configuration: .ephemeral)
            defer { restored.getOrCreateSession().invalidateAndCancel() }
            let (_, delivered) = try await BackgroundAIRequestTransport.$jobID.withValue(jobID) {
                try await restored.send(request, taskKey: key2)
            }
            #expect((delivered as? HTTPURLResponse)?.statusCode == 402)
            if attempt == 2 {
                _ = try await restored.send(request, taskKey: second)
                restored.acknowledgeDelivery(for: key2)
                let pending = try FileManager.default.contentsOfDirectory(atPath: root.path)
                #expect(pending.contains("\(second).pending.json"))
                #expect(!pending.contains("\(key2).pending.json"))
                restored.acknowledgeDelivery(for: second)
            }
        }
        let (cachedData, cachedResponse) = try await transport.send(request, taskKey: key1)
        #expect((cachedResponse as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(bytes: cachedData, encoding: .utf8)?.contains("choices") == true)

        await transport.clearCachedResponse(for: key1)
        let respFiles = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        #expect(respFiles == [other])

        var completionInvoked = false
        transport.attachBackgroundCompletion {
            completionInvoked = true
        }
        let stubSession = URLSession(configuration: .ephemeral)
        transport.urlSessionDidFinishEvents(forBackgroundURLSession: stubSession)
        try await waitUntil { completionInvoked }
    }

    private static func chatCompletionJSON(content: String, finishReason: String) throws -> String {
        let obj: [String: Any] = [
            "choices": [
                [
                    "finish_reason": finishReason,
                    "message": ["content": content]
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: obj)
        return String(bytes: data, encoding: .utf8) ?? ""
    }

    @Test func multimodalProtocolPromptParsingAndNormalization() throws {
        let chunk = EncodedAudioChunk(
            index: 1,
            totalCount: 3,
            startOffset: 10.0,
            duration: 20.0,
            overlapLeadSeconds: 2.5,
            m4aData: Data("m4a".utf8),
            speechIntervals: [SpeechInterval(start: 1.0, end: 4.5)]
        )
        var options = AIMultimodalSubtitleOptions.default
        options.providerSort = .price

        for language in AISubtitleLanguage.allCases {
            let prompt = OpenAICompatibleAudioWireAdapter.buildUserPrompt(
                chunk: chunk,
                language: language,
                translateToChinese: language != .chinese,
                style: .faithfulLearning,
                context: AISubtitleWorkContext(workTitle: "作品", trackTitle: "01.mp3"),
                previousCues: [
                    SubtitleLine(start: 0, end: 2, originalText: "prev-only", translatedText: nil),
                    SubtitleLine(start: 2, end: 4, originalText: "prev-orig", translatedText: "prev-zh")
                ]
            )
            #expect(prompt.contains("[1.00-4.50]"))
            #expect(prompt.contains("prev-orig -> prev-zh"))
            #expect(prompt.contains("2.5 seconds overlap"))
            #expect(prompt.contains(#""zh""#) == (language != .chinese))
            #expect(prompt.contains(AITranslationStylePreset.faithfulLearning.promptInstruction) == (language != .chinese))
        }

        let openRouterEndpoint = try AIResolvedEndpoint(profile: .openRouterDefault, apiKey: "sk-or-test")
        let request = try OpenAICompatibleAudioWireAdapter.makeRequest(
            chunk: chunk,
            language: .english,
            translateToChinese: false,
            options: options,
            context: AISubtitleWorkContext(workTitle: "Work", trackTitle: "Track"),
            previousCues: [],
            endpoint: openRouterEndpoint
        )
        let body = try #require(request.httpBody)
        let payload = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect((payload["provider"] as? [String: Any])?["sort"] as? String == "price")
        #expect((payload["reasoning"] as? [String: Any])?["effort"] as? String == "minimal")

        let customProfile = try AIProviderProfile.customOpenAI(baseURLString: "https://relay.example.com/v1")
        let customEndpoint = try AIResolvedEndpoint(profile: customProfile, apiKey: "sk-relay")
        let customRequest = try OpenAICompatibleAudioWireAdapter.makeRequest(
            chunk: chunk,
            language: .english,
            translateToChinese: false,
            options: options,
            context: AISubtitleWorkContext(workTitle: "Work", trackTitle: "Track"),
            previousCues: [],
            endpoint: customEndpoint
        )
        #expect(customRequest.url?.absoluteString == "https://relay.example.com/v1/chat/completions")
        #expect(customRequest.value(forHTTPHeaderField: "Authorization") == "Bearer sk-relay")
        let customPayload = try #require(customRequest.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        #expect(customPayload["provider"] == nil)
        #expect(customPayload["reasoning"] == nil)

        // Empty choices -> malformedResponse
        do {
            _ = try OpenAICompatibleAudioWireAdapter.parseResponse(
                data: Data(#"{"choices":[]}"#.utf8),
                expectTranslation: true
            )
            Issue.record("Expected malformedResponse")
        } catch {
            #expect(OpenAICompatibleAudioWireAdapter.describeParseError(error, chunkIndex: 0, totalChunks: 1).contains("为空"))
        }

        // Content filter with native reason, provider, and numeric error code
        let blockedJSON = """
        {
          "provider": "Google",
          "choices": [
            {
              "finish_reason": "content_filter",
              "native_finish_reason": "SAFETY",
              "error": {"code": 429, "message": "blocked"},
              "message": {"content": ""}
            }
          ]
        }
        """
        do {
            _ = try OpenAICompatibleAudioWireAdapter.parseResponse(
                data: Data(blockedJSON.utf8),
                expectTranslation: true
            )
            Issue.record("Expected blocked error")
        } catch {
            let description = OpenAICompatibleAudioWireAdapter.describeParseError(error, chunkIndex: 0, totalChunks: 1)
            #expect(description.contains("SAFETY") && description.contains("Google") && description.contains("429"))
        }

        // Empty content string -> malformedResponse
        do {
            _ = try OpenAICompatibleAudioWireAdapter.parseResponse(
                data: Data(#"{"choices":[{"finish_reason":"stop","message":{"content":"   "}}]}"#.utf8),
                expectTranslation: false
            )
            Issue.record("Expected malformedResponse for empty content")
        } catch {}

        // Markdown fenced JSON + multipart message content array
        let fencedJSON = """
        {
          "choices": [
            {
              "finish_reason": "stop",
              "message": {
                "content": [
                  {"text": "```json\\n"},
                  {"text": "{\\"cues\\":[{\\"start\\":-1,\\"end\\":6,\\"orig\\":\\"  hello  \\",\\"zh\\":\\"  你好  \\"},{\\"start\\":5.0,\\"end\\":8.0,\\"orig\\":\\"second\\",\\"zh\\":\\"第二\\"},{\\"start\\":8.1,\\"end\\":9.0,\\"orig\\":\\"   \\",\\"zh\\":\\"\\"}]}\\n"},
                  {"text": "```"}
                ]
              }
            }
          ]
        }
        """
        let parsed = try OpenAICompatibleAudioWireAdapter.parseResponse(
            data: Data(fencedJSON.utf8),
            expectTranslation: true
        )
        #expect(parsed.count == 2)

        let normalized = OpenAICompatibleAudioWireAdapter.normalizeChunkCues(parsed, chunk: chunk)
        #expect(normalized.count == 2)
        #expect(normalized[0].start == 10.0)
        #expect(normalized[0].end <= normalized[1].start)
        #expect(normalized[0].translatedText == "你好")

        // Bilingual refusal in zh cue triggers blocked error
        let zhRefusalJSON = try Self.chatCompletionJSON(
            content: #"{"cues":[{"start":0,"end":2,"orig":"ok","zh":"抱歉，我无法完成此请求"}]}"#,
            finishReason: "stop"
        )
        do {
            _ = try OpenAICompatibleAudioWireAdapter.parseResponse(
                data: Data(zhRefusalJSON.utf8),
                expectTranslation: true
            )
            Issue.record("Expected blocked error on zh refusal")
        } catch {
            #expect(OpenAICompatibleAudioWireAdapter.describeParseError(error, chunkIndex: 0, totalChunks: 1).contains("拒答"))
        }

        // extractAPIErrorMessage + generic JSON decode error description
        #expect(OpenAICompatibleAudioWireAdapter.extractAPIErrorMessage(from: Data(#"{"error":{"message":"Quota exceeded"}}"#.utf8)) == "Quota exceeded")
        #expect(OpenAICompatibleAudioWireAdapter.extractAPIErrorMessage(from: Data(#"{"error":{"message":""}}"#.utf8)) == nil)
        #expect(OpenAICompatibleAudioWireAdapter.extractAPIErrorMessage(from: Data("{".utf8)) == nil)
        #expect(OpenAICompatibleAudioWireAdapter.describeParseError(URLError(.cannotDecodeContentData), chunkIndex: 0, totalChunks: 1).contains("JSON"))
    }

    @Test func multimodalWireAdapterValidatesTranslationAndOriginalRefusal() throws {
        let missingZhJSON = try Self.chatCompletionJSON(
            content: #"{"cues":[{"start":0,"end":2,"orig":"hello"}]}"#,
            finishReason: "stop"
        )
        #expect(throws: Error.self) {
            _ = try OpenAICompatibleAudioWireAdapter.parseResponse(
                data: Data(missingZhJSON.utf8),
                expectTranslation: true
            )
        }

        let blankZhJSON = try Self.chatCompletionJSON(
            content: #"{"cues":[{"start":0,"end":2,"orig":"hello","zh":"   "}]}"#,
            finishReason: "stop"
        )
        #expect(throws: Error.self) {
            _ = try OpenAICompatibleAudioWireAdapter.parseResponse(
                data: Data(blankZhJSON.utf8),
                expectTranslation: true
            )
        }

        let origRefusalJSON = try Self.chatCompletionJSON(
            content: #"{"cues":[{"start":0,"end":2,"orig":"抱歉，我无法完成此请求"}]}"#,
            finishReason: "stop"
        )
        do {
            _ = try OpenAICompatibleAudioWireAdapter.parseResponse(
                data: Data(origRefusalJSON.utf8),
                expectTranslation: false
            )
            Issue.record("Expected blocked error on orig refusal when expectTranslation is false")
        } catch MultimodalParseFailure.blocked {}
    }

    @Test func clearCachedResponseRemovesPendingErrorAndDuplicateCancelMarksCancelled() async throws {
        let root = try Self.makeTempDir("pending-clear")
        defer { try? FileManager.default.removeItem(at: root) }
        let stubConfig = URLSessionConfiguration.ephemeral
        stubConfig.protocolClasses = [AISubtitleHTTPStub.self]
        AISubtitleHTTPStub.respond = { _ in (200, #"{"ok":true}"#) }
        defer { AISubtitleHTTPStub.reset() }
        let transport = BackgroundAIRequestTransport(cacheDirectory: root, configuration: stubConfig)
        defer { transport.getOrCreateSession().invalidateAndCancel() }

        let key = "mm-openRouter-zh-err"
        let url = URL(string: "https://openrouter.ai/api/v1/chat/completions")!
        let serverError = try #require(HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil))
        transport.handleCompletedTask(taskID: 901, taskDescription: "\(key):\(UUID())", response: serverError, error: nil)

        let pendingFile = root.appendingPathComponent("\(key).pending.json")
        #expect(FileManager.default.fileExists(atPath: pendingFile.path))

        await transport.clearCachedResponse(for: key)
        #expect(!FileManager.default.fileExists(atPath: pendingFile.path))

        let dupKey = "tr-openRouter-1-dup"
        let dupSession = transport.getOrCreateSession()
        let dupTask = dupSession.dataTask(with: URLRequest(url: url))
        dupTask.taskDescription = "\(dupKey):\(UUID())"
        transport.urlSession(
            dupSession,
            task: dupTask,
            didSendBodyData: 200,
            totalBytesSent: 200,
            totalBytesExpectedToSend: 100
        )
        transport.handleCompletedTask(
            taskID: dupTask.taskIdentifier,
            taskDescription: dupTask.taskDescription,
            response: nil,
            error: URLError(.cancelled)
        )
        let afterDupCancel = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(!afterDupCancel.contains("\(dupKey).pending.json"))

        let retried = try await transport.send(URLRequest(url: url), taskKey: dupKey)
        #expect((retried.1 as? HTTPURLResponse)?.statusCode == 200)
    }

    @Test func aiProviderAccountStoreIgnoresStaleVerificationAfterSwitch() async throws {
        defer { AISubtitleHTTPStub.reset() }
        let root = try Self.makeTempDir("stale-verify")
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("provider-config.json")
        let keychain = InMemoryKeychain()
        let credentialStore = AICredentialStore(
            service: "wisimi.stale-verify.\(UUID().uuidString)",
            operations: keychain.operations
        )
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AISubtitleHTTPStub.self]
        let account = AIProviderAccountStore(
            credentialStore: credentialStore,
            session: URLSession(configuration: config),
            configURL: configURL
        )

        let pending = OSAllocatedUnfairLock<[(@Sendable () -> Void)]>(initialState: [])
        AISubtitleHTTPStub.holdResponse = { send in pending.withLock { $0.append(send) } }
        AISubtitleHTTPStub.respond = { _ in (200, #"{"data":[{"id":"gpt-4o"}]}"#) }
        account.selectProvider(.customOpenAI)
        let staleTask = Task {
            await account.verifyAndSave(
                providerID: .customOpenAI,
                baseURLString: "https://example.invalid/v1",
                candidateToken: "sk-stale-custom"
            )
        }
        try await waitUntil { pending.withLock { $0.count == 1 } }
        account.selectProvider(.openRouter)
        pending.withLock { $0.removeFirst() }()
        #expect(await staleTask.value == false)

        #expect(account.activeProviderID == .openRouter)
        #expect(account.customBaseURLString.isEmpty)
        #expect(try account.token(for: .customOpenAI) == nil)
        #expect(account.validationState == .idle)

        try credentialStore.save("old", for: .openRouter)
        AISubtitleHTTPStub.respond = { request in
            let isNew = request.value(forHTTPHeaderField: "Authorization") == "Bearer new"
            return (200, isNew ? #"{"data":{"limit_remaining":90}}"# : #"{"data":{"limit_remaining":10}}"#)
        }
        let verify = Task { await account.verifyAndSave(candidateToken: "new") }
        try await waitUntil { pending.withLock { $0.count == 1 } }
        let refresh = Task { await account.refreshKeyInfoIfConfigured() }
        try await waitUntil { pending.withLock { $0.count == 2 } }
        pending.withLock { $0.removeFirst() }()
        #expect(await verify.value)
        pending.withLock { $0.removeFirst() }()
        await refresh.value
        #expect(account.keyInfo?.limitRemaining == 90)
        #expect(try account.token(for: .openRouter) == "new")

        AISubtitleHTTPStub.respond = { _ in throw URLError(.cancelled) }
        #expect(await account.verifyAndSave(candidateToken: "cancelled") == false)
        #expect(account.validationState == .idle)
        #expect(try account.token(for: .openRouter) == "new")
    }

    @Test func suspendActiveForSystemSkipsFlagWhenNoActiveJobPaused() throws {
        let root = try Self.makeTempDir("suspend-flag")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AISubtitleStore(
            storage: AISubtitleStorage(directory: root),
            queueURL: root.appendingPathComponent("queue.json"),
            isAppBackgroundedProvider: { true },
            networkReadinessProvider: { true }
        )
        store.processingTask = Task { try? await Task.sleep(for: .seconds(5)) }
        defer { store.processingTask?.cancel() }
        store.activeJobID = nil
        store.suspendActiveForSystem()
        #expect(!store.didSuspendCurrentRun)
    }

    @Test func cloudMultimodalEngineScopesTaskKeyPerEndpoint() async throws {
        let root = try Self.makeTempDir("scope-key")
        defer { try? FileManager.default.removeItem(at: root) }
        let dummyAudio = root.appendingPathComponent("track.wav")
        try Data([0x52, 0x49, 0x46, 0x46]).write(to: dummyAudio)

        let recorder = RecordingAIRequestTransport(
            responseJSON: try Self.chatCompletionJSON(
                content: #"{"cues":[{"start":0.2,"end":1.8,"orig":"おはよう","zh":"早安"}]}"#,
                finishReason: "stop"
            )
        )
        let customProfile = try AIProviderProfile.customOpenAI(baseURLString: "https://relay.example.com/v1")
        let endpoints: [AIResolvedEndpoint] = [
            try AIResolvedEndpoint(profile: .openRouterDefault, apiKey: "sk-or"),
            try AIResolvedEndpoint(profile: customProfile, apiKey: "sk-relay")
        ]
        let cursor = EndpointBox(endpoints: endpoints)

        let engine = CloudMultimodalSubtitleEngine(
            transport: recorder,
            endpointProvider: { await cursor.next() },
            scanWindows: { _, _ in
                ScannedAudioPlan(
                    windows: [PlannedAudioWindow(index: 0, startOffset: 0, duration: 10, overlapLeadSeconds: 0, speechIntervals: [])],
                    totalDuration: 10,
                    vadSegments: []
                )
            },
            encodeChunk: { _, window, total, _ in
                EncodedAudioChunk(
                    index: window.index,
                    totalCount: total,
                    startOffset: window.startOffset,
                    duration: window.duration,
                    overlapLeadSeconds: window.overlapLeadSeconds,
                    m4aData: Data([0x01, 0x02]),
                    speechIntervals: []
                )
            },
            extractWordTokens: { _, _ in [] },
            shouldExtractWordTokens: { false }
        )

        let opts = AIMultimodalSubtitleOptions(modelID: "gemini-2.5-flash")
        let ctx = AISubtitleWorkContext(workTitle: "W", trackTitle: "T")
        _ = try await engine.generateSubtitles(
            audioURL: dummyAudio,
            language: .japanese,
            translateToChinese: true,
            options: opts,
            context: ctx,
            checkpoint: nil,
            onCheckpoint: { _ in },
            onProgress: { _ in }
        )
        _ = try await engine.generateSubtitles(
            audioURL: dummyAudio,
            language: .japanese,
            translateToChinese: true,
            options: opts,
            context: ctx,
            checkpoint: nil,
            onCheckpoint: { _ in },
            onProgress: { _ in }
        )

        let recordedKeys = await recorder.taskKeys
        #expect(recordedKeys.count == 2)
        #expect(recordedKeys[0] != recordedKeys[1])
    }

}

private actor StubMultimodalEngine: MultimodalSubtitleProviding {
    private let lines: [SubtitleLine]
    private(set) var callCount = 0
    private(set) var lastModelID: String?
    private(set) var lastWorkTitle: String?

    init(lines: [SubtitleLine]) {
        self.lines = lines
    }

    func generateSubtitles(
        audioURL: URL,
        language: AISubtitleLanguage,
        translateToChinese: Bool,
        options: AIMultimodalSubtitleOptions,
        context: AISubtitleWorkContext,
        checkpoint: AISubtitleChunkCheckpoint?,
        skipNextChunk: Bool,
        onStageDetail: @escaping @MainActor @Sendable (String?) -> Void,
        onCheckpoint: @escaping @Sendable (AISubtitleChunkCheckpoint) async throws -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> [SubtitleLine] {
        callCount += 1
        lastModelID = options.modelID
        lastWorkTitle = context.workTitle
        onProgress(0.5)
        try await onCheckpoint(AISubtitleChunkCheckpoint(completedChunkCount: 1, totalChunkCount: 1, accumulatedLines: lines, translateToChinese: translateToChinese))
        onProgress(1.0)
        return lines
    }
}

private actor StubTranscriber: AudioTranscriptionProviding {
    private let lines: [SubtitleLine]
    private(set) var callCount = 0
    private(set) var lastModelID: String?

    init(lines: [SubtitleLine]) {
        self.lines = lines
    }

    func transcribe(
        audioURL: URL,
        language: AISubtitleLanguage,
        modelID: String?,
        checkpoint: AISubtitleChunkCheckpoint?,
        onCheckpoint: @escaping @Sendable (AISubtitleChunkCheckpoint) async throws -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> [SubtitleLine] {
        callCount += 1
        lastModelID = modelID
        onProgress(0.5)
        onProgress(1.0)
        return lines
    }
}

private actor GatedStubTranscriber: AudioTranscriptionProviding {
    private let lines: [SubtitleLine]
    private let onStarted: @MainActor @Sendable () -> Void
    private var released = false

    init(lines: [SubtitleLine], onStarted: @escaping @MainActor @Sendable () -> Void) {
        self.lines = lines
        self.onStarted = onStarted
    }

    func releaseGate() {
        released = true
    }

    func transcribe(
        audioURL: URL,
        language: AISubtitleLanguage,
        modelID: String?,
        checkpoint: AISubtitleChunkCheckpoint?,
        onCheckpoint: @escaping @Sendable (AISubtitleChunkCheckpoint) async throws -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> [SubtitleLine] {
        await onStarted()
        while !released {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(20))
        }
        onProgress(1.0)
        return lines
    }
}

nonisolated private struct StubTranslator: SubtitleTranslating {
    let resultHandler: @Sendable ([SubtitleLine]) throws -> TranslationBatchResult

    func translate(
        _ lines: [SubtitleLine],
        sourceLanguage: AISubtitleLanguage,
        options: AITranslationOptions,
        checkpoint: AITranslationCheckpoint?,
        skipNextUnit: Bool = false,
        onCheckpoint: @escaping @Sendable (AITranslationCheckpoint) async throws -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> TranslationBatchResult {
        onProgress(1.0)
        return try resultHandler(lines)
    }
}

@MainActor
private final class StubBackgroundExecutor: AISubtitleBackgroundExecuting {
    private(set) var preparePermissionCount = 0
    private(set) var beginRunCount = 0
    private(set) var graceWindowRequestCount = 0
    private(set) var endRunSuccessHistory: [Bool] = []
    private(set) var completedNotifications: [(workTitle: String, trackTitle: String, count: Int)] = []
    var hasContinuedTask = false
    private(set) var lastShouldSuspendOnExpire = true
    private var expireHandler: (@MainActor () -> Void)?

    func preparePermissionIfNeeded() {
        preparePermissionCount += 1
    }

    func beginRun(
        title: String,
        subtitle: String,
        isAudioPlaybackActive: @escaping @MainActor () -> Bool,
        shouldSuspendOnExpire: @escaping @MainActor () -> Bool,
        onExpire: @escaping @MainActor () -> Void
    ) {
        beginRunCount += 1
        lastShouldSuspendOnExpire = shouldSuspendOnExpire()
        expireHandler = onExpire
    }

    func ensureGraceWindowIfNeeded() {
        graceWindowRequestCount += 1
    }

    func updateProgress(fraction: Double, title: String, subtitle: String) {}

    func endRun(success: Bool) {
        endRunSuccessHistory.append(success)
        expireHandler = nil
    }

    func notifyCompletionIfBackgrounded(workTitle: String, trackTitle: String, completedCount: Int) async {
        completedNotifications.append((workTitle, trackTitle, completedCount))
    }

    func simulateExpiration() {
        let handler = expireHandler
        endRun(success: false)
        handler?()
    }
}

nonisolated private final class AISubtitleHTTPStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var holdResponse: ((@escaping @Sendable () -> Void) -> Void)?
    nonisolated(unsafe) static var respond: ((URLRequest) throws -> (Int, String))?

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let respond = Self.respond else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        var hydratedRequest = request
        if hydratedRequest.httpBody == nil, let stream = hydratedRequest.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var bodyData = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count > 0 {
                    bodyData.append(buffer, count: count)
                } else {
                    break
                }
            }
            hydratedRequest.httpBody = bodyData
        }
        do {
            let (status, body) = try respond(hydratedRequest)
            let response = HTTPURLResponse(url: hydratedRequest.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            if let hold = Self.holdResponse {
                hold { self.finish(response, body: body) }
            } else if request.url?.host == "example.invalid" {
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { self.finish(response, body: body) }
            } else {
                finish(response, body: body)
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    private func finish(_ response: URLResponse, body: String) {
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func reset() {
        holdResponse = nil
        respond = nil
    }
}

private actor CheckpointRecorder {
    var items: [AISubtitleChunkCheckpoint] = []

    func append(_ item: AISubtitleChunkCheckpoint) {
        items.append(item)
    }
}

private actor TranslationCheckpointRecorder {
    var items: [AITranslationCheckpoint] = []

    func append(_ item: AITranslationCheckpoint) {
        items.append(item)
    }
}

private actor FailingMultimodalStub: MultimodalSubtitleProviding {
    private var nextError: Error?
    private var successLines: [SubtitleLine] = []

    init(error: Error) {
        self.nextError = error
    }

    func switchToSuccess(_ lines: [SubtitleLine]) {
        nextError = nil
        successLines = lines
    }

    func generateSubtitles(
        audioURL: URL,
        language: AISubtitleLanguage,
        translateToChinese: Bool,
        options: AIMultimodalSubtitleOptions,
        context: AISubtitleWorkContext,
        checkpoint: AISubtitleChunkCheckpoint?,
        skipNextChunk: Bool,
        onStageDetail: @escaping @MainActor @Sendable (String?) -> Void,
        onCheckpoint: @escaping @Sendable (AISubtitleChunkCheckpoint) async throws -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> [SubtitleLine] {
        if let nextError {
            throw nextError
        }
        onProgress(1.0)
        return successLines
    }
}

private actor RecordingAIRequestTransport: AIRequestTransport {
    private let responseJSON: String
    private(set) var taskKeys: [String] = []

    init(responseJSON: String) {
        self.responseJSON = responseJSON
    }

    func send(_ request: URLRequest, taskKey: String) async throws -> (Data, URLResponse) {
        taskKeys.append(taskKey)
        let url = request.url ?? URL(fileURLWithPath: "/")
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        return (Data(responseJSON.utf8), response)
    }
}

private actor ContextCapturingMultimodalStub: MultimodalSubtitleProviding {
    private(set) var capturedContext: AISubtitleWorkContext?

    func generateSubtitles(
        audioURL: URL,
        language: AISubtitleLanguage,
        translateToChinese: Bool,
        options: AIMultimodalSubtitleOptions,
        context: AISubtitleWorkContext,
        checkpoint: AISubtitleChunkCheckpoint?,
        skipNextChunk: Bool,
        onStageDetail: @escaping @MainActor @Sendable (String?) -> Void,
        onCheckpoint: @escaping @Sendable (AISubtitleChunkCheckpoint) async throws -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> [SubtitleLine] {
        capturedContext = context
        onProgress(1.0)
        return [SubtitleLine(start: 0, end: 1, originalText: "テスト", translatedText: nil)]
    }
}

private actor EndpointBox {
    private let endpoints: [AIResolvedEndpoint]
    private var index = 0

    init(endpoints: [AIResolvedEndpoint]) {
        self.endpoints = endpoints
    }

    func next() -> AIResolvedEndpoint {
        let item = endpoints[min(index, endpoints.count - 1)]
        index += 1
        return item
    }
}

nonisolated private struct CancellingTransport: AIRequestTransport {
    let cache: BackgroundAIRequestTransport
    let status: Int
    let body: Data

    func send(_ request: URLRequest, taskKey: String) async throws -> (Data, URLResponse) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        cache.appendReceivedData(body, forTaskID: 1)
        cache.handleCompletedTask(taskID: 1, taskDescription: "\(taskKey):\(UUID())", response: response, error: nil)
        withUnsafeCurrentTask { $0?.cancel() }
        return (body, response)
    }

    func clearCachedResponse(for taskKey: String) async {
        await cache.clearCachedResponse(for: taskKey)
    }

    func acknowledgeDelivery(for key: String) {
        cache.acknowledgeDelivery(for: key)
    }
}
