import AVFoundation
import Foundation
import Testing
import WisimiCore
@testable import Wisimi

@Suite("Local Work Library and Downloads", .serialized)
@MainActor
struct LocalLibraryAndDownloadTests {
    private static func downloadSessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HTTPStub.self]
        return configuration
    }

    private static func configureDownloadHTTPStub() {
        HTTPStub.reset()
        HTTPStub.stream = { stub in
            guard let path = stub.request.url?.path, path == "/slow.mp3" || path == "/cancel.mp3" else {
                return false
            }
            let totalSize = 1_048_576
            let response = HTTPURLResponse(
                url: stub.request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: [
                    "Content-Type": "application/octet-stream",
                    "Content-Length": "\(totalSize)"
                ]
            )!
            stub.client?.urlProtocol(stub, didReceive: response, cacheStoragePolicy: .notAllowed)
            DispatchQueue.global(qos: .userInitiated).async {
                let chunk = Data(repeating: 0x78, count: 1024)
                for _ in 0..<(totalSize / 1024) {
                    if stub.isCancelled { return }
                    stub.client?.urlProtocol(stub, didLoad: chunk)
                    Thread.sleep(forTimeInterval: 0.002)
                }
                if !stub.isCancelled {
                    stub.client?.urlProtocolDidFinishLoading(stub)
                }
            }
            return true
        }
        HTTPStub.respondWithHeaders = { request in
            let path = request.url?.path ?? ""
            if path == "/missing.mp3" {
                return (404, [:], Data())
            }
            let contentType = path == "/html.mp3" ? "text/html" : "application/octet-stream"
            let data = Data(repeating: 0x78, count: 1024)
            return (200, ["Content-Type": contentType, "Content-Length": "\(data.count)"], data)
        }
    }

    @Test func localWorkLibraryImportMetadataAndTextDecoding() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }

        let original = root.appendingPathComponent("本地作品")
        let storage = root.appendingPathComponent("Library")
        let library = LocalWorkLibrary(directory: storage, requiresSecurityScope: false)
        let source = WorkSource(client: ASMRClient(), library: library)
        let catalog = library
        let emptyPage = try await catalog.page(1, pageSize: 2, refresh: false)
        #expect(emptyPage.works.isEmpty && emptyPage.pagination.currentPage == 1)

        for name in ["Track 2", "Track 10"] {
            let folder = original.appendingPathComponent(name)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try files.copyItem(at: TestFixtures.silenceMP3URL, to: folder.appendingPathComponent("01 #雨.mp3"))
            try "[00:00.00]本地字幕".write(to: folder.appendingPathComponent("01 #雨.lrc"), atomically: true, encoding: .utf8)
        }
        let nestedCover = original.appendingPathComponent("Track 2/封面.png")
        try Data([0]).write(to: nestedCover)
        try files.createSymbolicLink(
            at: original.appendingPathComponent("ignored.mp3"),
            withDestinationURL: original.appendingPathComponent("Track 2/01 #雨.mp3")
        )

        let plan = try await library.inspect(original)
        let plain = try await library.importWork(plan)
        let titles = try await library.workTitles(for: [plain.id, UUID()])
        #expect(titles == [plain.id: plain.title])
        #expect(AISubtitleQueueSheet.workTitle(saved: "", local: titles[plain.id]) == plain.title)
        #expect(AISubtitleQueueSheet.workTitle(saved: "保存标题", local: plain.title) == "保存标题")
        #expect(AISubtitleQueueSheet.workTitle(saved: "  ", local: nil) == "未知作品")
        let loaded = try await source.loadWork(.local(plain.id))
        #expect(plan.title == "本地作品" && plan.bytes > 0)
        #expect(loaded.work.reference == .local(plain.id) && loaded.work.hasSubtitle && loaded.metadataWarning == nil)
        #expect(loaded.tracks.map(\.title) == ["Track 2", "Track 10"])
        let firstFolder = try #require(loaded.tracks[0].children)
        let firstTrack = firstFolder.playableTracks[0]
        #expect((firstTrack.duration ?? 0) > 0)
        #expect((loaded.work.duration ?? 0) > 0)
        #expect(firstTrack.id != loaded.tracks[1].children?.playableTracks[0].id)
        #expect(firstTrack.playbackURL?.isFileURL == true && files.fileExists(atPath: firstTrack.playbackURL!.path))

        let subtitle = try #require(firstFolder.matchingSubtitle(for: firstTrack))
        let text = try await source.subtitleText(at: try #require(subtitle.downloadSourceURL))
        #expect(text == "[00:00.00]本地字幕")

        let textOnlySource = root.appendingPathComponent("文本台本作品")
        try files.createDirectory(at: textOnlySource, withIntermediateDirectories: true)
        try files.copyItem(at: TestFixtures.silenceMP3URL, to: textOnlySource.appendingPathComponent("01.mp3"))
        let wavURL = textOnlySource.appendingPathComponent("02.wav")
        do {
            let wavFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 44100, channels: 1, interleaved: true)!
            let wavFile = try AVAudioFile(forWriting: wavURL, settings: wavFormat.settings, commonFormat: .pcmFormatInt16, interleaved: true)
            let wavBuffer = AVAudioPCMBuffer(pcmFormat: wavFormat, frameCapacity: 44100)!
            wavBuffer.frameLength = 44100
            try wavFile.write(from: wavBuffer)
        }
        try "台本内容".write(to: textOnlySource.appendingPathComponent("script.txt"), atomically: true, encoding: .utf8)
        try "1\n00:00:00,000 --> 00:00:01,000\n你好\n".write(to: textOnlySource.appendingPathComponent("01.srt"), atomically: true, encoding: .utf8)
        let textLibrary = LocalWorkLibrary(directory: root.appendingPathComponent("TextLibrary"), requiresSecurityScope: false)
        let textSource = WorkSource(client: ASMRClient(), library: textLibrary)
        let textOnlyPlan = try await textLibrary.inspect(textOnlySource)
        let textOnlyImported = try await textLibrary.importWork(textOnlyPlan)
        let textOnlyLoaded = try await textSource.loadWork(.local(textOnlyImported.id))
        #expect(textOnlyLoaded.work.hasSubtitle == true)
        let wavNode = textOnlyLoaded.tracks.first { $0.title == "02.wav" }
        #expect((wavNode?.duration ?? 0) >= 0.9)
        let txtNode = textOnlyLoaded.tracks.first { $0.title == "script.txt" }
        let srtNode = textOnlyLoaded.tracks.first { $0.title == "01.srt" }
        #expect(txtNode?.isReadableText == true && txtNode?.isSubtitle == false && txtNode?.textPreviewURL?.isFileURL == true)
        #expect(srtNode?.isReadableText == true && srtNode?.isSubtitle == true && srtNode?.textPreviewURL?.isFileURL == true)

        #expect((try? TrackTextDecoder.decode(Data())) == "")
        let shiftJIS = Data("おやすみ".utf8)
        #expect((try? TrackTextDecoder.decode(shiftJIS)) == "おやすみ")
        if let sjisData = "おやすみ".data(using: .shiftJIS) {
            #expect((try? TrackTextDecoder.decode(sjisData)) == "おやすみ")
        }
        let gbEncoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let gbData = "中文台本".data(using: gbEncoding) {
            #expect((try? TrackTextDecoder.decode(gbData)) == "中文台本")
        }
        #expect(throws: (any Error).self) {
            _ = try TrackTextDecoder.decode(Data(repeating: 65, count: 16), maxBytes: 8)
        }
        // Invalid byte sequences must throw rather than silently returning ""
        let invalidBytes = Data([0x80, 0x81, 0xC0, 0xAF, 0xF5, 0xFE, 0xFF, 0x80])
        #expect(throws: (any Error).self) {
            _ = try TrackTextDecoder.decode(invalidBytes)
        }
        // Data.load enforces maxBytes for local files before reading unbounded content
        let oversizedFile = files.temporaryDirectory.appendingPathComponent("oversized-\(UUID().uuidString).txt")
        defer { try? files.removeItem(at: oversizedFile) }
        try Data(repeating: 65, count: 64).write(to: oversizedFile)
        do {
            _ = try await Data.load(from: oversizedFile, maxBytes: 16)
            Issue.record("Expected DataLoadError.fileTooLarge")
        } catch let error as DataLoadError {
            #expect(error == .fileTooLarge(limitBytes: 16))
        }
        // Data.loadRemote cancels and throws when remote payload exceeds maxBytes
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HTTPStub.self]
        let boundedSession = URLSession(configuration: config)
        let previousRespond = HTTPStub.respond
        defer { HTTPStub.respond = previousRespond }
        HTTPStub.respond = { _ in (200, String(repeating: "A", count: 64)) }
        do {
            _ = try await Data.load(from: URL(string: "https://example.com/big.txt")!, session: boundedSession, maxBytes: 16)
            Issue.record("Expected DataLoadError.fileTooLarge for remote response")
        } catch let error as DataLoadError {
            #expect(error == .fileTooLarge(limitBytes: 16))
        }

        let metadataURL = original.appendingPathComponent("wisimi.json")
        try Data(#"{"title":"注册标题","circle":"本地社团","duration":120,"rating":4.5,"sales":12,"catalogCode":"TEST-7","tags":["雨声","雨声"],"voiceActors":["测试声优"],"cover":"Track 2/封面.png"}"#.utf8).write(to: metadataURL)
        let registered = try await library.importWork(library.inspect(original))
        let firstPage = try await catalog.page(1, pageSize: 1, refresh: false)
        #expect(firstPage.pagination.totalCount == 2 && firstPage.pagination.totalPages == 2)
        #expect(firstPage.works.map(\.id) == [.local(registered.id)])
        #expect(firstPage.works.first?.tags.map(\.name) == ["雨声"])
        let secondPage = try await catalog.page(2, pageSize: 1, refresh: false)
        #expect(secondPage.works.map(\.id) == [.local(plain.id)])
        let reopened = LocalWorkLibrary(directory: storage, requiresSecurityScope: false)
        let saved = try await reopened.loadWork(registered.id)
        #expect(saved.work.title == "注册标题" && saved.work.circle == "本地社团")
        #expect(saved.work.rating == 4.5 && saved.work.duration == 120 && saved.work.sales == 12 && saved.work.catalogCode == "TEST-7")
        #expect(saved.work.tags.map(\.name) == ["雨声"] && saved.work.voiceActors.map(\.name) == ["测试声优"])
        #expect(saved.work.coverURL?.lastPathComponent == "封面.png" && files.fileExists(atPath: saved.work.coverURL!.path))

        try Data(#"{"cover":"../外部.png"}"#.utf8).write(to: metadataURL)
        let unsafe = try await library.importWork(library.inspect(original))
        let unsafeWork = try await library.loadWork(unsafe.id)
        #expect(unsafeWork.work.coverURL == nil && unsafeWork.metadataWarning != nil)
        try Data("{".utf8).write(to: metadataURL)
        let malformed = try await library.importWork(library.inspect(original))
        #expect(malformed.title == "本地作品" && malformed.metadataWarning != nil && malformed.hasSubtitle)

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await library.importWork(plan)
        }
        do {
            _ = try await cancelled.value
            Issue.record("Cancelled import published a work")
        } catch is CancellationError {}

        let empty = root.appendingPathComponent("empty")
        try files.createDirectory(at: empty, withIntermediateDirectories: true)
        #expect((try? await library.inspect(empty)) == nil)
        try await library.remove(plain.id)
        let remaining = try await catalog.page(4, pageSize: 1, refresh: false)
        #expect(remaining.pagination.currentPage == 3 && remaining.pagination.totalCount == 3)
        #expect(remaining.works.map(\.id) == [.local(registered.id)])
        #expect(files.fileExists(atPath: nestedCover.path) && files.fileExists(atPath: metadataURL.path))
        let storedDirectories = try files.contentsOfDirectory(atPath: storage.path)
        #expect(storedDirectories.allSatisfy { UUID(uuidString: $0) != nil })

        let broken = storage.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: broken, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: broken.appendingPathComponent("index.json"))
        let reloaded = try await reopened.page(1, pageSize: 12, refresh: true)
        #expect(reloaded.unreadableCount == 1)
        #expect(Set(reloaded.works.map(\.id)) == [.local(registered.id), .local(unsafe.id), .local(malformed.id)])
        #expect(reloaded.totalBytes > 0)

        let downloadID = UUID()
        let downloadDir = storage.appendingPathComponent(downloadID.uuidString, isDirectory: true)
        let downloadFiles = downloadDir.appendingPathComponent("files", isDirectory: true)
        try files.createDirectory(at: downloadFiles, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: downloadFiles.appendingPathComponent("01.mp3"))
        let downloadEntry = LocalWorkEntry(
            id: downloadID,
            importedAt: Date().addingTimeInterval(60),
            folderName: "RJ99999999 下载测试",
            metadata: LocalWorkMetadata(title: "下载来源测试", circle: "测试社团", catalogCode: "RJ99999999"),
            hasSubtitle: false,
            metadataWarning: nil,
            needsDLsiteSync: false,
            onlineWorkID: 99999999,
            byteCount: 5
        )
        let downloadTrack = TrackNode(type: "audio", title: "01.mp3", hash: "01.mp3", duration: 10, children: nil,
                                      mediaStreamUrl: nil, mediaDownloadUrl: nil, size: 5)
        try JSONEncoder().encode(LocalWorkManifest(entry: downloadEntry, tracks: [downloadTrack]))
            .write(to: downloadDir.appendingPathComponent("index.json"))
        let combined = try await reopened.page(1, pageSize: 12, refresh: true)
        #expect(combined.works.first?.id == .local(downloadID))
        #expect(combined.totalBytes == reloaded.totalBytes + 5)
        let loadedDownload = try await reopened.loadWork(downloadID)
        #expect(loadedDownload.onlineWorkID == 99999999)
        #expect(loadedDownload.tracks.first?.playbackURL?.isFileURL == true)
    }

    @Test func dlsiteMetadataSyncAndParsing() async throws {
        defer { HTTPStub.reset() }
        #expect(RJCodeExtractor.extract(from: "RJ01649840") == "RJ01649840")
        #expect(RJCodeExtractor.extract(from: "rj123456") == "RJ123456")
        #expect(RJCodeExtractor.extract(from: "【中文版】[RJ12345678] 作品标题 (CV.测试)") == "RJ12345678")
        #expect(RJCodeExtractor.extract(from: "prefix_rj1_suffix") == "RJ1")
        #expect(RJCodeExtractor.extract(from: "TRJ123456") == nil)
        #expect(RJCodeExtractor.extract(from: "RJ123456789") == nil)
        #expect(RJCodeExtractor.extract(from: "纯本地作品无编号") == nil)

        let productJSON = Data(#"[{"workno":"RJ01649840","work_name":"测试标题","maker_name":"みんなで翻訳","genres":[{"name":"魔女"},{"name":"魔女"}],"creaters":{"voice_by":[{"name":"大山チロル"}]},"translation_info":{"original_workno":"RJ01631266"},"image_main":{"url":"//img.dlsite.jp/test/cover.jpg"}}]"#.utf8)
        let parsedProduct = try DLsiteMetadataClient.parseProductJSON(productJSON)
        #expect(parsedProduct.workno == "RJ01649840" && parsedProduct.translationInfo?.originalWorkno == "RJ01631266")
        #expect(DLsiteMetadataClient.resolveImageURL(parsedProduct.imageMain?.url)?.absoluteString == "https://img.dlsite.jp/test/cover.jpg")
        let ajaxJSON = Data(#"{"RJ01649840":{"dl_count":27,"rate_average_2dp":4.78}}"#.utf8)
        let parsedAjax = try DLsiteMetadataClient.parseAjaxJSON(ajaxJSON, for: "RJ01649840")
        #expect(parsedAjax.dlCount == 27 && parsedAjax.rateAverage2dp == 4.78)

        final class DLsiteStub: DLsiteMetadataFetching, @unchecked Sendable {
            var fetchedCodes: [String] = []
            func fetchMetadata(for rjCode: String) async throws -> DLsiteMetadataResult {
                fetchedCodes.append(rjCode)
                if rjCode == "RJ99999999" { throw DLsiteMetadataError.notFound }
                return DLsiteMetadataResult(
                    metadata: LocalWorkMetadata(
                        title: "DLsite 标题", circle: "原社团", duration: nil, rating: 4.78, sales: 27,
                        catalogCode: rjCode, tags: ["标签A"], voiceActors: ["声优A"], cover: nil
                    ),
                    coverURL: URL(string: "https://img.dlsite.jp/test/cover.jpg")
                )
            }
            func downloadCover(from url: URL) async throws -> Data { Data([0xFF, 0xD8, 0xFF, 0xD9]) }
        }

        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let source = root.appendingPathComponent("【汉化】rj01649840_测试作品")
        let notFoundSource = root.appendingPathComponent("RJ99999999_不存在")
        let storage = root.appendingPathComponent("Storage")
        try files.createDirectory(at: source, withIntermediateDirectories: true)
        try files.createDirectory(at: notFoundSource, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: source.appendingPathComponent("01.mp3"))
        try Data("audio".utf8).write(to: notFoundSource.appendingPathComponent("01.mp3"))

        let stub = DLsiteStub()
        let library = LocalWorkLibrary(directory: storage, requiresSecurityScope: false, dlsiteClient: stub)
        let imported = try await library.importWork(library.inspect(source))
        let missing = try await library.importWork(library.inspect(notFoundSource))
        #expect(imported.needsDLsiteSync && missing.needsDLsiteSync)
        let didSync = await library.syncPendingDLsiteMetadataIfNeeded()
        #expect(didSync && Set(stub.fetchedCodes) == ["RJ01649840", "RJ99999999"] && stub.fetchedCodes.count == 2)

        let savedJSON = library.contentDirectory(for: imported.id).appendingPathComponent("wisimi.json")
        #expect(files.fileExists(atPath: savedJSON.path))
        let decodedJSON = try JSONDecoder().decode(LocalWorkMetadata.self, from: Data(contentsOf: savedJSON))
        #expect(decodedJSON.title == "DLsite 标题" && decodedJSON.circle == "原社团" && decodedJSON.cover == "cover.jpg")
        #expect(decodedJSON.sales == 27 && decodedJSON.rating == 4.78 && decodedJSON.catalogCode == "RJ01649840")

        let loaded = try await library.loadWork(imported.id)
        #expect(loaded.work.title == "DLsite 标题" && loaded.work.coverURL?.lastPathComponent == "cover.jpg")

        let restarted = LocalWorkLibrary(directory: storage, requiresSecurityScope: false, dlsiteClient: stub)
        let didSyncAfterRestart = await restarted.syncPendingDLsiteMetadataIfNeeded()
        #expect(!didSyncAfterRestart && stub.fetchedCodes.count == 2)
        let missingLoaded = try await restarted.loadWork(missing.id)
        #expect(missingLoaded.work.title == "RJ99999999_不存在")

        let existingSource = root.appendingPathComponent("RJ01753619_自带元数据")
        try files.createDirectory(at: existingSource, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: existingSource.appendingPathComponent("01.mp3"))
        try Data(#"{"title":"本地自定义标题","catalogCode":"RJ01753619"}"#.utf8)
            .write(to: existingSource.appendingPathComponent("wisimi.json"))
        let existingEntry = try await restarted.importWork(restarted.inspect(existingSource))
        #expect(!existingEntry.needsDLsiteSync)
        let didSyncExisting = await restarted.syncPendingDLsiteMetadataIfNeeded()
        #expect(!didSyncExisting && stub.fetchedCodes.count == 2)

        let stubClient = DLsiteMetadataClient(session: URLSession(configuration: Self.downloadSessionConfiguration()))
        HTTPStub.respond = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("workno=RJ01649840") {
                return (200, #"[{"workno":"RJ01649840","work_name":"翻译标题","maker_name":"みんなで翻訳","genres":[{"name":"魔女"}],"creaters":{"voice_by":[{"name":"大山チロル"}]},"translation_info":{"original_workno":"RJ01631266"},"image_main":{"url":"//img.dlsite.jp/test/RJ01631266_img_main.jpg"}}]"#)
            }
            if url.contains("workno=RJ01631266") {
                return (200, #"[{"workno":"RJ01631266","maker_name":"愛毒レース"}]"#)
            }
            if url.contains("product_id=RJ01649840") {
                return (200, #"{"RJ01649840":{"dl_count":27,"rate_average_2dp":4.78}}"#)
            }
            return (404, "[]")
        }
        let fetched = try await stubClient.fetchMetadata(for: "RJ01649840")
        #expect(fetched.metadata.title == "翻译标题" && fetched.metadata.circle == "愛毒レース")
        #expect(fetched.metadata.sales == 27 && fetched.metadata.rating == 4.78)
        #expect(fetched.coverURL?.absoluteString == "https://img.dlsite.jp/test/RJ01631266_img_main.jpg")

        HTTPStub.payload = Data([0xFF, 0xD8, 0xFF, 0xD9])
        HTTPStub.respond = { _ in (200, "") }
        let coverBytes = try await stubClient.downloadCover(from: fetched.coverURL!)
        #expect(coverBytes == Data([0xFF, 0xD8, 0xFF, 0xD9]))

        HTTPStub.payload = nil
        HTTPStub.respond = { _ in (200, "<html>error</html>") }
        do {
            _ = try await stubClient.downloadCover(from: fetched.coverURL!)
            Issue.record("HTML payload must be rejected for cover download")
        } catch let error as DLsiteMetadataError {
            #expect(error == .invalidResponse)
        }

        HTTPStub.respond = { _ in throw URLError(.notConnectedToInternet) }
        do {
            _ = try await stubClient.fetchMetadata(for: "RJ01649840")
            Issue.record("URLError should propagate")
        } catch let error as URLError {
            #expect(error.code == .notConnectedToInternet)
        }
    }

    @Test func downloadStoreLifecycleAndValidation() async throws {
        Self.configureDownloadHTTPStub()
        defer { HTTPStub.reset() }

        let baseURL = URL(string: "https://downloads.wisimi.test")!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = LocalWorkLibrary(directory: directory, requiresSecurityScope: false)
        let store = DownloadStore(directory: directory, library: library, configuration: Self.downloadSessionConfiguration())
        defer { store.closeForCheck() }
        try await waitUntil({ store.isReady }, maxAttempts: 1000)

        let coverURL = baseURL.appendingPathComponent("cover.png").absoluteString
        let workJSON = #"{"id":42,"title":"离线测试","name":"测试社团","duration":12,"dl_count":1,"has_subtitle":true,"mainCoverUrl":"\#(coverURL)","progress":"marked","tags":[{"id":1,"name":"test"}],"vas":[]}"#
        let work = try JSONDecoder().decode(WorkDetail.self, from: Data(workJSON.utf8))
        func node(_ name: String, type: String? = nil, size: Int? = nil, hash: String? = nil) throws -> TrackNode {
            let resolvedType = type ?? (name.hasSuffix(".mp3") ? "audio" : name.hasSuffix(".png") ? "image" : "text")
            var value: [String: Any] = [
                "type": resolvedType,
                "title": name,
                "mediaDownloadUrl": baseURL.appendingPathComponent(name).absoluteString
            ]
            if let hash { value["hash"] = hash }
            if let size { value["size"] = size }
            return try JSONDecoder().decode(TrackNode.self, from: JSONSerialization.data(withJSONObject: value))
        }
        let audio = try node("01.mp3", size: 1024, hash: "01.mp3")
        let subtitle = try node("01.vtt", size: 1024, hash: "01.vtt")
        let extra = try node("02.mp3", size: 1024)
        let image = try node("cover.png", type: "image", size: 1024)
        let folderJSON: [String: Any] = ["type": "folder", "title": "nested", "children": try [audio, subtitle, extra, image].map {
            try JSONSerialization.jsonObject(with: JSONEncoder().encode($0))
        }]
        let folder = try JSONDecoder().decode(TrackNode.self, from: JSONSerialization.data(withJSONObject: folderJSON))
        let nodes = [folder]

        let localID = UUID()
        func makeEntry(_ state: DownloadEntry.State, received: Int64, expected: Int64, workID: Int = 42) -> DownloadEntry {
            DownloadEntry(
                id: UUID(),
                key: UUID().uuidString,
                workID: workID,
                localWorkID: localID,
                trackID: "nested/01.mp3",
                track: audio,
                relativePath: "nested/01.mp3",
                state: state,
                received: received,
                expected: expected
            )
        }
        let complete = makeEntry(.completed, received: 100, expected: 100)
        let active = makeEntry(.downloading, received: 50, expected: 300)
        let paused = makeEntry(.paused, received: 0, expected: 100)
        let failedEntry = makeEntry(.failed, received: 0, expected: 100)
        let summary = DownloadSummary(entries: [complete, active, paused, failedEntry])
        #expect(summary.completed == 1 && summary.hasUnfinished && summary.unfinishedWorkCount == 1)
        #expect(summary.completionText == "已下载 1/4 个文件")
        #expect(summary.cardBadgeText == "下载中 1/4" && summary.cardBadgeSymbol == "arrow.down.circle")
        #expect(DownloadSummary(entries: [complete, failedEntry]).cardBadgeText == "1 个失败")
        #expect(DownloadSummary(entries: [complete, paused]).cardBadgeText == "已暂停 1/2")
        #expect(DownloadSummary(entries: [complete]).cardBadgeText == nil)
        #expect(summary.progress == 0.25)
        #expect(DownloadSummary(entries: [makeEntry(.downloading, received: 10, expected: 0)]).progress == nil)
        #expect(DownloadSummary(entries: []).progress == nil)
        #expect(makeEntry(.downloading, received: 0, expected: 100).displayStatus == "等待传输")
        #expect(active.displayStatus == "下载中")
        #expect(paused.displayStatus == "已暂停")

        let progressDirectory = directory.appendingPathComponent("progress-check")
        let progressWorkDir = progressDirectory.appendingPathComponent(localID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: progressWorkDir, withIntermediateDirectories: true)
        let progressEntry = makeEntry(.paused, received: 0, expected: 1024)
        let progressMeta = LocalWorkMetadata(title: work.title, circle: work.name, duration: work.duration)
        let progressLocalEntry = LocalWorkEntry(
            id: localID, importedAt: Date(), folderName: work.title, metadata: progressMeta,
            hasSubtitle: false, metadataWarning: nil, needsDLsiteSync: false, onlineWorkID: work.id, byteCount: 0
        )
        let progressRecord = DownloadWorkRecord(work: work, tracks: nodes, coverFilename: nil, entries: [progressEntry])
        let progressManifest = LocalWorkManifest(entry: progressLocalEntry, tracks: nodes, downloadRecord: progressRecord)
        try JSONEncoder().encode(progressManifest).write(to: progressWorkDir.appendingPathComponent("index.json"))
        let progressStore = DownloadStore(directory: progressDirectory, configuration: Self.downloadSessionConfiguration())
        defer { progressStore.closeForCheck() }
        try await waitUntil({ progressStore.isReady }, maxAttempts: 1000)
        let callbackSession = URLSession(configuration: Self.downloadSessionConfiguration())
        defer { callbackSession.invalidateAndCancel() }
        let callbackTask = callbackSession.downloadTask(with: baseURL)
        callbackTask.taskDescription = progressEntry.id.uuidString
        progressStore.urlSession(callbackSession, downloadTask: callbackTask, didWriteData: 64,
                                 totalBytesWritten: 64, totalBytesExpectedToWrite: 1024)
        try await waitUntil({ progressStore.entries.first?.received == 64 }, maxAttempts: 1000)
        progressStore.urlSession(callbackSession, downloadTask: callbackTask, didWriteData: 960,
                                 totalBytesWritten: 1024, totalBytesExpectedToWrite: 1024)
        try await waitUntil({ progressStore.entries.first?.received == 1024 }, maxAttempts: 1000)

        #expect(nodes.downloadableFiles.count == 4)
        #expect([folder].downloadableFiles.map(\.title) == ["01.mp3", "01.vtt", "02.mp3", "cover.png"])
        #expect(DownloadSelection.includingSubtitles([audio], in: nodes, workID: 42).map(\.title) == ["01.mp3", "01.vtt"])
        #expect(DownloadSelection.includingSubtitles([audio, subtitle], in: nodes, workID: 42).count == 2)
        #expect(DownloadStore.key(for: audio, workID: 42) != DownloadStore.key(for: audio, workID: 43))

        let tightDir = directory.appendingPathComponent("tight")
        let tightStore = DownloadStore(directory: tightDir, configuration: Self.downloadSessionConfiguration(), availableCapacity: { 500 })
        defer { tightStore.closeForCheck() }
        try await waitUntil({ tightStore.isReady }, maxAttempts: 1000)
        #expect(!tightStore.enqueue([audio], work: work, tracks: nodes))
        #expect(tightStore.entries.isEmpty && tightStore.works.isEmpty && tightStore.message != nil)

        let initialSelection = DownloadSelection.includingSubtitles([audio], in: nodes, workID: 42)
        #expect(store.enqueue(initialSelection, work: work, tracks: nodes))
        #expect(store.enqueue(initialSelection, work: work, tracks: nodes))
        #expect(store.entries.count == 2 && store.works.count == 1)
        let savedLocalID = try #require(store.savedWork(id: 42)?.localWorkID)

        let firstPage = try await library.page(1, pageSize: 12, refresh: true)
        #expect(firstPage.works.map(\.id) == [.local(savedLocalID)])
        try await waitUntil({ store.entries.allSatisfy { $0.state == .completed } && store.savedWork(id: 42)?.coverFilename != nil }, maxAttempts: 1000)

        let loadedFirst = try await library.loadWork(savedLocalID)
        #expect(loadedFirst.onlineWorkID == 42)
        #expect(loadedFirst.work.coverURL?.lastPathComponent == "cover.png")
        #expect(FileManager.default.fileExists(atPath: loadedFirst.work.coverURL!.path))
        #expect(loadedFirst.tracks.count == 1 && loadedFirst.tracks[0].title == "nested")
        let firstFolderFiles = try #require(loadedFirst.tracks[0].children)
        #expect(firstFolderFiles.map(\.title) == ["01.mp3", "01.vtt"])
        #expect(firstFolderFiles[0].playbackURL == store.localURL(for: audio, workID: 42))

        #expect(store.enqueue([extra, image], work: work, tracks: nodes))
        #expect(store.entries.count == 4 && store.works.count == 1)
        try await waitUntil({ store.entries.allSatisfy { $0.state == .completed } }, maxAttempts: 1000)
        let mergedPage = try await library.page(1, pageSize: 12, refresh: true)
        #expect(mergedPage.pagination.totalCount == 1 && mergedPage.totalBytes == 5120)
        #expect(mergedPage.works.first?.byteCount == 5120)

        let localAudio = try #require(store.localURL(for: audio, workID: 42))
        #expect(localAudio.path.contains(savedLocalID.uuidString) && localAudio.lastPathComponent == "01.mp3")
        #expect(try Data(contentsOf: localAudio).count == 1024)
        let loadedMerged = try await library.loadWork(savedLocalID)
        #expect(loadedMerged.tracks[0].children?.map(\.title) == ["01.mp3", "01.vtt", "02.mp3", "cover.png"])
        #expect(loadedMerged.tracks[0].children?[2].playbackURL == store.localURL(for: extra, workID: 42))

        let reloadedLibrary = LocalWorkLibrary(directory: directory, requiresSecurityScope: false)
        let reloaded = DownloadStore(directory: directory, library: reloadedLibrary, configuration: Self.downloadSessionConfiguration())
        defer { reloaded.closeForCheck() }
        try await waitUntil({ reloaded.isReady }, maxAttempts: 1000)
        #expect(reloaded.entries.count == 4)
        #expect(reloaded.savedWork(id: 42)?.work.tags.first?.id.value == "1")
        #expect(reloaded.savedWork(id: 42)?.work.progress == .marked)
        #expect(reloaded.localURL(for: audio, workID: 42) == localAudio)

        let indexURL = directory.appendingPathComponent(savedLocalID.uuidString, isDirectory: true)
            .appendingPathComponent("index.json")
        var manifest = try JSONDecoder().decode(LocalWorkManifest.self, from: Data(contentsOf: indexURL))
        var record = try #require(manifest.downloadRecord)
        record.entries[0].state = .downloading
        manifest.downloadRecord = record
        try JSONEncoder().encode(manifest).write(to: indexURL)
        let recovered = DownloadStore(directory: directory, configuration: Self.downloadSessionConfiguration())
        defer { recovered.closeForCheck() }
        try await waitUntil({ recovered.isReady }, maxAttempts: 1000)
        #expect(recovered.entry(for: audio, workID: 42)?.state == .completed)
        #expect(recovered.localURL(for: audio, workID: 42) == localAudio)

        try FileManager.default.removeItem(at: localAudio)
        #expect(reloaded.localURL(for: audio, workID: 42) == nil)
        let whileMissing = try await reloadedLibrary.loadWork(savedLocalID)
        #expect(whileMissing.tracks[0].children?[0].playbackURL == nil)
        #expect(reloaded.enqueue([audio], work: work, tracks: nodes))
        try await waitUntil({ reloaded.entry(for: audio, workID: 42)?.state == .completed }, maxAttempts: 1000)

        let failures = try [node("missing.mp3"), node("html.mp3"), node("short.mp3", size: 2048)]
        #expect(reloaded.enqueue(failures, work: work, tracks: nodes + failures))
        try await waitUntil({ failures.allSatisfy { reloaded.entry(for: $0, workID: 42)?.state == .failed } }, maxAttempts: 1000)
        #expect(failures.allSatisfy { reloaded.localURL(for: $0, workID: 42) == nil })
        let failed = try #require(reloaded.entry(for: failures[0], workID: 42))
        reloaded.retry(failed.id)
        #expect(reloaded.entry(for: failures[0], workID: 42)?.id != failed.id)
        try await waitUntil({ reloaded.entry(for: failures[0], workID: 42)?.state == .failed }, maxAttempts: 1000)
        reloaded.retryFailed(localWorkID: savedLocalID)
        try await waitUntil({ failures.allSatisfy { reloaded.entry(for: $0, workID: 42)?.state == .failed } }, maxAttempts: 1000)

        let slow = try node("slow.mp3", size: 1_048_576)
        #expect(reloaded.enqueue([slow], work: work, tracks: nodes + [slow]))
        let slowID = try #require(reloaded.entry(for: slow, workID: 42)?.id)
        try await waitUntil({ (reloaded.entry(for: slow, workID: 42)?.received ?? 0) > 0 }, maxAttempts: 1000)
        reloaded.pause(slowID)
        #expect(reloaded.entry(for: slow, workID: 42)?.state == .paused)
        reloaded.resumeAll(localWorkID: savedLocalID)
        #expect(reloaded.entry(for: slow, workID: 42)?.state == .downloading)
        reloaded.pauseAll()
        #expect(reloaded.entry(for: slow, workID: 42)?.state == .paused)
        reloaded.resume(slowID)
        try await waitUntil({ reloaded.entry(for: slow, workID: 42)?.state == .completed }, maxAttempts: 1000)

        let slowEntry = try #require(reloaded.entry(for: slow, workID: 42))
        reloaded.remove([slowEntry.id])
        #expect(reloaded.entry(for: slow, workID: 42) == nil && reloaded.works.count == 1)
        let afterSingleDelete = try await reloadedLibrary.loadWork(savedLocalID)
        #expect(!afterSingleDelete.tracks.contains(where: { $0.title == "slow.mp3" }))
        #expect(Set(afterSingleDelete.tracks.map(\.title)) == ["nested", "missing.mp3", "html.mp3", "short.mp3"])
        #expect(!FileManager.default.fileExists(atPath: reloaded.fileURL(for: slowEntry).path))

        let failureIDs = Set(failures.compactMap { reloaded.entry(for: $0, workID: 42)?.id })
        reloaded.remove(failureIDs)
        let afterFailuresDelete = try await reloadedLibrary.loadWork(savedLocalID)
        #expect(afterFailuresDelete.tracks.map(\.title) == ["nested"])

        let cancelled = try node("cancel.mp3")
        #expect(reloaded.enqueue([cancelled], work: work, tracks: nodes + [cancelled]))
        reloaded.remove(Set(reloaded.entries.map(\.id)))
        try await Task.sleep(for: .milliseconds(100))
        #expect(reloaded.entries.isEmpty && reloaded.works.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: reloaded.workDirectory(for: savedLocalID).path))
        let finalPage = try await reloadedLibrary.page(1, pageSize: 12, refresh: true)
        #expect(finalPage.works.isEmpty && finalPage.totalBytes == 0)

        let brokenDirectory = directory.appendingPathComponent("broken")
        try FileManager.default.createDirectory(at: brokenDirectory, withIntermediateDirectories: true)
        let broken = DownloadStore(directory: brokenDirectory, configuration: Self.downloadSessionConfiguration())
        defer { broken.closeForCheck() }
        try await waitUntil({ broken.isReady }, maxAttempts: 1000)
        // Make the directory read-only or place a conflicting file where staging dirs fail
        try FileManager.default.removeItem(at: brokenDirectory)
        try Data("not-a-dir".utf8).write(to: brokenDirectory)
        #expect(!broken.enqueue([audio], work: work, tracks: nodes))
        #expect(broken.entries.isEmpty && broken.works.isEmpty && broken.message != nil)
    }

    @Test func dlsiteMetadataErrorAndCoverPaths() async throws {
        defer { HTTPStub.reset() }

        let allErrors: [DLsiteMetadataError] = [
            .invalidRJCode,
            .notFound,
            .invalidResponse,
            .network("timeout")
        ]
        for error in allErrors {
            #expect(error.errorDescription?.isEmpty == false)
        }

        let client = DLsiteMetadataClient(session: URLSession(configuration: Self.downloadSessionConfiguration()))
        do {
            _ = try await client.fetchMetadata(for: "not-an-rj")
            Issue.record("Expected invalidRJCode error")
        } catch let error as DLsiteMetadataError {
            #expect(error == .invalidRJCode)
        }

        let coverURL = URL(string: "https://example.com/cover.jpg")!

        HTTPStub.respondWithHeaders = { _ in (200, ["Content-Type": "image/jpeg"], Data([0xFF, 0xD8, 0xFF])) }
        let validCover = try await client.downloadCover(from: coverURL)
        #expect(validCover.count == 3)

        HTTPStub.respondWithHeaders = { _ in (200, ["Content-Type": "text/html"], Data([0xFF, 0xD8])) }
        do {
            _ = try await client.downloadCover(from: coverURL)
            Issue.record("Expected invalidResponse for text/html MIME")
        } catch let error as DLsiteMetadataError {
            #expect(error == .invalidResponse)
        }

        HTTPStub.respondWithHeaders = { _ in (200, ["Content-Type": "application/json"], Data("<html>".utf8)) }
        do {
            _ = try await client.downloadCover(from: coverURL)
            Issue.record("Expected invalidResponse for HTML body")
        } catch let error as DLsiteMetadataError {
            #expect(error == .invalidResponse)
        }

        HTTPStub.respondWithHeaders = nil
        HTTPStub.respond = { _ in (404, "") }
        do {
            _ = try await client.downloadCover(from: coverURL)
            Issue.record("Expected notFound for 404")
        } catch let error as DLsiteMetadataError {
            #expect(error == .notFound)
        }

        HTTPStub.respond = { _ in (500, "") }
        do {
            _ = try await client.downloadCover(from: coverURL)
            Issue.record("Expected network error for HTTP 500")
        } catch let error as DLsiteMetadataError {
            #expect(error == .network("HTTP 500"))
        }

        HTTPStub.respond = { _ in throw URLError(.timedOut) }
        do {
            _ = try await client.downloadCover(from: coverURL)
            Issue.record("Expected URLError passthrough")
        } catch is URLError {}

        do {
            _ = try DLsiteMetadataClient.parseProductJSON(Data("{bad".utf8))
            Issue.record("Expected invalidResponse for malformed JSON")
        } catch let error as DLsiteMetadataError {
            #expect(error == .invalidResponse)
        }

        do {
            _ = try DLsiteMetadataClient.parseProductJSON(Data("[]".utf8))
            Issue.record("Expected notFound for empty list")
        } catch let error as DLsiteMetadataError {
            #expect(error == .notFound)
        }

        let fallbackAjax = try DLsiteMetadataClient.parseAjaxJSON(
            Data(#"{"RJ000001":{"dl_count":5,"rate_average_2dp":4.1}}"#.utf8),
            for: "RJ999999"
        )
        #expect(fallbackAjax.dlCount == 5)

        do {
            _ = try DLsiteMetadataClient.parseAjaxJSON(Data("{}".utf8), for: "RJ01649840")
            Issue.record("Expected notFound for empty ajax map")
        } catch let error as DLsiteMetadataError {
            #expect(error == .notFound)
        }
    }

    @Test func importLocalWorkWithSRTSubtitle() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("wisimi-srt-local-\(UUID().uuidString)")
        defer { try? files.removeItem(at: root) }

        let original = root.appendingPathComponent("SRT作品")
        let storage = root.appendingPathComponent("Library")
        try files.createDirectory(at: original, withIntermediateDirectories: true)
        try files.copyItem(at: TestFixtures.silenceMP3URL, to: original.appendingPathComponent("01.mp3"))
        try "1\n00:00:00,000 --> 00:00:02,000\nSRT测试\n".write(
            to: original.appendingPathComponent("01.srt"),
            atomically: true,
            encoding: .utf8
        )

        let library = LocalWorkLibrary(directory: storage, requiresSecurityScope: false)
        let plan = try await library.inspect(original)
        let imported = try await library.importWork(plan)
        #expect(imported.hasSubtitle)
    }

    @Test func downloadStoreReconnectRemoveWorkAndBackupExclusion() async throws {
        Self.configureDownloadHTTPStub()
        defer { HTTPStub.reset() }

        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("wisimi-dl-reconnect-\(UUID().uuidString)")
        defer { try? files.removeItem(at: directory) }
        try files.createDirectory(at: directory, withIntermediateDirectories: true)

        let baseURL = URL(string: "https://downloads.wisimi.test")!
        let workJSON = #"{"id":101,"title":"重连测试","name":"社团","duration":12,"dl_count":1,"has_subtitle":false,"tags":[],"vas":[]}"#
        let work = try JSONDecoder().decode(WorkDetail.self, from: Data(workJSON.utf8))
        let interruptedTrack = TrackNode(
            type: "audio", title: "01.mp3", hash: "01.mp3", duration: 10, children: nil,
            mediaStreamUrl: nil, mediaDownloadUrl: baseURL.appendingPathComponent("01.mp3").absoluteString, size: 1024
        )
        let missingFileTrack = TrackNode(
            type: "audio", title: "02.mp3", hash: "02.mp3", duration: 10, children: nil,
            mediaStreamUrl: nil, mediaDownloadUrl: baseURL.appendingPathComponent("02.mp3").absoluteString, size: 1024
        )
        let localID = UUID()
        let interruptedEntry = DownloadEntry(
            id: UUID(), key: DownloadStore.key(for: interruptedTrack, workID: 101),
            workID: 101, localWorkID: localID, trackID: interruptedTrack.id,
            track: interruptedTrack, relativePath: "01.mp3", state: .downloading, received: 0, expected: 1024
        )
        let missingEntry = DownloadEntry(
            id: UUID(), key: DownloadStore.key(for: missingFileTrack, workID: 101),
            workID: 101, localWorkID: localID, trackID: missingFileTrack.id,
            track: missingFileTrack, relativePath: "02.mp3", state: .completed, received: 1024, expected: 1024
        )
        let localWorkDir = directory.appendingPathComponent(localID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: localWorkDir, withIntermediateDirectories: true)
        let meta = LocalWorkMetadata(title: work.title, circle: work.name, duration: work.duration)
        let localEntry = LocalWorkEntry(
            id: localID, importedAt: Date(), folderName: work.title, metadata: meta,
            hasSubtitle: false, metadataWarning: nil, needsDLsiteSync: false, onlineWorkID: work.id, byteCount: 1024
        )
        let record = DownloadWorkRecord(
            work: work,
            tracks: [interruptedTrack, missingFileTrack],
            coverFilename: nil,
            entries: [interruptedEntry, missingEntry]
        )
        let manifest = LocalWorkManifest(entry: localEntry, tracks: [interruptedTrack, missingFileTrack], downloadRecord: record)
        try JSONEncoder().encode(manifest).write(to: localWorkDir.appendingPathComponent("index.json"))

        let store = DownloadStore(directory: directory, configuration: Self.downloadSessionConfiguration())
        defer { store.closeForCheck() }
        try await waitUntil({ store.isReady }, maxAttempts: 1000)

        let downloadValues = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(downloadValues.isExcludedFromBackup == true)

        let recoveredInterrupted = try #require(store.entry(for: interruptedTrack, workID: 101))
        #expect(recoveredInterrupted.state == .failed && recoveredInterrupted.error == "下载已中断，请重试")
        let recoveredMissing = try #require(store.entry(for: missingFileTrack, workID: 101))
        #expect(recoveredMissing.state == .failed && recoveredMissing.error == "文件缺失，请重新下载")

        let workDir = store.workDirectory(for: localID)
        try files.createDirectory(at: workDir, withIntermediateDirectories: true)
        #expect(files.fileExists(atPath: workDir.path))
        store.removeWork(localWorkID: localID)
        #expect(store.entries.isEmpty && store.works.isEmpty)
        #expect(!files.fileExists(atPath: workDir.path))
    }

    @Test func onlineWorkSourceIsolationDownloadedNoDLsiteSyncAndBackupExclusion() async throws {
        Self.configureDownloadHTTPStub()
        defer { HTTPStub.reset() }

        final class RecordingDLsiteStub: DLsiteMetadataFetching, @unchecked Sendable {
            var fetchedCodes: [String] = []
            func fetchMetadata(for rjCode: String) async throws -> DLsiteMetadataResult {
                fetchedCodes.append(rjCode)
                throw DLsiteMetadataError.notFound
            }
            func downloadCover(from url: URL) async throws -> Data { Data() }
        }

        let files = FileManager.default
        let storage = files.temporaryDirectory.appendingPathComponent("wisimi-local-iso-\(UUID().uuidString)")
        defer { try? files.removeItem(at: storage) }

        let dlsiteStub = RecordingDLsiteStub()
        let library = LocalWorkLibrary(directory: storage, requiresSecurityScope: false, dlsiteClient: dlsiteStub)
        _ = try await library.page(1, pageSize: 12, refresh: true)
        let libraryValues = try storage.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(libraryValues.isExcludedFromBackup == true)

        let store = DownloadStore(directory: storage, library: library, configuration: Self.downloadSessionConfiguration())
        defer { store.closeForCheck() }
        try await waitUntil({ store.isReady }, maxAttempts: 1000)

        let baseURL = URL(string: "https://downloads.wisimi.test")!
        let downloadedWorkJSON = #"{"id":12345678,"title":"RJ12345678 下载测试","name":"测试社团","duration":12,"dl_count":1,"has_subtitle":false,"tags":[],"vas":[]}"#
        let downloadedWork = try JSONDecoder().decode(WorkDetail.self, from: Data(downloadedWorkJSON.utf8))
        let track = TrackNode(
            type: "audio", title: "01.mp3", hash: "t1", duration: 10, children: nil,
            mediaStreamUrl: nil, mediaDownloadUrl: baseURL.appendingPathComponent("01.mp3").absoluteString, size: 1024
        )
        #expect(store.enqueue([track], work: downloadedWork, tracks: [track]))
        try await waitUntil({ store.entries.first?.state == .completed }, maxAttempts: 1000)
        let localID = try #require(store.savedWork(id: 12345678)?.localWorkID)

        let manifestData = try Data(contentsOf: storage.appendingPathComponent(localID.uuidString).appendingPathComponent("index.json"))
        let manifest = try JSONDecoder().decode(LocalWorkManifest.self, from: manifestData)
        #expect(!manifest.entry.needsDLsiteSync)

        let didSync = await library.syncPendingDLsiteMetadataIfNeeded()
        #expect(!didSync && dlsiteStub.fetchedCodes.isEmpty)

        var requestedPaths: [String] = []
        HTTPStub.respondWithHeaders = nil
        HTTPStub.respond = { request in
            let path = request.url!.path
            requestedPaths.append(path)
            if path.contains("/tracks/") {
                return (200, #"[{"type":"audio","title":"01.mp3","hash":"t1","mediaStreamUrl":"https://remote.wisimi.test/01.mp3"}]"#)
            }
            return (200, #"{"id":12345678,"title":"远程在线标题","name":"远程社团","dl_count":5,"has_subtitle":false,"tags":[],"vas":[]}"#)
        }

        let source = WorkSource(client: makeStubClient(), library: library)
        let remoteLoaded = try await source.loadWork(.asmrOne(12345678))
        #expect(requestedPaths.contains { $0.hasSuffix("/work/12345678") })
        #expect(requestedPaths.contains { $0.contains("/tracks/12345678") })
        #expect(remoteLoaded.work.reference == .asmrOne(12345678))
        #expect(remoteLoaded.work.title == "远程在线标题")
        #expect(remoteLoaded.tracks.first?.playbackURL?.isFileURL == false)
        #expect(remoteLoaded.tracks.first?.playbackURL?.absoluteString == "https://remote.wisimi.test/01.mp3")
    }

    @Test func unifiedManifestValidationIsolationAndAIPreservation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wisimi-unified-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let corruptID = UUID()
        let corruptDir = root.appendingPathComponent(corruptID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        try Data("{broken".utf8).write(to: corruptDir.appendingPathComponent("index.json"))

        let validID = UUID()
        let validDir = root.appendingPathComponent(validID.uuidString, isDirectory: true)
        let validFiles = validDir.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: validFiles, withIntermediateDirectories: true)
        let audioURL = validFiles.appendingPathComponent("01.mp3")
        try Data(repeating: 1, count: 128).write(to: audioURL)

        let work = try JSONDecoder().decode(
            WorkDetail.self,
            from: Data(#"{"id":77,"title":"Unified","name":"Circle","dl_count":1,"has_subtitle":false,"tags":[],"vas":[]}"#.utf8)
        )
        let track = try JSONDecoder().decode(
            TrackNode.self,
            from: Data(#"{"type":"audio","title":"01.mp3","hash":"u1","size":128,"mediaDownloadUrl":"https://example.test/01.mp3"}"#.utf8)
        )
        let aiNode = try JSONDecoder().decode(
            TrackNode.self,
            from: Data(#"{"type":"text","title":"01.ai.zh.vtt","hash":"01.ai.zh.vtt","size":16}"#.utf8)
        )
        let entry = DownloadEntry(
            id: UUID(), key: DownloadStore.key(for: track, workID: 77),
            workID: 77, localWorkID: validID, trackID: "u1",
            track: track, relativePath: "01.mp3", state: .completed, received: 128, expected: 128
        )
        let meta = LocalWorkMetadata(title: work.title, circle: work.name, duration: nil)
        let localEntry = LocalWorkEntry(
            id: validID, importedAt: Date(), folderName: work.title, metadata: meta,
            hasSubtitle: true, metadataWarning: nil, needsDLsiteSync: false, onlineWorkID: 77, byteCount: 128
        )
        let record = DownloadWorkRecord(work: work, tracks: [track], coverFilename: nil, entries: [entry])
        let manifest = LocalWorkManifest(entry: localEntry, tracks: [track, aiNode], downloadRecord: record)
        try JSONEncoder().encode(manifest).write(to: validDir.appendingPathComponent("index.json"))

        let store = DownloadStore(directory: root, configuration: Self.downloadSessionConfiguration())
        defer { store.closeForCheck() }
        try await waitUntil({ store.isReady }, maxAttempts: 1000)

        // Corrupt folder is surfaced via message while valid work still loads cleanly.
        #expect(store.message != nil)
        #expect(store.works.count == 1 && store.entries.count == 1)

        // Persisting the valid work preserves synced AI subtitle nodes.
        #expect(store.persist(localWorkIDs: [validID]))
        let reloadedManifest = try JSONDecoder().decode(
            LocalWorkManifest.self,
            from: Data(contentsOf: validDir.appendingPathComponent("index.json"))
        )
        #expect(reloadedManifest.tracks.contains(where: { $0.title == "01.ai.zh.vtt" }))

        // Empty localWorkIDs is a no-op and does not touch unrelated manifests.
        let before = try Data(contentsOf: validDir.appendingPathComponent("index.json"))
        #expect(store.persist(localWorkIDs: []))
        let after = try Data(contentsOf: validDir.appendingPathComponent("index.json"))
        #expect(before == after)

        // Removing the last entry removes the work directory cleanly and returns removed IDs.
        let removedIDs = store.remove([entry.id])
        #expect(removedIDs == [entry.id])
        #expect(store.works.isEmpty && store.entries.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: validDir.path))
        #expect(store.removeWork(localWorkID: validID))
    }

    enum Relocation: CaseIterable {
        case blockedParent, occupiedFile, occupiedDirectory, swap, swapWithManifestFailure, swapWithMissingFile
    }

    @Test(arguments: Relocation.allCases)
    func enqueuePreservesRelocatedFiles(_ scenario: Relocation) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wisimi-rollback-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let localID = UUID()
        let workDir = root.appendingPathComponent(localID.uuidString, isDirectory: true)
        let filesDir = workDir.appendingPathComponent("files", isDirectory: true)
        let dirA = filesDir.appendingPathComponent("a", isDirectory: true)
        let dirB = filesDir.appendingPathComponent("b", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        let fileA = dirA.appendingPathComponent("01.mp3")
        let fileB = dirB.appendingPathComponent("01.mp3")
        try Data("audio-a".utf8).write(to: fileA)
        if scenario != .swapWithMissingFile { try Data("audio-b".utf8).write(to: fileB) }

        let work = try JSONDecoder().decode(
            WorkDetail.self,
            from: Data(#"{"id":88,"title":"Rollback","name":"Circle","dl_count":1,"has_subtitle":false,"tags":[],"vas":[]}"#.utf8)
        )
        let trackA = TrackNode(type: "audio", title: "01.mp3", hash: "ha", duration: 1, children: nil,
                               mediaStreamUrl: nil, mediaDownloadUrl: "https://example.test/01.mp3", size: 7)
        let trackB = TrackNode(type: "audio", title: "01.mp3", hash: "hb", duration: 1, children: nil,
                               mediaStreamUrl: nil, mediaDownloadUrl: "https://example.test/01.mp3", size: 7)
        let entryA = DownloadEntry(
            id: UUID(), key: DownloadStore.key(for: trackA, workID: 88),
            workID: 88, localWorkID: localID, trackID: "ha",
            track: trackA, relativePath: "a/01.mp3", state: .completed, received: 7, expected: 7
        )
        let entryB = DownloadEntry(
            id: UUID(), key: DownloadStore.key(for: trackB, workID: 88),
            workID: 88, localWorkID: localID, trackID: "hb",
            track: trackB, relativePath: "b/01.mp3", state: scenario == .swapWithMissingFile ? .failed : .completed, received: 7, expected: 7
        )
        func tree(_ folderA: String, _ folderB: String) -> [TrackNode] {
            [
                TrackNode(type: "folder", title: folderA, hash: "fa", duration: nil, children: [trackA],
                          mediaStreamUrl: nil, mediaDownloadUrl: nil, size: nil),
                TrackNode(type: "folder", title: folderB, hash: "fb", duration: nil, children: [trackB],
                          mediaStreamUrl: nil, mediaDownloadUrl: nil, size: nil)
            ]
        }
        let originalTree = tree("a", "b")
        let meta = LocalWorkMetadata(title: work.title, circle: work.name, duration: nil)
        let localEntry = LocalWorkEntry(
            id: localID, importedAt: Date(), folderName: work.title, metadata: meta,
            hasSubtitle: false, metadataWarning: nil, needsDLsiteSync: false, onlineWorkID: 88, byteCount: 14
        )
        let manifest = LocalWorkManifest(
            entry: localEntry,
            tracks: originalTree,
            downloadRecord: DownloadWorkRecord(work: work, tracks: originalTree, coverFilename: nil, entries: [entryA, entryB])
        )
        let indexURL = workDir.appendingPathComponent("index.json")
        let originalIndex = try JSONEncoder().encode(manifest)
        try originalIndex.write(to: indexURL)

        let store = DownloadStore(directory: root, configuration: Self.downloadSessionConfiguration())
        defer { store.closeForCheck() }
        try await waitUntil({ store.isReady }, maxAttempts: 1000)

        let movedB = filesDir.appendingPathComponent("movedB")
        let destination = movedB.appendingPathComponent("01.mp3")
        let blocker = Data("keep me".utf8)
        switch scenario {
        case .blockedParent:
            try blocker.write(to: movedB)
            #expect(!store.enqueue([], work: work, tracks: tree("movedA", "movedB")))
            #expect(try Data(contentsOf: movedB) == blocker)
        case .occupiedFile, .occupiedDirectory:
            let existing = scenario == .occupiedFile ? destination : destination.appendingPathComponent("keep.txt")
            try FileManager.default.createDirectory(at: existing.deletingLastPathComponent(), withIntermediateDirectories: true)
            try blocker.write(to: existing)
            #expect(!store.enqueue([], work: work, tracks: tree("movedA", "movedB")))
            #expect(try Data(contentsOf: existing) == blocker)
        case .swapWithManifestFailure:
            try FileManager.default.removeItem(at: indexURL)
            try FileManager.default.createDirectory(at: indexURL, withIntermediateDirectories: false)
            #expect(!store.enqueue([], work: work, tracks: tree("b", "a")))
        case .swap, .swapWithMissingFile:
            #expect(store.enqueue([], work: work, tracks: tree("b", "a")))
            if scenario == .swap {
                #expect(try Data(contentsOf: fileA) == Data("audio-b".utf8))
            } else {
                #expect(!FileManager.default.fileExists(atPath: fileA.path))
            }
            #expect(try Data(contentsOf: fileB) == Data("audio-a".utf8))
            let saved = try JSONDecoder().decode(LocalWorkManifest.self, from: Data(contentsOf: indexURL))
            if scenario == .swapWithMissingFile {
                #expect(saved.downloadRecord?.entries.first { $0.trackID == "hb" }?.state == .failed)
            }
            #expect(saved.downloadRecord?.entries.first { $0.trackID == "ha" }?.relativePath == "b/01.mp3")
            #expect(saved.downloadRecord?.entries.first { $0.trackID == "hb" }?.relativePath == "a/01.mp3")
            return
        }

        #expect(try Data(contentsOf: fileA) == Data("audio-a".utf8))
        #expect(try Data(contentsOf: fileB) == Data("audio-b".utf8))
        #expect(!FileManager.default.fileExists(atPath: filesDir.appendingPathComponent("movedA/01.mp3").path))
        #expect(store.entries.first(where: { $0.trackID == "ha" })?.relativePath == "a/01.mp3")
        #expect(store.entries.first(where: { $0.trackID == "hb" })?.relativePath == "b/01.mp3")
        if scenario != .swapWithManifestFailure {
            #expect(try Data(contentsOf: indexURL) == originalIndex)
        }
    }

    @Test func dlsiteSyncPreservesConcurrentHasSubtitleUpdate() async throws {
        final class GatedDLsiteStub: DLsiteMetadataFetching, @unchecked Sendable {
            let started = AsyncStream<Void>.makeStream()
            let gate = AsyncStream<Void>.makeStream()
            func fetchMetadata(for rjCode: String) async throws -> DLsiteMetadataResult {
                started.continuation.yield()
                for await _ in gate.stream { break }
                return DLsiteMetadataResult(
                    metadata: LocalWorkMetadata(title: "Synced Title", circle: "Circle", duration: nil),
                    coverURL: nil
                )
            }
            func downloadCover(from url: URL) async throws -> Data { Data() }
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wisimi-dlsite-race-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let localID = UUID()
        let workDir = root.appendingPathComponent(localID.uuidString, isDirectory: true)
        let filesDir = workDir.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: filesDir, withIntermediateDirectories: true)
        let initialEntry = LocalWorkEntry(
            id: localID,
            importedAt: Date(),
            folderName: "RJ99887766",
            metadata: LocalWorkMetadata(title: nil, circle: nil, duration: 120),
            hasSubtitle: false,
            metadataWarning: nil,
            needsDLsiteSync: true,
            onlineWorkID: nil,
            byteCount: 4096
        )
        let initialManifest = LocalWorkManifest(entry: initialEntry, tracks: [], downloadRecord: nil)
        let indexURL = workDir.appendingPathComponent("index.json")
        try JSONEncoder().encode(initialManifest).write(to: indexURL)

        let stub = GatedDLsiteStub()
        let library = LocalWorkLibrary(directory: root, requiresSecurityScope: false, dlsiteClient: stub)
        let syncTask = Task { await library.syncPendingDLsiteMetadataIfNeeded() }

        for await _ in stub.started.stream { break }
        let concurrentEntry = initialEntry.updating(
            metadata: initialEntry.metadata,
            hasSubtitle: true,
            needsDLsiteSync: true,
            warning: nil,
            byteCount: 8192
        )
        try JSONEncoder().encode(LocalWorkManifest(entry: concurrentEntry, tracks: [], downloadRecord: nil))
            .write(to: indexURL, options: .atomic)
        stub.gate.continuation.yield()
        stub.gate.continuation.finish()

        #expect(await syncTask.value)
        let reloaded = try await library.loadWork(localID)
        #expect(reloaded.work.title == "Synced Title")
        #expect(reloaded.work.hasSubtitle == true)
        #expect(reloaded.work.duration == 120)
        let reloadedManifest = try JSONDecoder().decode(LocalWorkManifest.self, from: Data(contentsOf: indexURL))
        #expect(reloadedManifest.entry.byteCount == 8192)
    }

    @Test func mergeScannedAINodesPreservesConcurrentDownloadTracks() {
        let track1 = TrackNode(type: "audio", title: "01.mp3", hash: "t1", duration: 1, children: nil,
                               mediaStreamUrl: nil, mediaDownloadUrl: nil, size: 10)
        let concurrentTrack2 = TrackNode(type: "audio", title: "02.mp3", hash: "t2", duration: 1, children: nil,
                                         mediaStreamUrl: nil, mediaDownloadUrl: nil, size: 20)
        let staleAI = TrackNode(type: "text", title: "01.ai.ja.vtt", hash: "01.ai.ja.vtt", duration: nil, children: nil,
                                mediaStreamUrl: nil, mediaDownloadUrl: nil, size: 5)
        let freshAI = TrackNode(type: "text", title: "01.ai.zh.vtt", hash: "01.ai.zh.vtt", duration: nil, children: nil,
                                mediaStreamUrl: nil, mediaDownloadUrl: nil, size: 8)
        let freshTracks = [track1, concurrentTrack2, staleAI]
        var changed = false
        let merged = LocalWorkLibrary.mergeScannedAINodes(
            ["": [freshAI]],
            into: freshTracks,
            prefix: "",
            changed: &changed
        )
        #expect(changed)
        #expect(merged.contains(where: { $0.title == "01.mp3" }))
        #expect(merged.contains(where: { $0.title == "02.mp3" }))
        #expect(merged.contains(where: { $0.title == "01.ai.zh.vtt" }))
        #expect(!merged.contains(where: { $0.title == "01.ai.ja.vtt" }))
    }

    @Test func perWorkDiskUsageHandlesNestedDirectoriesEmptyMissingAndZeroByteFiles() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("wisimi-disk-usage-\(UUID().uuidString)")
        defer { try? files.removeItem(at: root) }
        let storage = root.appendingPathComponent("Library", isDirectory: true)
        let library = LocalWorkLibrary(directory: storage, requiresSecurityScope: false)

        // 1. Nested subdirectories + ai-subtitles + zero-byte file + empty dir + symlinks
        let nestedID = UUID()
        let nestedWorkDir = storage.appendingPathComponent(nestedID.uuidString, isDirectory: true)
        let nestedFiles = nestedWorkDir.appendingPathComponent("files", isDirectory: true)
        let disc1 = nestedFiles.appendingPathComponent("Disc 1/Sub", isDirectory: true)
        let emptySubdir = nestedFiles.appendingPathComponent("EmptyFolder", isDirectory: true)
        let aiDir = nestedWorkDir.appendingPathComponent("ai-subtitles", isDirectory: true)
        try files.createDirectory(at: disc1, withIntermediateDirectories: true)
        try files.createDirectory(at: emptySubdir, withIntermediateDirectories: true)
        try files.createDirectory(at: aiDir, withIntermediateDirectories: true)

        try Data(repeating: 0x41, count: 120).write(to: disc1.appendingPathComponent("01.mp3"))
        try Data(repeating: 0x42, count: 35).write(to: nestedFiles.appendingPathComponent("readme.txt"))
        try Data().write(to: disc1.appendingPathComponent("zero.lrc"))
        try Data(repeating: 0x43, count: 45).write(to: aiDir.appendingPathComponent("t1.vtt"))

        let externalFile = root.appendingPathComponent("external.bin")
        try Data(repeating: 0x44, count: 999).write(to: externalFile)
        try files.createSymbolicLink(at: nestedFiles.appendingPathComponent("link.bin"), withDestinationURL: externalFile)

        let nestedEntry = LocalWorkEntry(
            id: nestedID,
            importedAt: Date(timeIntervalSince1970: 300),
            folderName: "Nested Work",
            metadata: LocalWorkMetadata(title: "嵌套目录作品"),
            hasSubtitle: true,
            metadataWarning: nil,
            byteCount: 0
        )
        try files.createDirectory(at: nestedWorkDir, withIntermediateDirectories: true)
        try LocalWorkLibrary.writeManifest(LocalWorkManifest(entry: nestedEntry, tracks: []), in: storage)

        // 2. Missing files directory (only index.json present)
        let missingID = UUID()
        try files.createDirectory(at: storage.appendingPathComponent(missingID.uuidString, isDirectory: true), withIntermediateDirectories: true)
        let missingEntry = LocalWorkEntry(
            id: missingID,
            importedAt: Date(timeIntervalSince1970: 200),
            folderName: "Missing Files",
            metadata: LocalWorkMetadata(title: "缺失目录作品"),
            hasSubtitle: false,
            metadataWarning: nil,
            byteCount: 9999
        )
        try LocalWorkLibrary.writeManifest(LocalWorkManifest(entry: missingEntry, tracks: []), in: storage)

        // 3. Empty files directory with only zero-byte file
        let zeroID = UUID()
        let zeroFilesDir = storage.appendingPathComponent(zeroID.uuidString, isDirectory: true)
            .appendingPathComponent("files", isDirectory: true)
        try files.createDirectory(at: zeroFilesDir, withIntermediateDirectories: true)
        try Data().write(to: zeroFilesDir.appendingPathComponent("empty.mp3"))
        let zeroEntry = LocalWorkEntry(
            id: zeroID,
            importedAt: Date(timeIntervalSince1970: 100),
            folderName: "Zero Work",
            metadata: LocalWorkMetadata(title: "零字节作品"),
            hasSubtitle: false,
            metadataWarning: nil,
            byteCount: 0
        )
        try LocalWorkLibrary.writeManifest(LocalWorkManifest(entry: zeroEntry, tracks: []), in: storage)

        let page = try await library.page(1, pageSize: 12, refresh: true)
        #expect(page.unreadableCount == 0)
        #expect(page.works.map(\.id) == [.local(nestedID), .local(missingID), .local(zeroID)])
        #expect(page.works[0].byteCount == 200)
        #expect(page.works[1].byteCount == 0)
        #expect(page.works[2].byteCount == 0)
        #expect(page.totalBytes == 200)

        let loadedNested = try await library.loadWork(nestedID)
        #expect(loadedNested.work.byteCount == 200)
        let loadedMissing = try await library.loadWork(missingID)
        #expect(loadedMissing.work.byteCount == 0)

        // Adding another file on disk updates both page and loadWork on refresh
        try Data(repeating: 0x45, count: 50).write(to: zeroFilesDir.appendingPathComponent("added.mp3"))
        let refreshed = try await library.page(1, pageSize: 12, refresh: true)
        #expect(refreshed.works[2].byteCount == 50)
        #expect(refreshed.totalBytes == 250)

        // Missing root directory check
        let nonExistentDir = root.appendingPathComponent("does-not-exist", isDirectory: true)
        #expect(try LocalWorkLibrary.directoryByteCount(at: nonExistentDir) == 0)
        #expect(try LocalWorkLibrary.directoryByteCount(at: externalFile) == 0)

        // Formatting edge cases
        #expect(Int64(0).formattedFileSize == "0 KB")
        #expect(Int64(-42).formattedFileSize == "0 KB")
        #expect(!Int64(200).formattedFileSize.isEmpty)
        #expect(!Int64(1_500_000).formattedFileSize.isEmpty)
    }
}
