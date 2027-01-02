import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Wisimi
import WisimiCore

@Suite("State, Navigation, and Timers", .serialized)
@MainActor
struct StateAndTimerTests {
    private static let workJSON = #"{"id":1,"title":"晚安","name":"Wisimi","dl_count":1,"has_subtitle":true,"tags":[],"vas":[]}"#
    private static let worksJSON = #"{"works":[{"id":1,"title":"晚安","name":"Wisimi","has_subtitle":true,"tags":[],"vas":[]}],"pagination":{"currentPage":1,"pageSize":12,"totalCount":24}}"#
    private static let playlistJSON = #"{"id":"p1","name":"睡前","privacy":0,"description":"","worksCount":0}"#
    private static let playlistsJSON = #"{"playlists":[{"id":"p1","name":"睡前","privacy":0,"description":"","worksCount":0}],"pagination":{"currentPage":1,"pageSize":20,"totalCount":1}}"#
    private static let mutationJSON = #"{"id":"p1","rowCount":1}"#

    private static func membershipJSON(page: Int, exist: Bool = false, count: Int = 2) -> String {
        #"{"playlists":[{"id":"p\#(page)","name":"睡前","privacy":0,"description":"","works_count":\#(count),"exist":\#(exist)}],"pagination":{"currentPage":\#(page),"pageSize":12,"totalCount":24}}"#
    }

