import Foundation
import Testing
@testable import Wisimi

nonisolated private final class IsolatedPlaylistRequestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [IsolatedPlaylistHTTPStub] = []

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return held.count
    }

    func hold(_ stub: IsolatedPlaylistHTTPStub) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        held.append(stub)
        return true
    }

    func finish(_ body: (URLRequest) -> String) {
        lock.lock()
        let requests = held
        held = []
        lock.unlock()
        for request in requests {
            request.finish(body(request.request))
        }
    }
}

nonisolated private final class IsolatedPlaylistRoute: @unchecked Sendable {
    private let lock = NSLock()
    private var respondHandler: ((URLRequest) throws -> (Int, String))?
    private var holdHandler: ((IsolatedPlaylistHTTPStub) -> Bool)?

    var respond: ((URLRequest) throws -> (Int, String))? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return respondHandler
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            respondHandler = newValue
        }
    }

    var hold: ((IsolatedPlaylistHTTPStub) -> Bool)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return holdHandler
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            holdHandler = newValue
        }
    }
}

nonisolated private final class IsolatedPlaylistHTTPStub: URLProtocol, @unchecked Sendable {
    static let headerName = "X-Playlist-Test-ID"
    private static let routesLock = NSLock()
    nonisolated(unsafe) private static var routes: [String: IsolatedPlaylistRoute] = [:]

    private let cancelLock = NSLock()
    private var cancelled = false

    private var isCancelled: Bool {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        return cancelled
    }

    static func makeSession() -> (session: URLSession, route: IsolatedPlaylistRoute, cleanup: () -> Void) {
        let id = UUID().uuidString
        let route = IsolatedPlaylistRoute()
        routesLock.lock()
        routes[id] = route
        routesLock.unlock()

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [IsolatedPlaylistHTTPStub.self]
        configuration.httpAdditionalHeaders = [headerName: id]
        let session = URLSession(configuration: configuration)
        let cleanup: () -> Void = {
            routesLock.lock()
            routes.removeValue(forKey: id)
            routesLock.unlock()
            session.invalidateAndCancel()
        }
        return (session, route, cleanup)
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let id = request.value(forHTTPHeaderField: Self.headerName) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
            return
        }
        Self.routesLock.lock()
        let route = Self.routes[id]
        Self.routesLock.unlock()
        guard let route else {
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
            return
        }
        if route.hold?(self) == true { return }
        guard let respond = route.respond else {
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
            return
        }
        do {
            let (status, body) = try respond(request)
            guard !isCancelled else { return }
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            guard !isCancelled else { return }
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        cancelLock.lock()
        cancelled = true
        cancelLock.unlock()
    }

    func finish(_ body: String) {
        guard !isCancelled else { return }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite("Playlist Login Race")
@MainActor
struct PlaylistLoginRaceTests {
    private static func makeIsolatedClient() -> (client: ASMRClient, route: IsolatedPlaylistRoute, cleanup: () -> Void) {
        let (session, route, cleanup) = IsolatedPlaylistHTTPStub.makeSession()
        return (ASMRClient(session: session), route, cleanup)
    }

    private static func worksJSON(id: Int, title: String = "晚安", totalCount: Int = 1) -> String {
        #"{"works":[{"id":\#(id),"title":"\#(title)","name":"Wisimi","has_subtitle":true,"tags":[],"vas":[]}],"pagination":{"currentPage":1,"pageSize":12,"totalCount":\#(totalCount)}}"#
    }

    private static func playlistsJSON(
        id: String,
        name: String,
        currentPage: Int = 1,
        pageSize: Int = 20,
        totalCount: Int = 1
    ) -> String {
        #"{"playlists":[{"id":"\#(id)","name":"\#(name)","privacy":0,"description":"","works_count":\#(totalCount)}],"pagination":{"currentPage":\#(currentPage),"pageSize":\#(pageSize),"totalCount":\#(totalCount)}}"#
    }

    private static func loginJSON(token: String, name: String = "demo") -> String {
        #"{"token":"\#(token)","user":{"name":"\#(name)","recommenderUuid":"uuid-\#(name)"}}"#
    }

    private static func makeAuthSession(client: ASMRClient, keychain: InMemoryKeychain) -> AuthSession {
        AuthSession(
            client: client,
            store: KeychainItem(
                service: "wisimi.test.auth.\(UUID().uuidString)",
                account: "auth",
                operations: keychain.operations
            )
        )
    }

    private static func queryItems(in url: URL) -> [String: String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    @Test func loginTokenTransitionDoesNotCancelInFlightPlaylistSelection() async throws {
        let (client, route, cleanup) = Self.makeIsolatedClient()
        defer { cleanup() }
        let keychain = InMemoryKeychain()
        let auth = Self.makeAuthSession(client: client, keychain: keychain)
        let catalog = PlaylistCatalog(client: client)
        let browser = WorksBrowserState(client: client, catalog: catalog)

        #expect(auth.token == nil && !auth.isLoggedIn)

        let playlistsGate = IsolatedPlaylistRequestGate()
        var requestedPlaylistID: String?
        route.hold = { request in
            request.request.url?.path.hasSuffix("get-playlists") == true ? playlistsGate.hold(request) : false
        }
        route.respond = { request in
            let url = request.url!
            if url.path.hasSuffix("/auth/me") {
                return (200, Self.loginJSON(token: "token-a"))
            }
            if url.path.hasSuffix("get-playlist-works") {
                requestedPlaylistID = Self.queryItems(in: url)["id"]
                return (200, Self.worksJSON(id: 101, title: "播放列表作品"))
            }
            return (200, Self.worksJSON(id: 1))
        }

        await browser.load(page: 1, token: auth.token, recommenderUUID: auth.recommenderUuid)
        #expect(browser.page.works.map(\.id) == [.asmrOne(1)])

        await auth.login(name: "demo", password: "secret")
        #expect(auth.isLoggedIn && auth.token == "token-a")

        browser.mode = .playlists
        let reloadTask = Task {
            await browser.reload(token: auth.token, recommenderUUID: auth.recommenderUuid)
        }
        try await waitUntil { playlistsGate.count == 1 }

        catalog.syncToken(auth.token)

        playlistsGate.finish { _ in Self.playlistsJSON(id: "p1", name: "睡前") }
        await reloadTask.value

        #expect(requestedPlaylistID == "p1")
        #expect(catalog.playlists.map(\.id) == ["p1"])
        #expect(catalog.selectedID == "p1")
        #expect(browser.page.works.map(\.id) == [.asmrOne(101)])
        #expect(!browser.page.isLoading)
        #expect(browser.page.errorMessage == nil)
        #expect(browser.summaryText == "睡前 · 1 个作品")
    }

    @Test func delayedTokenSyncAfterEnsureSelectionPreservesLoadedCatalog() async throws {
        let (client, route, cleanup) = Self.makeIsolatedClient()
        defer { cleanup() }
        let keychain = InMemoryKeychain()
        let auth = Self.makeAuthSession(client: client, keychain: keychain)
        let catalog = PlaylistCatalog(client: client)
        let browser = WorksBrowserState(client: client, catalog: catalog)

        let worksGate = IsolatedPlaylistRequestGate()
        route.hold = { request in
            request.request.url?.path.hasSuffix("get-playlist-works") == true ? worksGate.hold(request) : false
        }
        route.respond = { request in
            let path = request.url!.path
            if path.hasSuffix("/auth/me") { return (200, Self.loginJSON(token: "token-a")) }
            if path.hasSuffix("get-playlists") { return (200, Self.playlistsJSON(id: "p1", name: "睡前")) }
            return (404, "{}")
        }

        await auth.login(name: "demo", password: "secret")
        browser.mode = .playlists
        let reloadTask = Task {
            await browser.reload(token: auth.token, recommenderUUID: auth.recommenderUuid)
        }
        try await waitUntil { worksGate.count == 1 }

        catalog.syncToken(auth.token)
        #expect(catalog.playlists.map(\.id) == ["p1"])
        #expect(catalog.selectedID == "p1")

        worksGate.finish { _ in Self.worksJSON(id: 102, title: "已加载作品") }
        await reloadTask.value

        #expect(browser.page.works.map(\.id) == [.asmrOne(102)])
        #expect(browser.page.errorMessage == nil)
        #expect(browser.summaryText == "睡前 · 1 个作品")
    }

    @Test func accountSwitchInvalidatesOldAccountRequestsAndLoadsNewAccount() async throws {
        let (client, route, cleanup) = Self.makeIsolatedClient()
        defer { cleanup() }
        let keychain = InMemoryKeychain()
        let auth = Self.makeAuthSession(client: client, keychain: keychain)
        let catalog = PlaylistCatalog(client: client)
        let browser = WorksBrowserState(client: client, catalog: catalog)

        route.respond = { request in
            let path = request.url!.path
            if path.hasSuffix("/auth/me") { return (200, Self.loginJSON(token: "token-a", name: "alice")) }
            if path.hasSuffix("get-playlists") { return (200, Self.playlistsJSON(id: "pA", name: "Alice 列表")) }
            if path.hasSuffix("get-playlist-works") { return (200, Self.worksJSON(id: 10)) }
            return (404, "{}")
        }

        await auth.login(name: "alice", password: "pw")
        browser.mode = .playlists
        await browser.reload(token: auth.token, recommenderUUID: auth.recommenderUuid)
        #expect(catalog.selectedID == "pA" && browser.page.works.map(\.id) == [.asmrOne(10)])

        let oldSaveGate = IsolatedPlaylistRequestGate()
        let newPlaylistsGate = IsolatedPlaylistRequestGate()
        var requestedPlaylistID: String?
        route.hold = { request in
            let path = request.request.url?.path ?? ""
            if path.hasSuffix("create-playlist") { return oldSaveGate.hold(request) }
            if path.hasSuffix("get-playlists") { return newPlaylistsGate.hold(request) }
            return false
        }
        route.respond = { request in
            let url = request.url!
            if url.path.hasSuffix("/auth/me") { return (200, Self.loginJSON(token: "token-b", name: "bob")) }
            if url.path.hasSuffix("get-playlist-works") {
                requestedPlaylistID = Self.queryItems(in: url)["id"]
                return (200, Self.worksJSON(id: 202, title: "Bob 作品"))
            }
            return (404, "{}")
        }

        let oldSaveTask = Task {
            try await catalog.save(id: nil, name: "Alice 新建", privacy: 0, description: "", token: "token-a")
        }
        try await waitUntil { oldSaveGate.count == 1 }

        await auth.login(name: "bob", password: "pw")
        #expect(auth.token == "token-b")
        catalog.syncToken(auth.token)

        let switchReloadTask = Task {
            await browser.reload(token: auth.token, recommenderUUID: auth.recommenderUuid)
        }
        try await waitUntil { newPlaylistsGate.count == 1 }

        catalog.syncToken(auth.token)

        oldSaveGate.finish { _ in
            #"{"id":"pA-new","name":"Alice 新建","privacy":0,"description":"","works_count":0}"#
        }
        do {
            _ = try await oldSaveTask.value
            Issue.record("Account switch must invalidate prior account's in-flight save")
        } catch is CancellationError {}

        newPlaylistsGate.finish { _ in Self.playlistsJSON(id: "pB", name: "Bob 列表") }
        await switchReloadTask.value

        #expect(requestedPlaylistID == "pB")
        #expect(catalog.playlists.map(\.id) == ["pB"])
        #expect(catalog.selectedID == "pB")
        #expect(browser.page.works.map(\.id) == [.asmrOne(202)])
        #expect(browser.page.errorMessage == nil)
    }

    @Test func logoutClearsCatalogInvalidatesInFlightLoadMoreAndNormalizesEmptyTokens() async throws {
        let (client, route, cleanup) = Self.makeIsolatedClient()
        defer { cleanup() }
        let keychain = InMemoryKeychain()
        let auth = Self.makeAuthSession(client: client, keychain: keychain)
        let catalog = PlaylistCatalog(client: client)

        route.respond = { request in
            let path = request.url!.path
            if path.hasSuffix("/auth/me") { return (200, Self.loginJSON(token: "")) }
            return (404, "{}")
        }
        await auth.login(name: "empty", password: "pw")
        #expect(auth.token == nil && !auth.isLoggedIn)

        route.respond = { request in
            let path = request.url!.path
            if path.hasSuffix("/auth/me") { return (200, Self.loginJSON(token: "token-a")) }
            if path.hasSuffix("get-playlists") {
                return (200, Self.playlistsJSON(id: "p1", name: "第一页", currentPage: 1, pageSize: 1, totalCount: 2))
            }
            return (404, "{}")
        }
        await auth.login(name: "demo", password: "pw")
        #expect(auth.token == "token-a" && auth.isLoggedIn)

        let firstID = try await catalog.ensureSelection(token: "token-a")
        #expect(firstID == "p1" && catalog.hasMore)

        let loadMoreGate = IsolatedPlaylistRequestGate()
        route.hold = { request in
            request.request.url?.path.hasSuffix("get-playlists") == true ? loadMoreGate.hold(request) : false
        }
        let loadMoreTask = Task {
            try await catalog.loadMore(token: "token-a")
        }
        try await waitUntil { loadMoreGate.count == 1 }
        #expect(catalog.isLoadingMore)

        auth.logout()
        #expect(auth.token == nil && !auth.isLoggedIn)
        catalog.syncToken(auth.token)

        #expect(catalog.playlists.isEmpty)
        #expect(catalog.selectedID == nil)
        #expect(!catalog.isLoadingMore)

        loadMoreGate.finish { _ in
            Self.playlistsJSON(id: "p2", name: "第二页", currentPage: 2, pageSize: 1, totalCount: 2)
        }
        do {
            try await loadMoreTask.value
            Issue.record("Logout must invalidate in-flight loadMore")
        } catch is CancellationError {}
        #expect(catalog.playlists.isEmpty)

        route.hold = nil
        route.respond = { _ in
            (200, Self.playlistsJSON(id: "p-fresh", name: "重新登录列表"))
        }
        let reselected = try await catalog.ensureSelection(token: "token-a")
        #expect(reselected == "p-fresh")

        catalog.syncToken("")
        #expect(catalog.playlists.isEmpty && catalog.selectedID == nil)
    }

    @Test func pagedStateSurfacesActiveCancellationErrorWhileIgnoringCancelledOrSupersededLoads() async throws {
        let state = WorksPageState()
        let work1 = try JSONDecoder().decode(
            WorkSummary.self,
            from: Data(#"{"id":1,"title":"旧作品","name":"circle","has_subtitle":true,"tags":[],"vas":[]}"#.utf8)
        )
        let work2 = try JSONDecoder().decode(
            WorkSummary.self,
            from: Data(#"{"id":2,"title":"新作品","name":"circle","has_subtitle":true,"tags":[],"vas":[]}"#.utf8)
        )
        let page1 = WorksResponse(works: [work1], pagination: WorksPagination(currentPage: 1, pageSize: 12, totalCount: 12))
        let page2 = WorksResponse(works: [work2], pagination: WorksPagination(currentPage: 2, pageSize: 12, totalCount: 24))

        await state.loadWorks(page: 1) { page1 }
        #expect(state.works.map(\.id) == [.asmrOne(1)])

        let applied = await state.loadWorks(page: 1, clearItemsOnFailure: true) {
            throw CancellationError()
        }
        #expect(!applied)
        #expect(!state.isLoading)
        #expect(state.works.isEmpty)
        #expect(state.pagination == nil)
        #expect(state.errorMessage == "加载已中断，请重试")

        await state.loadWorks(page: 1) { page1 }
        var cancelledContinuation: CheckedContinuation<WorksResponse, Error>?
        let cancelledTask = Task {
            await state.loadWorks(page: 2, clearItemsOnFailure: true) {
                try await withCheckedThrowingContinuation { cancelledContinuation = $0 }
            }
        }
        while cancelledContinuation == nil { await Task.yield() }
        cancelledTask.cancel()
        cancelledContinuation?.resume(throwing: CancellationError())
        let cancelledApplied = await cancelledTask.value
        #expect(!cancelledApplied)
        #expect(state.errorMessage == nil)
        #expect(!state.isLoading)
        #expect(state.works.map(\.id) == [.asmrOne(1)])

        var supersededContinuation: CheckedContinuation<WorksResponse, Error>?
        let supersededTask = Task {
            await state.loadWorks(page: 1, clearItemsOnFailure: true) {
                try await withCheckedThrowingContinuation { supersededContinuation = $0 }
            }
        }
        while supersededContinuation == nil { await Task.yield() }
        await state.loadWorks(page: 2) { page2 }
        supersededContinuation?.resume(throwing: CancellationError())
        let supersededApplied = await supersededTask.value
        #expect(!supersededApplied)
        #expect(state.works.map(\.id) == [.asmrOne(2)])
        #expect(state.currentPage == 2)
        #expect(state.errorMessage == nil)

        var preCancelledInvoked = false
        let preCancelledTask = Task {
            await state.loadWorks(page: 1) {
                preCancelledInvoked = true
                return page1
            }
        }
        preCancelledTask.cancel()
        let preCancelledApplied = await preCancelledTask.value
        #expect(!preCancelledApplied)
        #expect(!preCancelledInvoked)
        #expect(!state.isLoading)
        #expect(state.errorMessage == nil)
        #expect(state.works.map(\.id) == [.asmrOne(2)])
    }

    @Test func cancelledAndStaleTokenCallersCannotHijackOwnerTokenOrFailActiveLoad() async throws {
        let (client, route, cleanup) = Self.makeIsolatedClient()
        defer { cleanup() }
        let catalog = PlaylistCatalog(client: client)
        let browser = WorksBrowserState(client: client, catalog: catalog)

        var networkHits = 0
        route.respond = { request in
            networkHits += 1
            let path = request.url!.path
            if path.hasSuffix("get-playlists") {
                return (200, Self.playlistsJSON(id: "pB", name: "Bob 列表"))
            }
            if path.hasSuffix("get-playlist-works") {
                return (200, Self.worksJSON(id: 303, title: "Bob 作品"))
            }
            return (404, "{}")
        }

        catalog.reset()
        browser.mode = .playlists
        let cancelledBrowserLoad = Task {
            await browser.load(page: 1, token: "token-a", recommenderUUID: nil)
        }
        cancelledBrowserLoad.cancel()
        await cancelledBrowserLoad.value
        #expect(networkHits == 0)
        #expect(!browser.page.isLoading)
        #expect(browser.page.errorMessage == nil)

        let cancelledCatalogCall = Task {
            try await catalog.ensureSelection(token: "token-a")
        }
        cancelledCatalogCall.cancel()
        do {
            _ = try await cancelledCatalogCall.value
            Issue.record("Cancelled ensureSelection must fail before claiming ownerToken")
        } catch is CancellationError {}
        #expect(networkHits == 0)

        let bobPlaylistsGate = IsolatedPlaylistRequestGate()
        route.hold = { request in
            request.request.url?.path.hasSuffix("get-playlists") == true ? bobPlaylistsGate.hold(request) : false
        }

        let bobReloadTask = Task {
            await browser.reload(token: "token-b", recommenderUUID: nil)
        }
        try await waitUntil { bobPlaylistsGate.count == 1 }
        catalog.syncToken("token-b")

        do {
            _ = try await catalog.ensureSelection(token: "token-a")
            Issue.record("Stale token ensureSelection must be rejected")
        } catch is CancellationError {}
        do {
            try await catalog.loadMore(token: "token-a")
            Issue.record("Stale token loadMore must be rejected")
        } catch is CancellationError {}
        do {
            _ = try await catalog.save(id: nil, name: "stale", privacy: 0, description: "", token: "token-a")
            Issue.record("Stale token save must be rejected")
        } catch is CancellationError {}
        do {
            try await catalog.delete(id: "pA", token: "token-a")
            Issue.record("Stale token delete must be rejected")
        } catch is CancellationError {}
        do {
            _ = try await catalog.ensureSelection(token: "")
            Issue.record("Empty token ensureSelection must be rejected")
        } catch is CancellationError {}

        #expect(bobPlaylistsGate.count == 1)
        #expect(networkHits == 0)

        bobPlaylistsGate.finish { _ in Self.playlistsJSON(id: "pB", name: "Bob 列表") }
        await bobReloadTask.value

        #expect(catalog.playlists.map(\.id) == ["pB"])
        #expect(catalog.selectedID == "pB")
        #expect(browser.page.works.map(\.id) == [.asmrOne(303)])
        #expect(!browser.page.isLoading)
        #expect(browser.page.errorMessage == nil)
        #expect(browser.summaryText == "Bob 列表 · 1 个作品")
    }
}
