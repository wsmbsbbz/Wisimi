#if DEBUG
import SwiftUI
import WisimiCore

/// Exercises the real controls without login or remote mutations.
struct DebugWorkActionsPreview: View {
    @State private var isFilterPresented = false
    @State private var isLoading = false
    @State private var currentStatus: ReviewStatus?
    @State private var catalog = PlaylistCatalog(client: DebugSheetFixture.client())
    private let client = DebugSheetFixture.client()
    private let screen = ProcessInfo.processInfo.environment["WISIMI_DEBUG_SCREEN"]

    @ViewBuilder
    var body: some View {
        switch screen {
        case "model-picker-error":
            NavigationStack {
                AIModelPickerView(
                    profile: .openRouterDefault,
                    apiKey: "bad-key",
                    selectedSlug: "",
                    mode: .audioMultimodal
                ) { _ in }
            }
            .environment(\.aiModelCatalogService, DebugSheetFixture.failingCatalogService())
        case "preview-text":
            TextReaderSheet(title: "台本预览.txt", url: DebugSheetFixture.sampleTextURL())
        case "preview-image":
            ImagePreviewSheet(title: "封面预览.png", url: DebugSheetFixture.sampleImageURL())
        case "playlist-retry":
            PlaylistMembershipSheet(workID: 0, client: client, token: DebugSheetFixture.token)
        default:
            workActionsBody
        }
    }

    private var workActionsBody: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ChipFlowLayout(spacing: 6) {
                        MetricPill(text: "4.8", systemImage: "star.fill")
                        MetricPill(text: "30m", systemImage: "clock")
                        VoiceActorChip(text: "声优")
                        CircleChip(text: "社团")
                        TagChip(text: "作品标签")
                    }
                    ReviewActionButton(
                        currentStatus: currentStatus, isLoggedIn: true, isLoading: isLoading,
                        message: nil,
                        onLoginRequired: {},
                        onStatusSelected: { currentStatus = $0 }
                    )
                    PlaylistActionButton(
                        workID: 0, client: client, token: DebugSheetFixture.token,
                        onLoginRequired: {}
                    )
                    Button("打开播放列表筛选") { isFilterPresented = true }
                        .buttonStyle(.bordered)
                    Toggle("模拟标记加载中", isOn: $isLoading)
                    Text("当前标记：\(currentStatus?.title ?? "无")")
                        .font(.caption)
                }
                .padding(16)
            }
            .navigationTitle("操作区域验收")
            .sheet(isPresented: $isFilterPresented) {
                WorksFilterSheet(
                    context: .playlists, filter: .default, reviewFilter: .default, catalog: catalog,
                    token: DebugSheetFixture.token, onApply: { _ in }, onApplyReviewFilter: { _ in },
                    onApplyPlaylist: { _ in }, onCatalogChanged: {}
                )
                .presentationDetents([.medium, .large])
            }
            .task {
                _ = try? await catalog.ensureSelection(token: DebugSheetFixture.token)
            }
        }
    }
}

private enum DebugSheetFixture {
    static let token = "debug"

    static func client() -> ASMRClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DebugSheetProtocol.self]
        return ASMRClient(session: URLSession(configuration: configuration))
    }

    static func failingCatalogService() -> AIModelCatalogService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DebugFailingCatalogProtocol.self]
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisimi-debug-catalog-\(UUID().uuidString)", isDirectory: true)
        return AIModelCatalogService(session: URLSession(configuration: configuration), cacheDirectory: dir, ttl: 0)
    }

    static func sampleTextURL() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("wisimi-debug-preview.txt")
        let content = """
        第一幕：雨夜窗边

        「晚上好，今天也辛苦了。」
        「外面的雨声很轻，适合放慢节奏休息一会儿。」

        第二幕：轻声陪伴

        这段文本通过本地 FileURL 走 Data.load(maxBytes:) 限制与后台 TrackTextDecoder 解码，验证无乱码、无主线程阻塞。
        """
        try? Data(content.utf8).write(to: url, options: .atomic)
        return url
    }

    static func sampleImageURL() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("wisimi-debug-preview.png")
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 640, height: 480))
        let image = renderer.image { ctx in
            UIColor(red: 0.14, green: 0.19, blue: 0.30, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 480))
            UIColor(red: 0.35, green: 0.56, blue: 0.88, alpha: 0.85).setFill()
            ctx.cgContext.fillEllipse(in: CGRect(x: 180, y: 100, width: 280, height: 280))
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 34, weight: .semibold),
                .foregroundColor: UIColor.white
            ]
            NSString(string: "Wisimi 图片预览").draw(at: CGPoint(x: 195, y: 220), withAttributes: attrs)
        }
        try? image.pngData()?.write(to: url, options: .atomic)
        return url
    }
}

nonisolated private final class DebugFailingCatalogProtocol: URLProtocol, @unchecked Sendable {
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// 两页播放列表；添加成功，移除固定失败，用于验收乐观更新回滚和弹层内错误。
/// 删除“睡前”成功；删除其他列表返回无法解码的数据，用于验收错误文案。
nonisolated private final class DebugSheetProtocol: URLProtocol, @unchecked Sendable {
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private var isDeletingSleepPlaylist: Bool {
        guard let stream = request.httpBodyStream else { return false }
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 256)
        let count = stream.read(&buffer, maxLength: buffer.count)
        return count > 0 && (String(bytes: buffer[..<count], encoding: .utf8)?.contains("sleep") ?? false)
    }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        if url.path.hasSuffix("remove-works-from-playlist") {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        if ProcessInfo.processInfo.environment["WISIMI_DEBUG_PLAYLIST_ERROR"] == "1",
           url.path.hasSuffix("get-work-exist-status-in-my-playlists") {
            guard let response = HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("{}".utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let json: String
        if url.path.hasSuffix("add-works-to-playlist") {
            json = #"{"id":"debug","rowCount":1}"#
        } else if url.path.hasSuffix("delete-playlist") {
            json = isDeletingSleepPlaylist ? #"{"id":"sleep"}"# : "{}"
        } else {
            let page = url.query?.contains("page=2") == true ? 2 : 1
            let rows = page == 1
                ? [#"{"id":"liked","name":"__SYS_PLAYLIST_LIKED","privacy":0,"description":"","works_count":12,"exist":true}"#,
                   #"{"id":"sleep","name":"睡前","privacy":0,"description":"","works_count":3,"exist":false}"#,
                   #"{"id":"long","name":"一个名字特别长的播放列表，用来检查不同屏幕宽度和大字号下的换行","privacy":0,"description":"","works_count":1,"exist":true}"#]
                : [#"{"id":"rain","name":"雨声","privacy":0,"description":"","works_count":5,"exist":false}"#]
            json = #"{"playlists":[\#(rows.joined(separator: ","))],"pagination":{"currentPage":\#(page),"pageSize":3,"totalCount":4}}"#
        }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
#endif