    private static func requestBody(_ request: URLRequest) throws -> [String: Any] {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private static func queryItems(in url: URL) -> [String: String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    private static func similarResponse(page: Int, ids: [Int], total: Int = 60) -> String {
        let works = ids.map { id in
            ["id": id, "title": "雨声", "name": "电台", "has_subtitle": true, "tags": [], "vas": []] as [String: Any]
        }
        let json: [String: Any] = ["works": works, "pagination": ["currentPage": page, "pageSize": 20, "totalCount": total]]
        return String(bytes: try! JSONSerialization.data(withJSONObject: json), encoding: .utf8) ?? ""
    }

    @Test func playbackStateTransitions() {
        let player = WorkAudioPlayer(source: WorkSource(client: makeStubClient(), library: .shared), narrationSettings: AINarrationSettings())
        player.simulatePlayback(state: .preparing)
        #expect(player.playbackState.wantsPlayback)
        player.pauseCurrent()
        _ = player.transition(.sample(item: player.machine.itemID, output: .playing, position: 1, periodic: true))
        #expect(player.playbackState == .paused)
        player.simulatePlayback(state: .playing)
        #expect(player.playbackState == .playing)
        player.simulatePlayback(state: .preparing)
        #expect(player.playbackState == .preparing)
        player.pauseCurrent()
        #expect(player.playbackState == .paused)
    }

    @Test func sleepTimerExpiration() {
        let deadline = Date(timeIntervalSince1970: 100)
        let timer = SleepTimer.deadline(deadline)
        #expect(!timer.hasExpired(at: deadline.addingTimeInterval(-1)))
        #expect(timer.hasExpired(at: deadline))
        #expect(timer.hasExpired(at: deadline.addingTimeInterval(1)))
        #expect(!SleepTimer.off.hasExpired(at: deadline))
        #expect(!SleepTimer.endOfTrack.hasExpired(at: deadline))
    }

    @Test func worksPageStateRequestRaces() async throws {
        let state = WorksPageState()
        let json = #"{"id":2,"title":"new search","name":"circle","has_subtitle":true,"tags":[],"vas":[]}"#
        let work = try JSONDecoder().decode(WorkSummary.self, from: Data(json.utf8))
        let response = WorksResponse(works: [work], pagination: WorksPagination(currentPage: 2, pageSize: 12, totalCount: 36))
        var oldRequest: CheckedContinuation<WorksResponse, Error>?
        let old = Task {
            await state.loadWorks(page: 1) {
                try await withCheckedThrowingContinuation { oldRequest = $0 }
            }
        }
        while oldRequest == nil { await Task.yield() }
        await state.loadWorks(page: 2) { response }
        oldRequest?.resume(returning: WorksResponse(works: [], pagination: WorksPagination(currentPage: 1, pageSize: 12, totalCount: 12)))
        await old.value
        #expect(state.works == [work.presentation])
        #expect(state.works.first?.id == .asmrOne(2) && state.currentPage == 2 && state.pagination?.totalCount == 36 && !state.isLoading)

        oldRequest = nil
        let failedOld = Task {
            await state.loadWorks(page: 1) {
                try await withCheckedThrowingContinuation { oldRequest = $0 }
            }
        }
        while oldRequest == nil { await Task.yield() }
        await state.loadWorks(page: 2) { response }
        oldRequest?.resume(throwing: URLError(.timedOut))
        await failedOld.value
        #expect(state.errorMessage == nil && state.currentPage == 2)

        await state.loadWorks(page: 3) { throw URLError(.notConnectedToInternet) }
        #expect(state.errorMessage == "网络未连接，请检查网络后重试" && state.works.first?.id == .asmrOne(2) && state.currentPage == 2 && state.requestedPage == 3)
        await state.loadWorks(page: state.requestedPage) { response }
        #expect(state.errorMessage == nil && !state.isLoading)

        oldRequest = nil
        let resetOld = Task {
            await state.loadWorks(page: 1) {
                try await withCheckedThrowingContinuation { oldRequest = $0 }
            }
        }
        while oldRequest == nil { await Task.yield() }
        state.reset()
        oldRequest?.resume(returning: response)
        await resetOld.value
        #expect(state.pagination == nil && state.works.isEmpty && state.currentPage == 1)
    }

    @Test func worksBrowserAndPlaylistCatalog() async throws {
        defer { HTTPStub.reset() }
        for mode in WorksMode.allCases {
            #expect(mode.id == mode.rawValue && !mode.title.isEmpty && !mode.systemImage.isEmpty)
            #expect(mode.requiresLogin == [.favorites, .playlists, .recommended].contains(mode))
        }
        let catalog = PlaylistCatalog(client: makeStubClient())
        let browser = WorksBrowserState(client: makeStubClient(), catalog: catalog)
        var lastPath = ""
        HTTPStub.respond = { request in
            lastPath = request.url!.path
            if lastPath.hasSuffix("get-playlists") { return (200, Self.playlistsJSON) }
            return (200, Self.worksJSON)
        }
        await browser.load(page: 1, token: nil, recommenderUUID: nil)
        #expect(lastPath.hasSuffix("/works") && browser.page.works.count == 1)
        #expect(browser.summaryText == "共 24 部")
        browser.filter.hasSubtitle = true
        browser.filter.order = .dlCount
        #expect(browser.summaryText == "有字幕 · 销量 降序 · 共 24 部")
        browser.filter = .default
        browser.mode = .popular
        await browser.reload(token: nil, recommenderUUID: nil)
        #expect(lastPath.hasSuffix("/popular"))
        #expect(browser.filterContext == .curated && browser.summaryText == "共 24 部")
        browser.filter.hasSubtitle = true
        #expect(browser.summaryText == "有字幕 · 共 24 部")
        browser.filter = .default
        browser.mode = .favorites
        await browser.reload(token: nil, recommenderUUID: nil)
        #expect(browser.page.errorMessage != nil)
        await browser.load(page: 1, token: "test", recommenderUUID: nil)
        #expect(lastPath.hasSuffix("/review"))
        #expect(browser.summaryText == "想听 · 标记时间 · 降序 · 共 24 部")
        browser.keyword = "hello"
        #expect(browser.filterContext == .works)
        await browser.reload(token: nil, recommenderUUID: nil)
        #expect(lastPath.hasSuffix("/search/hello"))
        #expect(browser.summaryText == "搜索：hello · 共 24 部")
        browser.keyword = ""
        browser.mode = .recommended
        await browser.reload(token: "test", recommenderUUID: nil)
        #expect(browser.page.errorMessage != nil && browser.filterContext == .curated)
        await browser.load(page: 1, token: "test", recommenderUUID: "uuid")
        #expect(lastPath.hasSuffix("/recommend-for-user"))
        #expect(browser.summaryText == "共 24 部")
        browser.mode = .playlists
        #expect(browser.filterContext == .playlists)
        await browser.reload(token: "test", recommenderUUID: nil)
        #expect(catalog.selectedID == "p1" && lastPath.hasSuffix("/get-playlist-works"))
        #expect(browser.summaryText == "睡前 · 24 个作品")
        _ = try await catalog.ensureSelection(token: "test")
        HTTPStub.respond = { request in
            if request.url!.path.hasSuffix("delete-playlist") { return (200, #"{"id":"p1"}"#) }
            return (200, Self.playlistJSON)
        }
        _ = try await catalog.save(id: nil, name: "睡前", privacy: 0, description: "", token: "test")
        _ = try await catalog.save(id: "p1", name: "睡前", privacy: 0, description: "", token: "test")
        #expect(catalog.playlists.count == 1 && catalog.selectedPlaylist?.id == "p1")
        try await catalog.delete(id: "p1", token: "test")
        #expect(catalog.playlists.isEmpty && catalog.selectedID == nil)
        HTTPStub.respond = { _ in (200, #"{"playlists":[],"pagination":{"currentPage":1,"pageSize":20,"totalCount":0}}"#) }
        do {
            _ = try await catalog.ensureSelection(token: "test")
            Issue.record("Empty catalog must report no playlists")
        } catch {
            #expect(error is ASMRClientError)
        }
        catalog.reset()
        #expect(catalog.selectedPlaylist == nil)
        await browser.load(page: 0, token: nil, recommenderUUID: nil)
        HTTPStub.respond = { _ in (500, "") }
        browser.mode = .latest
        await browser.reload(token: nil, recommenderUUID: nil)
        #expect(browser.page.errorMessage != nil && !browser.page.isLoading)

        // PlaylistCatalog supports pagination beyond 20 playlists with deduplication
        HTTPStub.respond = { request in
            let page = request.url?.query?.contains("page=2") == true ? 2 : 1
            let json = page == 1
                ? #"{"playlists":[{"id":"p1","name":"列表 1","privacy":0,"description":"","works_count":1,"exist":false}],"pagination":{"currentPage":1,"pageSize":1,"totalCount":2}}"#
                : #"{"playlists":[{"id":"p1","name":"列表 1","privacy":0,"description":"","works_count":1,"exist":false},{"id":"p2","name":"列表 2","privacy":0,"description":"","works_count":3,"exist":false}],"pagination":{"currentPage":2,"pageSize":1,"totalCount":2}}"#
            return (200, json)
        }
        catalog.reset()
        _ = try await catalog.ensureSelection(token: "test")
        #expect(catalog.playlists.map(\.id) == ["p1"])
        #expect(catalog.hasMore)
        try await catalog.loadMore(token: "test")
        #expect(catalog.playlists.map(\.id) == ["p1", "p2"])
        #expect(!catalog.hasMore)
    }

    @Test func worksBrowserReloadPreservesContentUntilResponseOrFailure() async throws {
        defer { HTTPStub.reset() }
        let catalog = PlaylistCatalog(client: makeStubClient())
        let browser = WorksBrowserState(client: makeStubClient(), catalog: catalog)

        HTTPStub.respond = { _ in (200, Self.worksJSON) }
        await browser.load(page: 1, token: nil, recommenderUUID: nil)
        #expect(browser.page.works.map(\.id) == [.asmrOne(1)])

        let gate = RequestGate()
        HTTPStub.hold = { gate.hold($0) }
        browser.mode = .popular
        let reloadTask = Task {
            await browser.reload(token: nil, recommenderUUID: nil)
        }
        try await waitUntil { gate.count == 1 }

        // While the mode reload is in flight, existing items must remain visible to avoid frame-1 collapse
        #expect(browser.page.isLoading)
        #expect(browser.page.works.map(\.id) == [.asmrOne(1)])

        gate.finish { _ in
            #"{"works":[{"id":2,"title":"热门","name":"Wisimi","has_subtitle":true,"tags":[],"vas":[]}],"pagination":{"currentPage":1,"pageSize":12,"totalCount":1}}"#
        }
        await reloadTask.value
        HTTPStub.hold = nil
        #expect(!browser.page.isLoading)
        #expect(browser.page.works.map(\.id) == [.asmrOne(2)])

        // When a mode switch reload fails (e.g. loginRequired or network error), stale items from the prior mode must clear
        browser.mode = .favorites
        await browser.reload(token: nil, recommenderUUID: nil)
        #expect(browser.page.errorMessage != nil)
        #expect(browser.page.works.isEmpty)
        #expect(browser.page.pagination == nil)

        // When pull-to-refresh (load page 1) interrupts an in-flight mode switch and fails, stale items still clear
        HTTPStub.respond = { _ in (200, Self.worksJSON) }
        browser.mode = .latest
        await browser.reload(token: nil, recommenderUUID: nil)
        #expect(browser.page.works.map(\.id) == [.asmrOne(1)])

        let gate2 = RequestGate()
        HTTPStub.hold = { gate2.hold($0) }
        browser.mode = .popular
        let switchedTask = Task { await browser.reload(token: nil, recommenderUUID: nil) }
        try await waitUntil { gate2.count == 1 }
        HTTPStub.hold = nil
        HTTPStub.respond = { _ in (500, "") }
        await browser.load(page: 1, token: nil, recommenderUUID: nil)
        await switchedTask.value
        #expect(browser.page.errorMessage != nil)
        #expect(browser.page.works.isEmpty)
        #expect(browser.page.pagination == nil)
    }

    @Test func worksBrowserSearchClearAndSubmitPreservesPageAndTagFilter() async throws {
        defer { HTTPStub.reset() }
        let catalog = PlaylistCatalog(client: makeStubClient())
        let browser = WorksBrowserState(client: makeStubClient(), catalog: catalog)

        var requests: [(path: String, page: String?)] = []
        HTTPStub.respond = { request in
            let url = request.url!
            let page = Self.queryItems(in: url)["page"]
            requests.append((path: url.path, page: page))
            let current = Int(page ?? "1") ?? 1
            let json = #"{"works":[{"id":\#(current),"title":"w\#(current)","name":"c","has_subtitle":true,"tags":[],"vas":[]}],"pagination":{"currentPage":\#(current),"pageSize":12,"totalCount":36}}"#
            return (200, json)
        }

        // Load page 2 with no active keyword
        await browser.load(page: 2, token: nil, recommenderUUID: nil)
        #expect(browser.page.currentPage == 2 && browser.keyword.isEmpty)
        let requestCountAtPage2 = requests.count

        // Clearing an uncommitted draft on page 2 must NOT reset page or hit network
        #expect(browser.clearSearchDraft() == .unchanged(searchText: ""))
        #expect(browser.submitSearchDraft("   ") == .unchanged(searchText: ""))
        #expect(browser.page.currentPage == 2 && requests.count == requestCountAtPage2)

        // Activate a structured tag filter, then clear an uncommitted draft -> tag filter survives
        #expect(browser.applySearchQuery("$tag:ASMR$") == .reload(searchText: ""))
        #expect(browser.keyword == "$tag:ASMR$")
        let parsedTag = try #require(WorksBrowserState.parsedStructuredKeyword(browser.keyword))
        #expect(parsedTag.prefixLabel == "标签" && parsedTag.value == "ASMR")
        #expect(browser.clearSearchDraft() == .unchanged(searchText: ""))
        #expect(browser.submitSearchDraft("  ") == .unchanged(searchText: ""))
        #expect(browser.keyword == "$tag:ASMR$")

        // Tapping the tag chip explicitly clears the active tag filter and requests reload
        #expect(browser.clearActiveKeyword() == .reload(searchText: ""))
        #expect(browser.keyword.isEmpty)

        // Active plain-text search clears and reloads when cleared or submitted empty
        #expect(browser.submitSearchDraft(" 雨声 ") == .reload(searchText: "雨声"))
        #expect(browser.keyword == "雨声")
        #expect(browser.clearSearchDraft() == .reload(searchText: ""))
        #expect(browser.keyword.isEmpty)

        #expect(browser.submitSearchDraft("耳语") == .reload(searchText: "耳语"))
        #expect(browser.submitSearchDraft("   ") == .reload(searchText: ""))
        #expect(browser.keyword.isEmpty)
    }

    @Test func worksBrowserStructuredQueryTrimmingAndSpecialCharacterURLSafety() async throws {
        defer { HTTPStub.reset() }
        let catalog = PlaylistCatalog(client: makeStubClient())
        let client = makeStubClient()
        let browser = WorksBrowserState(client: client, catalog: catalog)

        // quickFilterQuery unifies trimming, preserves '/', and falls back cleanly for '$'
        #expect(WorksBrowserState.quickFilterQuery(prefix: "va", name: "  声优A \n") == "$va:声优A$")
        #expect(WorksBrowserState.quickFilterQuery(prefix: "circle", name: "  \t\n ") == nil)
        #expect(WorksBrowserState.quickFilterQuery(prefix: "tag", name: " 耳かき/囁き ") == "$tag:耳かき/囁き$")
        #expect(WorksBrowserState.quickFilterQuery(prefix: "va", name: " A$B ") == "A B")
        #expect(WorksBrowserState.quickFilterQuery(prefix: "tag", name: "$tag:evil$") == "tag:evil")
        #expect(WorksBrowserState.quickFilterQuery(prefix: "circle", name: " $$$ \n ") == nil)
        #expect(WorksBrowserState.quickFilterQuery(prefix: "unknown", name: " 关键词 ") == "关键词")

        // Parsing trims inner whitespace, rejects blank inner values, and rejects extra '$' delimiters
        let trimmedParsed = try #require(WorksBrowserState.parsedStructuredKeyword("  $va:  声优A \n$  "))
        #expect(trimmedParsed.prefixLabel == "声优" && trimmedParsed.value == "声优A")
        #expect(WorksBrowserState.parsedStructuredKeyword("$va:   \n $") == nil)
        #expect(WorksBrowserState.parsedStructuredKeyword("$va:A$B$") == nil)
        #expect(WorksBrowserState.parsedStructuredKeyword("$tag:耳かき$ $va:声优$") == nil)
        #expect(WorksBrowserState.parsedStructuredKeyword("$unknown:值$") == nil)

        let slashParsed = try #require(WorksBrowserState.parsedStructuredKeyword("$tag:耳かき/囁き$"))
        #expect(slashParsed.prefixLabel == "标签" && slashParsed.value == "耳かき/囁き")

        // applySearchQuery normalizes whitespace inside structured tokens, strips invalid blank tokens, and falls back for '$'
        #expect(browser.applySearchQuery("$va:   \n $") == .unchanged(searchText: ""))
        #expect(browser.keyword.isEmpty)

        #expect(browser.applySearchQuery("  $va:  声优A \n$  ") == .reload(searchText: ""))
        #expect(browser.keyword == "$va:声优A$")

        #expect(browser.applySearchQuery("$circle:A$B$") == .reload(searchText: "A B"))
        #expect(browser.keyword == "A B")

        #expect(browser.applySearchQuery("$va:   \n $") == .reload(searchText: ""))
        #expect(browser.keyword.isEmpty)

        #expect(browser.applySearchQuery("$unknown:值$") == .reload(searchText: "$unknown:值$"))
        #expect(browser.keyword == "$unknown:值$")

        // searchURL / searchWorks encodes '$' and '/' cleanly in /search/ without path traversal or empty segments
        let queryURL = try client.searchURL(keyword: "A/B?x=1#y$z")
        let queryComponents = try #require(URLComponents(url: queryURL, resolvingAgainstBaseURL: false))
        #expect(queryComponents.percentEncodedPath == "/api/search/A%2FB%3Fx%3D1%23y%24z")
        #expect(Self.queryItems(in: queryURL).keys.sorted() == ["includeTranslationWorks", "order", "page", "sort", "subtitle"])

        var capturedURLs: [URL] = []
        HTTPStub.respond = { request in
            if let url = request.url {
                capturedURLs.append(url)
            }
            return (200, Self.worksJSON)
        }

        _ = try await client.searchWorks(keyword: "$tag:耳かき/囁き$")
        let slashURL = try #require(capturedURLs.last)
        let slashComponents = try #require(URLComponents(url: slashURL, resolvingAgainstBaseURL: false))
        #expect(slashComponents.percentEncodedPath == "/api/search/%24tag%3A%E8%80%B3%E3%81%8B%E3%81%8D%2F%E5%9B%81%E3%81%8D%24")

        _ = try await client.searchWorks(keyword: "..")
        let dotDotURL = try #require(capturedURLs.last)
        let dotDotComponents = try #require(URLComponents(url: dotDotURL, resolvingAgainstBaseURL: false))
        #expect(dotDotComponents.percentEncodedPath == "/api/search/%2E%2E")

        await #expect(throws: ASMRClientError.invalidURL) {
            _ = try await client.searchWorks(keyword: "   \n ")
        }
    }

    @Test func scrollsToTopConfiguratorIsolatesActiveScrollView() async throws {
        struct DualScrollHarness: View {
            var isSecondActive: Bool
            var body: some View {
                ZStack {
                    ScrollView {
                        VStack {
                            Color.clear.frame(height: 1200)
                        }
                        .background { ScrollsToTopConfigurator(isEnabled: !isSecondActive) }
                    }
                    .opacity(isSecondActive ? 0 : 1)

                    ScrollView {
                        VStack {
                            Color.clear.frame(height: 1200)
                        }
                        .background { ScrollsToTopConfigurator(isEnabled: isSecondActive) }
                    }
                    .opacity(isSecondActive ? 1 : 0)
                }
            }
        }

        func collectScrollViews(in root: UIView) -> [UIScrollView] {
            var result: [UIScrollView] = []
            if let sv = root as? UIScrollView { result.append(sv) }
            for child in root.subviews { result.append(contentsOf: collectScrollViews(in: child)) }
            return result
        }

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let host = UIHostingController(rootView: DualScrollHarness(isSecondActive: false))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        try await waitUntil { collectScrollViews(in: host.view).count == 2 }

        let scrollViews = collectScrollViews(in: host.view)
        #expect(scrollViews[0].scrollsToTop == true)
        #expect(scrollViews[1].scrollsToTop == false)

        host.rootView = DualScrollHarness(isSecondActive: true)
        host.view.layoutIfNeeded()
        try await waitUntil { scrollViews[0].scrollsToTop == false && scrollViews[1].scrollsToTop == true }
        #expect(scrollViews[0].scrollsToTop == false)
        #expect(scrollViews[1].scrollsToTop == true)
        window.isHidden = true
    }

    @Test func workDetailPageState() async {
        defer { HTTPStub.reset() }
        let detail = WorkDetailPageState(client: makeStubClient())
        HTTPStub.respond = { request in
            (200, request.url!.path.contains("/tracks/") ? #"[{"type":"folder","title":"root","hash":"root","children":[]}]"# : Self.workJSON)
        }
        await detail.load(workID: 1, token: nil)
        #expect(detail.work?.id == 1 && detail.currentPath.first?.id == "root" && !detail.isLoading)
        detail.isPathMenuExpanded = true
        await detail.load(workID: 1, token: nil, force: true)
        #expect(detail.currentPath.first?.id == "root" && detail.isPathMenuExpanded)
        HTTPStub.respond = { _ in throw URLError(.notConnectedToInternet) }
        await detail.load(workID: 1, token: nil)
        #expect(detail.errorMessage == nil)
        await detail.load(workID: 1, token: nil, force: true)
        #expect(detail.errorMessage != nil && detail.work?.id == 1)
        await detail.mark(.listening, token: "test")
        #expect(detail.markMessage != nil && !detail.isUpdatingMark)
        var reviewMethods: [String] = []
        var markPayload: [String: Any]?
        var deleteQuery: [String: String]?
        HTTPStub.respond = { request in
            if request.url!.path.hasSuffix("/review") {
                reviewMethods.append(request.httpMethod ?? "")
                if request.httpMethod == "PUT" {
                    markPayload = try Self.requestBody(request)
                } else if request.httpMethod == "DELETE" {
                    deleteQuery = Self.queryItems(in: request.url!)
                }
                return (200, "{}")
            }
            return (200, request.url!.path.contains("/tracks/") ? "[]" : Self.workJSON)
        }
        await detail.mark(.listening, token: "test")
        #expect(detail.markMessage == nil)
        #expect(markPayload?["work_id"] as? Int == 1)
        #expect(markPayload?["progress"] as? String == "listening")
        await detail.mark(nil, token: "test")
        #expect(detail.markMessage == nil)
        #expect(reviewMethods == ["PUT", "DELETE"])
        #expect(deleteQuery?["work_id"] == "1")
        await detail.load(workID: 2, token: nil, force: true)
        #expect(detail.currentPath.isEmpty && !detail.isPathMenuExpanded)
    }

    @Test func playlistMembershipState() async throws {
        defer { HTTPStub.reset() }
        let state = PlaylistMembershipState(workID: 1, client: makeStubClient())
        HTTPStub.respond = { _ in (200, Self.membershipJSON(page: 1)) }
        await state.load(page: 1, token: "test")
        #expect(state.playlists.first?.id == "p1" && state.pagination?.totalPages == 2 && !state.isLoading)

        HTTPStub.respond = { _ in (200, Self.mutationJSON) }
        await state.toggle(state.playlists[0], token: "test")
        #expect(state.playlists[0].exist && state.playlists[0].worksCount == 3 && state.updatingIDs.isEmpty)
        HTTPStub.respond = { _ in throw URLError(.notConnectedToInternet) }
        await state.toggle(state.playlists[0], token: "test")
        #expect(state.playlists[0].exist && state.playlists[0].worksCount == 3)
        #expect(state.errorMessage == URLError(.notConnectedToInternet).userFacingMessage)
        let decodingFailure = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "bad"))
        #expect(decodingFailure.userFacingMessage == "服务器返回的数据无法识别，请稍后重试")

        // ASMRClient preserves HTTP status: 401 vs 500 produce distinct messages
        HTTPStub.respond = { _ in (401, "{}") }
        do {
            _ = try await makeStubClient().fetchFavorites(page: 1, token: "expired")
            Issue.record("Expected 401 error")
        } catch {
            #expect(error.localizedDescription.contains("登录"))
        }
        HTTPStub.respond = { _ in (503, "{}") }
        do {
            _ = try await makeStubClient().fetchWorks(page: 1)
            Issue.record("Expected 503 error")
        } catch {
            #expect(error.localizedDescription.contains("503"))
        }
        HTTPStub.respond = { _ in (200, Self.mutationJSON) }
        await state.toggle(state.playlists[0], token: "test")
        #expect(!state.playlists[0].exist && state.errorMessage == nil)

        HTTPStub.respond = { _ in throw URLError(.timedOut) }
        await state.load(page: 2, token: "test")
        #expect(state.errorMessage != nil && state.currentPage == 1 && state.playlists.first?.id == "p1" && !state.isLoading)

        let gate = RequestGate()
        HTTPStub.hold = { gate.hold($0) }
        let cancelled = PlaylistMembershipState(workID: 1, client: makeStubClient())
        let load = Task { await cancelled.load(page: 1, token: "test") }
        try await waitUntil { gate.count > 0 }
        load.cancel()
        await load.value
        #expect(cancelled.errorMessage == nil && !cancelled.isLoading && cancelled.playlists.isEmpty)
        gate.finish { _ in "" }

        let racing = PlaylistMembershipState(workID: 1, client: makeStubClient())
        let first = Task { await racing.load(page: 1, token: "test") }
        try await waitUntil { gate.count == 1 }
        let second = Task { await racing.load(page: 2, token: "test") }
        try await waitUntil { gate.count == 2 }
        gate.finish { request in
            Self.membershipJSON(page: request.url!.query?.contains("page=2") == true ? 2 : 1)
        }
        await first.value
        await second.value
        #expect(racing.currentPage == 2 && racing.playlists.first?.id == "p2" && !racing.isLoading)
        HTTPStub.hold = nil

        var mutations = 0
        let busy = PlaylistMembershipState(workID: 1, client: makeStubClient())
        HTTPStub.respond = { _ in (200, Self.membershipJSON(page: 1)) }
        await busy.load(page: 1, token: "test")
        HTTPStub.hold = { gate.hold($0) }
        let playlist = busy.playlists[0]
        let toggling = Task { await busy.toggle(playlist, token: "test") }
        try await waitUntil { gate.count == 1 }
        await busy.toggle(playlist, token: "test")
        mutations = gate.count
        gate.finish { _ in Self.mutationJSON }
        await toggling.value
        #expect(mutations == 1 && busy.playlists[0].exist)

        let cancelledToggle = Task { await busy.toggle(busy.playlists[0], token: "test") }
        try await waitUntil { gate.count == 1 }
        #expect(!busy.playlists[0].exist && busy.playlists[0].worksCount == 2 && busy.updatingIDs == [playlist.id])
        cancelledToggle.cancel()
        await cancelledToggle.value
        #expect(busy.playlists[0].exist && busy.playlists[0].worksCount == 3)
        #expect(busy.updatingIDs.isEmpty && busy.errorMessage == nil)
        gate.finish { _ in Self.mutationJSON }
        HTTPStub.hold = nil
    }

    @Test func similarWorksState() async throws {
        defer { HTTPStub.reset() }
        let state = SimilarWorksState(workID: 1, client: makeStubClient())
        var pages: [Int] = []
        var fail = false
        HTTPStub.respond = { request in
            #expect(request.url!.path.hasSuffix("recommender/item-neighbors"))
            #expect(request.httpMethod == "POST" && request.value(forHTTPHeaderField: "Authorization") == nil)
            #expect(request.value(forHTTPHeaderField: "User-Agent") == "Wisimi/1.0")
            let body = try Self.requestBody(request)
            #expect(body["itemId"] as? String == "1" && body["keyword"] as? String == "")
            #expect((body["localSubtitledWorks"] as? [Int]) == [] && (body["withPlaylistStatus"] as? [Int]) == [])
            let page = body["page"] as! Int
            pages.append(page)
            if fail { throw URLError(.notConnectedToInternet) }
            return (200, Self.similarResponse(page: page, ids: page == 1 ? [1, 2, 2, 3, 4, 5, 6] : page == 2 ? [3, 7, 7] : []))
        }
        #expect(!state.shouldShowSection)
        await state.loadPage(0)
        await state.loadPage(2)
        #expect(pages.isEmpty)
        await state.loadIfNeeded()
        #expect(state.page.works.map(\.id) == [.asmrOne(2), .asmrOne(3), .asmrOne(4), .asmrOne(5), .asmrOne(6)])
        #expect(state.displayedWorks.map(\.id) == [.asmrOne(2), .asmrOne(3), .asmrOne(4), .asmrOne(5)] && state.shouldShowSection)
        state.isExpanded = true
        #expect(state.displayedWorks.count == 5)
        await state.loadIfNeeded()
        await state.loadPage(1)
        #expect(pages == [1])
        fail = true
        await state.loadPage(2)
        #expect(state.page.errorMessage != nil && state.page.works.count == 5 && state.page.currentPage == 1)
        fail = false
        await state.retry()
        #expect(pages == [1, 2, 2] && state.page.works.map(\.id) == [.asmrOne(3), .asmrOne(7)] && state.page.currentPage == 2)
        #expect(state.page.errorMessage == nil && !state.isRetrying)
        state.isExpanded = false
        #expect(state.displayedWorks.map(\.id) == [.asmrOne(2), .asmrOne(3), .asmrOne(4), .asmrOne(5)])
        state.isExpanded = true
        #expect(state.displayedWorks.map(\.id) == [.asmrOne(3), .asmrOne(7)])
        await state.loadPage(1)
        #expect(state.page.works.map(\.id) == [.asmrOne(2), .asmrOne(3), .asmrOne(4), .asmrOne(5), .asmrOne(6)])
        await state.loadPage(3)
        #expect(state.page.works.isEmpty && state.shouldShowSection && state.page.currentPage == 3)
        await state.loadPage(4)
        #expect(pages == [1, 2, 2, 1, 3])

        let empty = SimilarWorksState(workID: 1, client: makeStubClient())
        HTTPStub.respond = { _ in (200, Self.similarResponse(page: 1, ids: [], total: 0)) }
        await empty.loadIfNeeded()
        #expect(!empty.shouldShowSection && empty.page.pagination != nil)

        let failed = SimilarWorksState(workID: 1, client: makeStubClient())
        HTTPStub.respond = { _ in (500, "") }
        await failed.loadIfNeeded()
        #expect(failed.shouldShowSection && failed.page.errorMessage != nil)

        let gate = RequestGate()
        HTTPStub.hold = { gate.hold($0) }
        let retrying = Task { await failed.retry() }
        try await waitUntil { gate.count == 1 }
        #expect(failed.shouldShowSection && failed.isRetrying && failed.page.errorMessage == nil)
        await failed.retry()
        await failed.loadIfNeeded()
        #expect(gate.count == 1)
        gate.finish { _ in Self.similarResponse(page: 1, ids: [2]) }
        await retrying.value
        #expect(failed.displayedWorks.count == 1 && !failed.isRetrying)
        HTTPStub.hold = nil

        HTTPStub.respond = { _ in (200, Self.similarResponse(page: 1, ids: [2])) }
        let abandoned = SimilarWorksState(workID: 1, client: makeStubClient())
        await abandoned.loadIfNeeded()
        HTTPStub.hold = { gate.hold($0) }
        let paging = Task { await abandoned.loadPage(2) }
        try await waitUntil { gate.count == 1 }
        paging.cancel()
        await paging.value
        gate.finish { _ in Self.similarResponse(page: 2, ids: [99]) }
        #expect(abandoned.page.works.map(\.id) == [.asmrOne(2)] && abandoned.page.currentPage == 1 && abandoned.page.errorMessage == nil)
        HTTPStub.hold = nil
        HTTPStub.respond = { _ in (200, Self.similarResponse(page: 2, ids: [3])) }
        await abandoned.retry()
        #expect(abandoned.page.works.map(\.id) == [.asmrOne(3)] && abandoned.previewWorks.map(\.id) == [.asmrOne(2)])
        let preCancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await abandoned.loadPage(3)
        }
        await preCancelled.value
        #expect(abandoned.page.currentPage == 2)
    }

    @Test func detailAndCatalogRequestRaces() async throws {
        defer { HTTPStub.reset() }
        let gate = RequestGate()
        HTTPStub.hold = { request in request.request.url!.path.contains("/1") ? gate.hold(request) : false }
        HTTPStub.respond = { request in (200, request.url!.path.contains("/tracks/") ? "[]" : Self.workJSON.replacingOccurrences(of: "\"id\":1", with: "\"id\":2")) }
        let detail = WorkDetailPageState(client: makeStubClient())
        let old = Task { await detail.load(workID: 1, token: nil) }
        try await waitUntil { gate.count >= 2 }
        await detail.load(workID: 2, token: nil)
        gate.finish { request in request.url!.path.contains("/tracks/") ? "[]" : Self.workJSON }
        await old.value
        #expect(detail.work?.id == 2 && detail.errorMessage == nil && !detail.isLoading)
        HTTPStub.hold = nil

        HTTPStub.respond = { request in (200, request.url!.path.contains("/tracks/") ? "[]" : Self.workJSON) }
        let marked = WorkDetailPageState(client: makeStubClient())
        await marked.load(workID: 1, token: "test")
        HTTPStub.hold = { request in request.request.url!.path.hasSuffix("/review") ? gate.hold(request) : false }
        let marking = Task { await marked.mark(.listening, token: "test") }
        try await waitUntil { gate.count > 0 }
        await marked.load(workID: 1, token: "test", force: true)
        HTTPStub.respond = { _ in (200, Self.workJSON.replacingOccurrences(of: "\"tags\":[]", with: "\"progress\":\"listening\",\"tags\":[]")) }
        gate.finish { _ in "{}" }
        await marking.value
        #expect(marked.work?.progress == .listening)
        HTTPStub.hold = nil

        HTTPStub.hold = { gate.hold($0) }
        let staleRefresh = Task { await marked.load(workID: 1, token: "test", force: true) }
        try await waitUntil { gate.count >= 2 }
        HTTPStub.hold = nil
        await marked.mark(.listening, token: "test")
        gate.finish { request in request.url!.path.contains("/tracks/") ? "[]" : Self.workJSON }
        await staleRefresh.value
        #expect(marked.work?.progress == .listening)

        HTTPStub.hold = { request in request.request.url!.path.hasSuffix("/review") ? gate.hold(request) : false }
        let oldAccountMark = Task { await marked.mark(.listening, token: "test") }
        try await waitUntil { gate.count > 0 }
        HTTPStub.respond = { request in (200, request.url!.path.contains("/tracks/") ? "[]" : Self.workJSON) }
        await marked.load(workID: 1, token: nil, force: true)
        HTTPStub.respond = { _ in (200, Self.workJSON.replacingOccurrences(of: "\"tags\":[]", with: "\"progress\":\"listening\",\"tags\":[]")) }
        gate.finish { _ in "{}" }
        await oldAccountMark.value
        #expect(marked.work?.progress == nil)
        HTTPStub.hold = nil

        HTTPStub.hold = { gate.hold($0) }
        let catalog = PlaylistCatalog(client: makeStubClient())
        let save = Task { try await catalog.save(id: nil, name: "old-user", privacy: 0, description: "", token: "test") }
        try await waitUntil { gate.count > 0 }
        catalog.reset()
        gate.finish { _ in Self.playlistJSON }
        do {
            _ = try await save.value
            Issue.record("Logout must invalidate pending catalog edits")
        } catch is CancellationError {}
        #expect(catalog.playlists.isEmpty)
        HTTPStub.hold = nil
    }

    @Test func playbackSnapshotStoreAndTrackBrowserSupport() throws {
        let suiteName = "Wisimi.snapshot-test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PlaybackSnapshotStore(defaults: defaults)
        #expect(store.load() == nil)

        defaults.set(Data("{broken".utf8), forKey: PlaybackSnapshot.storageKey)
        #expect(store.load() == nil)

        let workID = UUID()
        let snapshot = PlaybackSnapshot(
            workID: nil,
            localWorkID: workID,
            trackID: "track-1",
            position: 42.5,
            workTitle: "测试作品",
            circleName: "测试社团",
            coverURL: nil
        )
        store.save(snapshot)
        let loaded = try #require(store.load())
        #expect(loaded.snapshot.localWorkID == workID)
        #expect(loaded.snapshot.trackID == "track-1")
        #expect(loaded.snapshot.position == 42.5)
        #expect(store.hasUnchangedData(loaded.rawData))

        store.clearIfMatchesLocalWork(workID, trackID: "other-track")
        #expect(store.load() != nil)
        store.clearIfMatchesLocalWork(workID, trackID: "track-1")
        #expect(store.load() == nil)

        store.save(snapshot)
        store.clearIfMatchesLocalWork(workID, trackID: nil)
        #expect(store.load() == nil)

        let audioJSON = #"{"type":"audio","title":"01.mp3","hash":"t1","mediaStreamUrl":"https://example.com/01.mp3","mediaDownloadUrl":"https://example.com/01.mp3"}"#
        let track = try JSONDecoder().decode(TrackNode.self, from: Data(audioJSON.utf8))
        let folderJSON = #"{"type":"folder","title":"Disc 1","hash":"f1","children":[\#(audioJSON)]}"#
        let folder = try JSONDecoder().decode(TrackNode.self, from: Data(folderJSON.utf8))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("wisimi-tb-\(UUID().uuidString)")
        defer {
            HTTPStub.reset()
            try? FileManager.default.removeItem(at: directory)
        }
        HTTPStub.respond = { _ in (404, "") }
        let stubConfig = URLSessionConfiguration.ephemeral
        stubConfig.protocolClasses = [HTTPStub.self]
        let downloads = DownloadStore(directory: directory, configuration: stubConfig)
        defer { downloads.closeForCheck() }
        let aiStore = AISubtitleStore(
            queueURL: directory.appendingPathComponent("queue.json"),
            library: nil,
            preferences: nil
        )
        let support = TrackBrowserSupport(
            tracks: [folder],
            currentPath: [folder],
            onlineWork: nil,
            localWorkID: workID,
            downloadManagedWorkID: nil,
            downloads: downloads,
            aiSubtitles: aiStore
        )
        #expect(support.isSingleRootFolder)
        #expect(support.currentTitle == "Disc 1")
        #expect(support.visiblePath.map(\.title) == ["Disc 1"])
        #expect(support.playableItems.map(\.id) == [track.id])
        #expect(support.selectableFiles(in: [folder]).isEmpty)

        let failedEntry = DownloadEntry(
            id: UUID(),
            key: "k1",
            workID: 1,
            localWorkID: workID,
            trackID: track.id,
            track: track,
            relativePath: "01.mp3",
            state: .failed
        )
        let missingCompletedEntry = DownloadEntry(
            id: UUID(),
            key: "k2",
            workID: 1,
            localWorkID: workID,
            trackID: track.id,
            track: track,
            relativePath: "01.mp3",
            state: .completed
        )
        let failedAction = TrackTransferAction(entry: failedEntry, downloads: downloads)
        let missingAction = TrackTransferAction(entry: missingCompletedEntry, downloads: downloads)
        #expect(failedAction?.shortTitle == "重试" && failedAction?.kind == .retry)
        #expect(missingAction?.shortTitle == "重试" && missingAction?.kind == .retry)

        let downloadedDir = directory.appendingPathComponent(workID.uuidString).appendingPathComponent("files")
        try FileManager.default.createDirectory(at: downloadedDir, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: downloadedDir.appendingPathComponent("01.mp3"))
        let completedEntry = DownloadEntry(
            id: UUID(),
            key: DownloadStore.key(for: track, workID: 1),
            workID: 1,
            localWorkID: workID,
            trackID: track.id,
            track: track,
            relativePath: "01.mp3",
            state: .completed
        )
        downloads.entries = [completedEntry]
        aiStore.jobs = [
            AISubtitleJob(
                id: UUID(),
                localWorkID: workID,
                workTitle: "测试作品",
                trackID: track.id,
                trackKey: AISubtitleKey.trackKey(for: track),
                trackTitle: track.title,
                audioURLString: "https://example.com/01.mp3",
                existingSubtitleURLString: nil,
                duration: 30,
                mode: .transcribeAudio,
                sourceLanguage: .japanese,
                translateToChinese: true,
                asrEngine: .appleOffline,
                multimodalOptions: .default,
                translationEngine: .cloudAI,
                translationOptions: .default,
                status: .queued,
                pauseReason: nil,
                progress: 0,
                stageDetail: nil,
                errorMessage: nil,
                degradedCueCount: 0,
                hasIntermediateTranscript: false,
                createdAt: Date()
            )
        ]
        let managedSupport = TrackBrowserSupport(
            tracks: [folder],
            currentPath: [folder],
            onlineWork: nil,
            localWorkID: workID,
            downloadManagedWorkID: workID,
            downloads: downloads,
            aiSubtitles: aiStore
        )
        #expect(managedSupport.rowStatus(for: track)?.title == "等待中")

        let imageNode = try JSONDecoder().decode(
            TrackNode.self,
            from: Data(#"{"type":"image","title":"cover.jpg","hash":"img1","mediaDownloadUrl":"https://example.com/cover.jpg"}"#.utf8)
        )
        let textNode = try JSONDecoder().decode(
            TrackNode.self,
            from: Data(#"{"type":"text","title":"readme.txt","hash":"txt1","mediaDownloadUrl":"https://example.com/readme.txt"}"#.utf8)
        )
        let vttNode = try JSONDecoder().decode(
            TrackNode.self,
            from: Data(#"{"type":"text","title":"01.vtt","hash":"vtt1","mediaDownloadUrl":"https://example.com/01.vtt"}"#.utf8)
        )
        let secondAudio = try JSONDecoder().decode(
            TrackNode.self,
            from: Data(#"{"type":"audio","title":"02.mp3","hash":"t2","mediaStreamUrl":"https://example.com/02.mp3","mediaDownloadUrl":"https://example.com/02.mp3"}"#.utf8)
        )
        let workDetail = try JSONDecoder().decode(WorkDetail.self, from: Data(Self.workJSON.utf8))
        let multiFolder = try JSONDecoder().decode(
            TrackNode.self,
            from: Data(#"{"type":"folder","title":"Bonus","hash":"f2","children":[]}"#.utf8)
        )

        var onlineSupport = TrackBrowserSupport(
            tracks: [folder, multiFolder, imageNode, textNode, vttNode, secondAudio],
            currentPath: [],
            onlineWork: workDetail,
            localWorkID: nil,
            downloadManagedWorkID: nil,
            downloads: downloads,
            aiSubtitles: aiStore
        )
        #expect(!onlineSupport.isSingleRootFolder)
        #expect(onlineSupport.currentPathID == "root")
        #expect(onlineSupport.visiblePath.map(\.title) == ["/"])
        #expect(onlineSupport.itemRows.count == 6)
        #expect(onlineSupport.isAlreadyDownloaded(track))
        #expect(!onlineSupport.isAlreadyDownloaded(secondAudio))

        onlineSupport = TrackBrowserSupport(
            tracks: [folder, multiFolder, imageNode, textNode, vttNode, secondAudio],
            currentPath: [folder],
            onlineWork: workDetail,
            localWorkID: nil,
            downloadManagedWorkID: nil,
            downloads: downloads,
            aiSubtitles: aiStore
        )
        #expect(onlineSupport.currentPathID == "0-f1")
        #expect(onlineSupport.visiblePath.map(\.title) == ["/", "Disc 1"])

        var onlineSelection: Set<String> = []
        onlineSupport.toggleSelection([imageNode, textNode, secondAudio], selection: &onlineSelection)
        #expect(onlineSupport.selectedFiles(selection: onlineSelection).count == 3)

        var managedSelection: Set<String> = [completedEntry.id.uuidString]
        #expect(managedSupport.selectedEntries(selection: managedSelection).count == 1)
        managedSupport.toggleSelection([folder], selection: &managedSelection)
        #expect(managedSelection.isEmpty)

        let downloadingEntry = DownloadEntry(
            id: UUID(), key: DownloadStore.key(for: secondAudio, workID: 1),
            workID: 1, localWorkID: workID, trackID: secondAudio.id, track: secondAudio,
            relativePath: "02.mp3", state: .downloading, received: 50, expected: 100
        )
        let pausedEntry = DownloadEntry(
            id: UUID(), key: DownloadStore.key(for: imageNode, workID: 1),
            workID: 1, localWorkID: workID, trackID: imageNode.id, track: imageNode,
            relativePath: "cover.jpg", state: .paused
        )
        let missingRemoteEntry = DownloadEntry(
            id: UUID(), key: DownloadStore.key(for: textNode, workID: 1),
            workID: 1, localWorkID: workID, trackID: textNode.id, track: textNode,
            relativePath: "readme.txt", state: .completed
        )
        let failedRemoteEntry = DownloadEntry(
            id: UUID(), key: DownloadStore.key(for: vttNode, workID: 1),
            workID: 1, localWorkID: workID, trackID: vttNode.id, track: vttNode,
            relativePath: "01.vtt", state: .failed, error: "net"
        )
        downloads.entries = [completedEntry, downloadingEntry, pausedEntry, missingRemoteEntry, failedRemoteEntry]

        #expect(onlineSupport.rowStatus(for: track)?.title == "已下载")
        #expect(onlineSupport.rowStatus(for: secondAudio)?.title == "下载中 50%")
        #expect(onlineSupport.rowStatus(for: imageNode)?.title == "已暂停")
        #expect(onlineSupport.rowStatus(for: textNode)?.title == "文件缺失")
        #expect(onlineSupport.rowStatus(for: vttNode)?.title == "失败")
        #expect(managedSupport.rowStatus(for: secondAudio)?.tone == .active)
        #expect(managedSupport.rowStatus(for: imageNode)?.tone == .neutral)
        #expect(managedSupport.rowStatus(for: textNode)?.tone == .failed)
        #expect(managedSupport.rowStatus(for: vttNode)?.tone == .failed)

        #expect(TrackTransferAction(entry: completedEntry, downloads: downloads) == nil)
        let pauseAction = try #require(TrackTransferAction(entry: downloadingEntry, downloads: downloads))
        #expect(pauseAction.kind == .pause && pauseAction.shortTitle == "暂停" && pauseAction.symbol == "pause")
        pauseAction.perform()
        #expect(downloads.entries[1].state == .paused)

        let resumeAction = try #require(TrackTransferAction(entry: pausedEntry, downloads: downloads))
        #expect(resumeAction.kind == .resume && resumeAction.shortTitle == "继续" && resumeAction.symbol == "play")
        resumeAction.perform()
        #expect(downloads.entries[2].state == .downloading)

        let imagePreview = onlineSupport.preview(
            for: TrackDisplayItem(id: "img", node: imageNode),
            localEntry: nil
        )
        let textPreview = onlineSupport.preview(
            for: TrackDisplayItem(id: "txt", node: textNode),
            localEntry: nil
        )
        let audioPreview = onlineSupport.preview(
            for: TrackDisplayItem(id: "aud", node: secondAudio),
            localEntry: nil
        )
        #expect(imagePreview?.id == "image-img")
        #expect(textPreview?.id == "text-txt")
        #expect(audioPreview == nil)

        let expectedManagedStatuses: [(AISubtitleJobStatus, String?, TrackRowActivityStatus.Tone?)] = [
            (.transcribing, "识别中 0%", .active),
            (.paused, "已暂停", .neutral),
            (.failed, "生成失败", .failed),
            (.completed, nil, nil)
        ]
        for (status, expectedTitle, expectedTone) in expectedManagedStatuses {
            aiStore.jobs[0].status = status
            let statusResult = managedSupport.rowStatus(for: track)
            #expect(statusResult?.title == expectedTitle)
            #expect(statusResult?.tone == expectedTone)
        }
        let localOnlySupport = TrackBrowserSupport(
            tracks: [track, vttNode, secondAudio],
            currentPath: [],
            onlineWork: nil,
            localWorkID: workID,
            downloadManagedWorkID: nil,
            downloads: downloads,
            aiSubtitles: aiStore
        )
        aiStore.jobs[0].status = .paused
        let pausedAIStatus = localOnlySupport.rowStatus(for: track)
        #expect(pausedAIStatus?.title == "已暂停")
        #expect(pausedAIStatus?.tone == .neutral)
        aiStore.jobs[0].status = .failed
        aiStore.jobs[0].errorMessage = "识别失败"
        let failedAIStatus = localOnlySupport.rowStatus(for: track)
        #expect(failedAIStatus?.title == "生成失败")
        #expect(failedAIStatus?.tone == .failed)
        #expect(failedAIStatus?.errorMessage == "识别失败")
        aiStore.jobs[0].status = .completed
        #expect(localOnlySupport.rowStatus(for: track) == nil)
        #expect(localOnlySupport.selectableFiles(in: [track]).isEmpty)
        #expect(localOnlySupport.subtitleBadge(for: track) == "原配字幕")
        #expect(localOnlySupport.subtitleBadge(for: secondAudio) == nil)
        aiStore.recordsByWork[workID] = [
            AISubtitleKey.trackKey(for: track): AISubtitleTrackRecord(
                trackKey: AISubtitleKey.trackKey(for: track),
                trackTitle: track.title,
                fileName: "01.vtt",
                bilingual: true,
                source: .asr,
                languageCode: "ja",
                degradedCueCount: 0,
                updatedAt: Date()
            )
        ]
        #expect(localOnlySupport.subtitleBadge(for: track) == "AI 双语")

        aiStore.jobs = [
            AISubtitleJob(
                id: UUID(),
                localWorkID: workID,
                workTitle: "Work",
                trackID: secondAudio.id,
                trackKey: AISubtitleKey.trackKey(for: secondAudio),
                trackTitle: secondAudio.title,
                audioURLString: "file:///tmp/02.mp3",
                existingSubtitleURLString: nil,
                duration: 60,
                mode: .transcribeAudio,
                sourceLanguage: .japanese,
                translateToChinese: true,
                asrEngine: .cloudAI,
                translationEngine: .cloudAI,
                status: .transcribing,
                progress: 0.42,
                stageDetail: "第 2/5 片",
                errorMessage: nil,
                degradedCueCount: 0,
                hasIntermediateTranscript: false,
                createdAt: Date()
            )
        ]
        let rowStatus = localOnlySupport.rowStatus(for: secondAudio)
        #expect(rowStatus?.title == "听译中 42%")
        #expect(rowStatus?.progressAccessibilityLabel == "AI 字幕生成进度")
        #expect(Int64(0).formattedFileSize == "0 KB")
        #expect(Int64(-10).formattedFileSize == "0 KB")
        #expect(!Int64(1024).formattedFileSize.localizedCaseInsensitiveContains("zero"))
    }

    @Test func perWorkProgressStorePersistenceAndCorruptionRecovery() throws {
        let suiteName = "Wisimi.work-progress-store.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PlaybackSnapshotStore(defaults: defaults, key: "snap")
        let localID = UUID()
        #expect(store.workProgress(onlineWorkID: 77, localWorkID: localID) == nil)
        store.clearWorkProgress(onlineWorkID: 77, localWorkID: localID)

        // Too short (<5s) or too close to end (<5s left) should not create a resume point
        store.saveWorkProgress(onlineWorkID: 77, localWorkID: nil, trackID: "t1", trackTitle: "01.mp3", position: 4.5, duration: 120)
        store.saveWorkProgress(onlineWorkID: 77, localWorkID: nil, trackID: "t1", trackTitle: "01.mp3", position: 116, duration: 120)
        #expect(store.workProgress(onlineWorkID: 77, localWorkID: nil) == nil)

        // Valid resume persists across store reload and resolves across local/online aliases
        store.saveWorkProgress(onlineWorkID: nil, localWorkID: localID, trackID: "local-t1", trackTitle: "01.mp3", position: 65, duration: 300)
        let revisionAfterSave = store.workProgressRevision
        #expect(revisionAfterSave > 0)

        let reloaded = PlaybackSnapshotStore(defaults: defaults, key: "snap")
        let loadedLocal = try #require(reloaded.workProgress(onlineWorkID: nil, localWorkID: localID))
        #expect(loadedLocal.position == 65)

        // Linking onlineWorkID canonicalizes and remains reachable by either ID
        reloaded.saveWorkProgress(onlineWorkID: 77, localWorkID: localID, trackID: "api-t2", trackTitle: "02.mp3", position: 90, duration: 400)
        #expect(reloaded.workProgress(onlineWorkID: 77, localWorkID: nil)?.trackID == "api-t2")
        #expect(reloaded.workProgress(onlineWorkID: nil, localWorkID: localID)?.trackID == "api-t2")

        // Non-matching track deletion leaves progress intact; matching deletion clears it
        reloaded.clearWorkProgressIfMatches(localWorkID: localID, onlineWorkID: 77, trackID: "other")
        #expect(reloaded.workProgress(onlineWorkID: 77, localWorkID: nil) != nil)
        reloaded.clearWorkProgressIfMatches(localWorkID: localID, onlineWorkID: 77, trackID: "api-t2")
        #expect(reloaded.workProgress(onlineWorkID: 77, localWorkID: nil) == nil)

        // Corrupted JSON blob clears cleanly and returns nil
        defaults.set(Data("{corrupted".utf8), forKey: "snap.workProgress")
        let freshAfterCorruption = PlaybackSnapshotStore(defaults: defaults, key: "snap")
        #expect(freshAfterCorruption.workProgress(onlineWorkID: 77, localWorkID: localID) == nil)
        #expect(defaults.data(forKey: "snap.workProgress") == nil)
    }

    @Test func worksFilterContextIsolationAndRestoration() async throws {
        defer { HTTPStub.reset() }
        let twoPlaylistsJSON = #"{"playlists":[{"id":"p1","name":"列表一","privacy":0,"description":"","works_count":2},{"id":"p2","name":"列表二","privacy":0,"description":"","works_count":5}],"pagination":{"currentPage":1,"pageSize":20,"totalCount":2}}"#
        let catalog = PlaylistCatalog(client: makeStubClient())
        let browser = WorksBrowserState(client: makeStubClient(), catalog: catalog)

        var requests: [(path: String, query: [String: String])] = []
        HTTPStub.respond = { request in
            let url = request.url!
            requests.append((path: url.path, query: Self.queryItems(in: url)))
            if url.path.hasSuffix("get-playlists") { return (200, twoPlaylistsJSON) }
            return (200, Self.worksJSON)
        }

        let customReview = ReviewFilter(status: .listened, order: .userRating, sort: .ascending)
        browser.mode = .favorites
        browser.reviewFilter = customReview
        await browser.reload(token: "test", recommenderUUID: nil)
        #expect(browser.filterContext == .favorites)
        let firstFav = try #require(requests.last)
        #expect(firstFav.path.hasSuffix("/review"))
        #expect(firstFav.query["filter"] == "listened" && firstFav.query["order"] == "userRating" && firstFav.query["sort"] == "asc" && firstFav.query["page"] == "1")

        browser.keyword = "雨声"
        browser.filter = WorksFilter(hasSubtitle: true, order: .dlCount, sort: .ascending)
        await browser.reload(token: "test", recommenderUUID: nil)
        #expect(browser.filterContext == .works)
        let firstSearch = try #require(requests.last)
        #expect(firstSearch.path.contains("/search/"))
        #expect(firstSearch.query["subtitle"] == "1" && firstSearch.query["order"] == "dl_count" && firstSearch.query["sort"] == "asc" && firstSearch.query["page"] == "1")

        browser.keyword = ""
        await browser.reload(token: "test", recommenderUUID: nil)
        #expect(browser.filterContext == .favorites)
        #expect(browser.reviewFilter == customReview)
        let restoredFav = try #require(requests.last)
        #expect(restoredFav.path.hasSuffix("/review"))
        #expect(restoredFav.query["filter"] == "listened" && restoredFav.query["order"] == "userRating" && restoredFav.query["sort"] == "asc" && restoredFav.query["page"] == "1")

        browser.keyword = "耳かき"
        await browser.reload(token: "test", recommenderUUID: nil)
        let secondSearch = try #require(requests.last)
        #expect(secondSearch.path.contains("/search/"))
        #expect(secondSearch.query["subtitle"] == "1" && secondSearch.query["order"] == "dl_count" && secondSearch.query["sort"] == "asc" && secondSearch.query["page"] == "1")

        browser.keyword = ""
        browser.mode = .playlists
        await browser.reload(token: "test", recommenderUUID: nil)
        catalog.selectedID = "p2"
        await browser.reload(token: "test", recommenderUUID: nil)
        let playlistBeforeSearch = try #require(requests.last)
        #expect(playlistBeforeSearch.path.hasSuffix("/get-playlist-works") && playlistBeforeSearch.query["id"] == "p2")

        browser.keyword = "风声"
        await browser.reload(token: "test", recommenderUUID: nil)
        #expect(browser.filterContext == .works)
        #expect(requests.last?.path.contains("/search/") == true)

        browser.keyword = ""
        await browser.reload(token: "test", recommenderUUID: nil)
        #expect(browser.filterContext == .playlists && catalog.selectedID == "p2")
        let restoredPlaylist = try #require(requests.last)
        #expect(restoredPlaylist.path.hasSuffix("/get-playlist-works") && restoredPlaylist.query["id"] == "p2")
    }

    @Test func playlistCatalogCRUDPayloadsFallbackAndFailurePreservation() async throws {
        defer { HTTPStub.reset() }
        let catalog = PlaylistCatalog(client: makeStubClient())
        var createPayloads: [[String: Any]] = []
        var editPayload: [String: Any]?
        var deletePayload: [String: Any]?
        var nextID = 0

        HTTPStub.respond = { request in
            let path = request.url!.path
            let body = try Self.requestBody(request)
            if path.hasSuffix("playlist/create-playlist") {
                #expect(request.httpMethod == "POST")
                createPayloads.append(body)
                nextID += 1
                let id = "p\(nextID)"
                let name = body["name"] as? String ?? ""
                let privacy = body["privacy"] as? Int ?? 0
                let description = body["description"] as? String ?? ""
                return (200, #"{"id":"\#(id)","name":"\#(name)","privacy":\#(privacy),"description":"\#(description)","works_count":0}"#)
            }
            if path.hasSuffix("playlist/edit-playlist-metadata") {
                #expect(request.httpMethod == "POST")
                editPayload = body
                let id = body["id"] as? String ?? ""
                let data = body["data"] as? [String: Any] ?? [:]
                let name = data["name"] as? String ?? ""
                let privacy = data["privacy"] as? Int ?? 0
                let description = data["description"] as? String ?? ""
                return (200, #"{"id":"\#(id)","name":"\#(name)","privacy":\#(privacy),"description":"\#(description)","works_count":3}"#)
            }
            if path.hasSuffix("playlist/delete-playlist") {
                #expect(request.httpMethod == "POST")
                deletePayload = body
                let id = body["id"] as? String ?? ""
                return (200, #"{"id":"\#(id)"}"#)
            }
            return (404, "{}")
        }

        for privacy in [0, 1, 2] {
            _ = try await catalog.save(id: nil, name: "列表\(privacy)", privacy: privacy, description: "描述\(privacy)", token: "test")
        }
        #expect(createPayloads.count == 3)
        for (index, payload) in createPayloads.enumerated() {
            #expect(payload["name"] as? String == "列表\(index)")
            #expect(payload["privacy"] as? Int == index)
            #expect(payload["locale"] as? String == "zh-CN")
            #expect(payload["description"] as? String == "描述\(index)")
            #expect((payload["works"] as? [Any])?.isEmpty == true)
        }
        #expect(catalog.playlists.map(\.id) == ["p1", "p2", "p3"])

        let edited = try await catalog.save(id: "p2", name: "更新后", privacy: 2, description: "新说明", token: "test")
        #expect(edited.id == "p2" && edited.name == "更新后" && edited.privacy == 2 && edited.description == "新说明")
        #expect(catalog.playlists.count == 3 && catalog.playlists[1].name == "更新后")
        #expect(editPayload?["id"] as? String == "p2")
        let editData = try #require(editPayload?["data"] as? [String: Any])
        #expect(editData["name"] as? String == "更新后" && editData["privacy"] as? Int == 2 && editData["description"] as? String == "新说明")

        catalog.selectedID = "p1"
        try await catalog.delete(id: "p1", token: "test")
        #expect(deletePayload?["id"] as? String == "p1")
        #expect(catalog.playlists.map(\.id) == ["p2", "p3"])
        #expect(catalog.selectedID == "p2")

        let preservedPlaylists = catalog.playlists
        let preservedSelectedID = catalog.selectedID
        HTTPStub.respond = { _ in (500, "") }

        do {
            _ = try await catalog.save(id: nil, name: "失败新建", privacy: 0, description: "", token: "test")
            Issue.record("Expected create failure")
        } catch {}
        #expect(catalog.playlists == preservedPlaylists && catalog.selectedID == preservedSelectedID)

        do {
            _ = try await catalog.save(id: "p2", name: "失败编辑", privacy: 1, description: "", token: "test")
            Issue.record("Expected edit failure")
        } catch {}
        #expect(catalog.playlists == preservedPlaylists && catalog.selectedID == preservedSelectedID)

        do {
            try await catalog.delete(id: "p2", token: "test")
            Issue.record("Expected delete failure")
        } catch {}
        #expect(catalog.playlists == preservedPlaylists && catalog.selectedID == preservedSelectedID)
    }

    @Test func trackBrowserRecursiveSelectionAndPreviewEdgeCases() throws {
        defer { HTTPStub.reset() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("wisimi-tb-rec-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        HTTPStub.respond = { _ in (404, "") }
        let stubConfig = URLSessionConfiguration.ephemeral
        stubConfig.protocolClasses = [HTTPStub.self]
        let downloads = DownloadStore(directory: directory, configuration: stubConfig)
        defer { downloads.closeForCheck() }
        let aiStore = AISubtitleStore(queueURL: directory.appendingPathComponent("queue.json"), library: nil, preferences: nil)

        let decoder = JSONDecoder()
        let workDetail = try decoder.decode(WorkDetail.self, from: Data(Self.workJSON.utf8))
        let downloadedTrack = try decoder.decode(
            TrackNode.self,
            from: Data(#"{"type":"audio","title":"01.mp3","hash":"done","mediaDownloadUrl":"https://example.com/01.mp3"}"#.utf8)
        )
        let pendingTrack = try decoder.decode(
            TrackNode.self,
            from: Data(#"{"type":"audio","title":"02.mp3","hash":"todo","mediaDownloadUrl":"https://example.com/02.mp3"}"#.utf8)
        )
        let urlLessImage = try decoder.decode(
            TrackNode.self,
            from: Data(#"{"type":"image","title":"missing.jpg","hash":"no-url"}"#.utf8)
        )
        let nestedTrack = try decoder.decode(
            TrackNode.self,
            from: Data(#"{"type":"audio","title":"03.mp3","hash":"nested","mediaDownloadUrl":"https://example.com/03.mp3"}"#.utf8)
        )
        let siblingTrack = try decoder.decode(
            TrackNode.self,
            from: Data(#"{"type":"audio","title":"04.mp3","hash":"sib","mediaDownloadUrl":"https://example.com/04.mp3"}"#.utf8)
        )
        let subFolder = TrackNode(type: "folder", title: "Sub", hash: "sub", duration: nil, children: [nestedTrack], mediaStreamUrl: nil, mediaDownloadUrl: nil, size: nil)
        let folderA = TrackNode(type: "folder", title: "Disc A", hash: "fa", duration: nil, children: [downloadedTrack, pendingTrack, urlLessImage, subFolder], mediaStreamUrl: nil, mediaDownloadUrl: nil, size: nil)
        let folderB = TrackNode(type: "folder", title: "Disc B", hash: "fb", duration: nil, children: [siblingTrack], mediaStreamUrl: nil, mediaDownloadUrl: nil, size: nil)

        let localWorkID = UUID()
        let filesDir = directory.appendingPathComponent(localWorkID.uuidString).appendingPathComponent("files")
        try FileManager.default.createDirectory(at: filesDir, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: filesDir.appendingPathComponent("01.mp3"))
        downloads.entries = [
            DownloadEntry(
                id: UUID(),
                key: DownloadStore.key(for: downloadedTrack, workID: 1),
                workID: 1,
                localWorkID: localWorkID,
                trackID: downloadedTrack.id,
                track: downloadedTrack,
                relativePath: "01.mp3",
                state: .completed
            )
        ]

        let rootSupport = TrackBrowserSupport(
            tracks: [folderA, folderB],
            currentPath: [],
            onlineWork: workDetail,
            localWorkID: nil,
            downloadManagedWorkID: nil,
            downloads: downloads,
            aiSubtitles: aiStore
        )

        var selection: Set<String> = []
        rootSupport.toggleSelection([folderA], selection: &selection)
        let selectedInA = rootSupport.selectedFiles(selection: selection)
        #expect(selectedInA.map(\.id) == ["todo", "nested"])

        let supportInB = TrackBrowserSupport(
            tracks: [folderA, folderB],
            currentPath: [folderB],
            onlineWork: workDetail,
            localWorkID: nil,
            downloadManagedWorkID: nil,
            downloads: downloads,
            aiSubtitles: aiStore
        )
        supportInB.toggleSelection([siblingTrack], selection: &selection)
        #expect(supportInB.selectedFiles(selection: selection).map(\.id) == ["todo", "nested", "sib"])

        #expect(rootSupport.preview(for: TrackDisplayItem(id: "no-url", node: urlLessImage), localEntry: nil) == nil)
        #expect(rootSupport.preview(for: TrackDisplayItem(id: "folder", node: folderA), localEntry: nil) == nil)
    }

    @Test func zoomableImageLayoutAndZoomClamping() {
        func makeImage(size: CGSize) -> UIImage {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return UIGraphicsImageRenderer(size: size, format: format).image { _ in }
        }

        let wideImage = makeImage(size: CGSize(width: 800, height: 400))
        let zoomable = ZoomableImage(image: wideImage)
        let coordinator = zoomable.makeCoordinator()
        let scrollView = zoomable.makeScrollView(coordinator: coordinator)

        #expect(scrollView.minimumZoomScale == 1)
        #expect(scrollView.maximumZoomScale == 4)
        #expect(!scrollView.bounces && !scrollView.bouncesZoom)
        #expect(coordinator.viewForZooming(in: scrollView) === coordinator.imageView)

        scrollView.frame = CGRect(x: 0, y: 0, width: 300, height: 600)
        coordinator.layoutImage(in: scrollView)

        #expect(coordinator.imageView?.frame.size == CGSize(width: 300, height: 150))
        #expect(scrollView.contentSize == CGSize(width: 300, height: 150))
        #expect(scrollView.contentInset == UIEdgeInsets(top: 225, left: 0, bottom: 225, right: 0))

        coordinator.toggleZoom(at: CGPoint(x: 150, y: 75), animated: false)
        #expect(scrollView.zoomScale == 2)
        #expect(scrollView.contentInset.left == 0 && scrollView.contentInset.right == 0)
        #expect(scrollView.contentInset.top == 150 && scrollView.contentInset.bottom == 150)

        coordinator.toggleZoom(at: CGPoint(x: 150, y: 75), animated: false)
        #expect(scrollView.zoomScale == 1)
        #expect(scrollView.contentInset == UIEdgeInsets(top: 225, left: 0, bottom: 225, right: 0))

        let tallImage = makeImage(size: CGSize(width: 200, height: 800))
        coordinator.imageView?.image = tallImage
        coordinator.imageSize = tallImage.size
        coordinator.layoutImage(in: scrollView)
        #expect(coordinator.imageView?.frame.size == CGSize(width: 150, height: 600))
        #expect(scrollView.contentInset == UIEdgeInsets(top: 0, left: 75, bottom: 0, right: 75))
    }

    @Test func doubleFormattedDurationGuardsExtremeAndNegativeValues() {
        #expect((-10.0).formattedDuration == "0m 0s")
        #expect(Double.nan.formattedDuration == "0m 0s")
        #expect(Double.infinity.formattedDuration == "0m 0s")
        #expect(Double.greatestFiniteMagnitude.formattedDuration == "0m 0s")
        #expect((3661.0).formattedDuration == "1h 1m")
        #expect((65.0).formattedDuration == "1m 5s")
    }
}
