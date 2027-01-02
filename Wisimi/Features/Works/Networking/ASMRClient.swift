import Foundation

struct ASMRClient {
    private static let baseURLString = "https://api.asmr-200.com/api"
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()
    private let session: URLSession

    init(session: URLSession = .shared) { self.session = session }

    func login(name: String, password: String) async throws -> AuthResponse {
        try await postJSON(
            endpointURL(path: "auth/me"),
            body: LoginRequest(name: name, password: password)
        )
    }

    func fetchWorks(page: Int = 1, filter: WorksFilter = .default) async throws -> WorksResponse {
        let url = try endpointURL(
            path: "works",
            queryItems: [
                URLQueryItem(name: "order", value: filter.order.rawValue),
                URLQueryItem(name: "sort", value: filter.sort.rawValue),
                URLQueryItem(name: "subtitle", value: filter.hasSubtitle ? "1" : "0"),
                URLQueryItem(name: "page", value: String(page))
            ]
        )
        return try await fetch(url)
    }

    private static let searchPathSegmentAllowed = CharacterSet.urlPathAllowed.subtracting(
        CharacterSet(charactersIn: "/?#$;=&+,:@")
    )

    func searchURL(keyword: String, page: Int = 1, filter: WorksFilter = .default) throws -> URL {
        let trimmedKeyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKeyword.isEmpty,
              var components = URLComponents(string: Self.baseURLString),
              var encodedKeyword = trimmedKeyword.addingPercentEncoding(withAllowedCharacters: Self.searchPathSegmentAllowed) else {
            throw ASMRClientError.invalidURL
        }
        if trimmedKeyword == "." || trimmedKeyword == ".." {
            encodedKeyword = trimmedKeyword.replacingOccurrences(of: ".", with: "%2E")
        }
        components.percentEncodedPath += "/search/" + encodedKeyword
        components.queryItems = [
            URLQueryItem(name: "page", value: String(page)),
            URLQueryItem(name: "order", value: filter.order.rawValue),
            URLQueryItem(name: "sort", value: filter.sort.rawValue),
            URLQueryItem(name: "subtitle", value: filter.hasSubtitle ? "1" : "0"),
            URLQueryItem(name: "includeTranslationWorks", value: "true")
        ]
        guard let url = components.url else {
            throw ASMRClientError.invalidURL
        }
        return url
    }

    func searchWorks(keyword: String, page: Int = 1, filter: WorksFilter = .default) async throws -> WorksResponse {
        try await fetch(searchURL(keyword: keyword, page: page, filter: filter))
    }

    func fetchPopular(page: Int = 1, filter: WorksFilter = .default) async throws -> WorksResponse {
        try await postJSON(
            endpointURL(path: "recommender/popular"),
            body: PopularRequest(page: page, subtitle: filter.hasSubtitle ? 1 : 0)
        )
    }

    func fetchSimilarWorks(workID: Int, page: Int = 1) async throws -> WorksResponse {
        var request = try request(
            url: endpointURL(path: "recommender/item-neighbors"),
            method: "POST",
            body: SimilarWorksRequest(itemId: String(workID), page: page)
        )
        request.setValue("Wisimi/1.0", forHTTPHeaderField: "User-Agent")
        let data = try await data(for: request)
        return try decoder.decode(WorksResponse.self, from: data)
    }

    func fetchFavorites(page: Int = 1, token: String, filter: ReviewFilter = .default) async throws -> WorksResponse {
        try await fetch(reviewURL(page: page, filter: filter), token: token)
    }

    func fetchPlaylists(page: Int = 1, pageSize: Int = 20, token: String) async throws -> PlaylistsResponse {
        try await fetch(playlistsURL(page: page, pageSize: pageSize), token: token)
    }

    func fetchPlaylistWorks(id: String, page: Int = 1, pageSize: Int = 12, token: String) async throws -> WorksResponse {
        try await fetch(playlistWorksURL(id: id, page: page, pageSize: pageSize), token: token)
    }

    func fetchPlaylistStatus(workID: Int, page: Int = 1, pageSize: Int = 12, token: String) async throws -> PlaylistsResponse {
        try await fetch(playlistStatusURL(workID: workID, page: page, pageSize: pageSize), token: token)
    }

    func createPlaylist(name: String, privacy: Int, description: String, locale: String = "zh-CN", token: String) async throws -> PlaylistSummary {
        try await postJSON(
            endpointURL(path: "playlist/create-playlist"),
            body: PlaylistCreateRequest(name: name, privacy: privacy, locale: locale, description: description, works: []),
            token: token
        )
    }

    func updatePlaylistMetadata(id: String, name: String, privacy: Int, description: String, token: String) async throws -> PlaylistSummary {
        try await postJSON(
            endpointURL(path: "playlist/edit-playlist-metadata"),
            body: PlaylistMetadataEditRequest(id: id, data: PlaylistMetadata(name: name, privacy: privacy, description: description)),
            token: token
        )
    }

    func deletePlaylist(id: String, token: String) async throws -> String {
        let response: PlaylistDeleteResponse = try await postJSON(
            endpointURL(path: "playlist/delete-playlist"),
            body: PlaylistDeleteRequest(id: id),
            token: token
        )
        return response.id
    }

    func addWorkToPlaylist(playlistID: String, workID: Int, token: String) async throws {
        let _: PlaylistMutationResponse = try await postJSON(
            endpointURL(path: "playlist/add-works-to-playlist"),
            body: PlaylistWorksRequest(id: playlistID, works: [workID]),
            token: token
        )
    }

    func removeWorkFromPlaylist(playlistID: String, workID: Int, token: String) async throws {
        let _: PlaylistMutationResponse = try await postJSON(
            endpointURL(path: "playlist/remove-works-from-playlist"),
            body: PlaylistWorksRequest(id: playlistID, works: [workID]),
            token: token
        )
    }

    func markWork(id: Int, status: ReviewStatus = .marked, token: String) async throws {
        try await sendJSON(
            endpointURL(path: "review"),
            method: "PUT",
            body: MarkWorkRequest(workID: id, progress: status.rawValue),
            token: token
        )
    }

    func unmarkWork(id: Int, token: String) async throws {
        let url = try endpointURL(
            path: "review",
            queryItems: [URLQueryItem(name: "work_id", value: String(id))]
        )
        try await send(url, method: "DELETE", token: token)
    }

    func reviewURL(page: Int, filter: ReviewFilter) throws -> URL {
        try endpointURL(
            path: "review",
            queryItems: [
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "filter", value: filter.status.rawValue),
                URLQueryItem(name: "order", value: filter.order.rawValue),
                URLQueryItem(name: "sort", value: filter.sort.rawValue)
            ]
        )
    }

    func playlistsURL(page: Int, pageSize: Int) throws -> URL {
        try endpointURL(
            path: "playlist/get-playlists",
            queryItems: [
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "pageSize", value: String(pageSize)),
                URLQueryItem(name: "filterBy", value: "all")
            ]
        )
    }

    func playlistWorksURL(id: String, page: Int, pageSize: Int) throws -> URL {
        try endpointURL(
            path: "playlist/get-playlist-works",
            queryItems: [
                URLQueryItem(name: "id", value: id),
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "pageSize", value: String(pageSize))
            ]
        )
    }

    func playlistStatusURL(workID: Int, page: Int, pageSize: Int) throws -> URL {
        try endpointURL(
            path: "playlist/get-work-exist-status-in-my-playlists",
            queryItems: [
                URLQueryItem(name: "workID", value: String(workID)),
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "pageSize", value: String(pageSize)),
                URLQueryItem(name: "version", value: "2")
            ]
        )
    }

    func fetchRecommended(page: Int = 1, uuid: String, token: String, filter: WorksFilter = .default) async throws -> WorksResponse {
        try await postJSON(
            endpointURL(path: "recommender/recommend-for-user"),
            body: RecommendedRequest(userId: uuid, page: page, subtitle: filter.hasSubtitle ? 1 : 0),
            token: token
        )
    }

    func fetchWork(id: Int, token: String? = nil) async throws -> WorkDetail {
        try await fetch(endpointURL(path: "work/\(id)"), token: token)
    }

    func fetchTracks(workID: Int) async throws -> [TrackNode] {
        let url = try endpointURL(
            path: "tracks/\(workID)",
            queryItems: [URLQueryItem(name: "v", value: "2")]
        )
        return try await fetch(url)
    }

    private func endpointURL(path: String, queryItems: [URLQueryItem]? = nil) throws -> URL {
        guard var components = URLComponents(string: Self.baseURLString) else {
            throw ASMRClientError.invalidURL
        }
        components.path += "/\(path)"
        components.queryItems = queryItems
        guard let url = components.url else {
            throw ASMRClientError.invalidURL
        }
        return url
    }

    func fetchWorkWithTracks(id: Int, token: String? = nil) async throws -> (WorkDetail, [TrackNode]) {
        async let detail = fetchWork(id: id, token: token)
        async let tracks = fetchTracks(workID: id)
        return try await (detail, tracks)
    }

    func fetchText(_ url: URL) async throws -> String {
        let data = try await Data.loadRemote(
            from: url,
            session: session,
            maxBytes: TrackTextDecoder.defaultMaxBytes
        ) { status in
            status == 401 ? ASMRClientError.unauthorized : ASMRClientError.httpStatus(status)
        }
        return try await Task.detached(priority: .userInitiated) {
            try TrackTextDecoder.decode(data, maxBytes: TrackTextDecoder.defaultMaxBytes)
        }.value
    }

    private func fetch<T: Decodable>(_ url: URL, token: String? = nil) async throws -> T {
        let data = try await data(for: request(url: url, token: token))
        return try decoder.decode(T.self, from: data)
    }

    private func postJSON<T: Decodable, Body: Encodable>(_ url: URL, body: Body, token: String? = nil) async throws -> T {
        let data = try await data(for: request(url: url, method: "POST", body: body, token: token))
        return try decoder.decode(T.self, from: data)
    }

    private func send(_ url: URL, method: String, token: String? = nil) async throws {
        _ = try await data(for: request(url: url, method: method, token: token))
    }

    private func sendJSON<Body: Encodable>(_ url: URL, method: String, body: Body, token: String? = nil) async throws {
        _ = try await data(for: request(url: url, method: method, body: body, token: token))
    }

    private func request(url: URL, method: String = "GET", token: String? = nil) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func request<Body: Encodable>(url: URL, method: String, body: Body, token: String? = nil) throws -> URLRequest {
        var request = request(url: url, method: method, token: token)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try encoder.encode(body)
        return request
    }

    private func data(for request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw ASMRClientError.invalidResponse
        }
        guard 200..<300 ~= httpResponse.statusCode else {
            throw httpResponse.statusCode == 401
                ? ASMRClientError.unauthorized
                : ASMRClientError.httpStatus(httpResponse.statusCode)
        }
        return data
    }
}

private struct LoginRequest: Encodable {
    let name: String
    let password: String
}

struct MarkWorkRequest: Encodable {
    let workID: Int
    let progress: String

    private enum CodingKeys: String, CodingKey {
        case workID = "work_id"
        case rating
        case reviewText = "review_text"
        case progress
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(workID, forKey: .workID)
        try container.encodeNil(forKey: .rating)
        try container.encodeNil(forKey: .reviewText)
        try container.encode(progress, forKey: .progress)
    }
}

struct PlaylistWorksRequest: Encodable {
    let id: String
    let works: [Int]
}

private struct PlaylistCreateRequest: Encodable {
    let name: String
    let privacy: Int
    let locale: String
    let description: String
    let works: [Int]
}

private struct PlaylistMetadataEditRequest: Encodable {
    let id: String
    let data: PlaylistMetadata
}

private struct PlaylistMetadata: Encodable {
    let name: String
    let privacy: Int
    let description: String
}

private struct PlaylistDeleteRequest: Encodable {
    let id: String
}

private struct PlaylistDeleteResponse: Decodable {
    let id: String
}

private struct PlaylistMutationResponse: Decodable {
    let id: String
    let rowCount: Int
}

struct WorksFilter: Equatable, Sendable {
    var hasSubtitle = false
    var order: WorksOrder = .createDate
    var sort: WorksSort = .descending

    nonisolated static let `default` = WorksFilter()
}

enum WorksOrder: String, CaseIterable, Identifiable, Sendable {
    case createDate = "create_date"
    case release
    case dlCount = "dl_count"
    case price
    case rateAverage = "rate_average_2dp"
    case reviewCount = "review_count"
    case id
    case rating
    case nsfw
    case random

    var id: String { rawValue }

    var title: String {
        switch self {
        case .createDate: "收录时间"
        case .release: "发售日期"
        case .dlCount: "销量"
        case .price: "价格"
        case .rateAverage: "评价"
        case .reviewCount: "评论数"
        case .id: "RJ号"
        case .rating: "我的评价"
        case .nsfw: "全年龄"
        case .random: "随机"
        }
    }
}

enum WorksSort: String, CaseIterable, Identifiable, Sendable {
    case descending = "desc"
    case ascending = "asc"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .descending: "降序"
        case .ascending: "升序"
        }
    }
}

struct ReviewFilter: Equatable, Sendable {
    var status: ReviewStatus = .marked
    var order: ReviewOrder = .updatedAt
    var sort: ReviewSort = .descending

    nonisolated static let `default` = ReviewFilter()
}

enum ReviewStatus: String, Codable, CaseIterable, Identifiable, Sendable {
    case marked
    case listening
    case listened
    case replay
    case postponed

    var id: String { rawValue }

    var title: String {
        switch self {
        case .marked: "想听"
        case .listening: "在听"
        case .listened: "听过"
        case .replay: "重听"
        case .postponed: "搁置"
        }
    }
}

enum ReviewOrder: String, CaseIterable, Identifiable, Sendable {
    case updatedAt = "updated_at"
    case userRating
    case release
    case reviewCount = "review_count"
    case dlCount = "dl_count"
    case nsfw

    var id: String { rawValue }

    var title: String {
        switch self {
        case .updatedAt: "标记时间"
        case .userRating: "评价"
        case .release: "发布时间"
        case .reviewCount: "评论数量"
        case .dlCount: "售出数量"
        case .nsfw: "新作分级"
        }
    }
}

enum ReviewSort: String, CaseIterable, Identifiable, Sendable {
    case descending = "desc"
    case ascending = "asc"

    var id: String { rawValue }

    func title(for order: ReviewOrder) -> String {
        guard order == .nsfw else {
            return switch self {
            case .descending: "降序"
            case .ascending: "升序"
            }
        }

        return switch self {
        case .descending: "18禁新作"
        case .ascending: "全年龄新作"
        }
    }
}

private struct PopularRequest: Encodable {
    let keyword = " "
    let page: Int
    let subtitle: Int
    let localSubtitledWorks: [Int] = []
    let withPlaylistStatus: [Int] = []
}

private struct SimilarWorksRequest: Encodable {
    let keyword = ""
    let itemId: String
    let page: Int
    let localSubtitledWorks: [Int] = []
    let withPlaylistStatus: [Int] = []
}

private struct RecommendedRequest: Encodable {
    let keyword = " "
    let userId: String
    let page: Int
    let subtitle: Int
    let localSubtitledWorks: [Int] = []
    let withPlaylistStatus: [Int] = []
}

enum ASMRClientError: LocalizedError, Equatable {
    case invalidURL
    case invalidResponse
    case unauthorized
    case httpStatus(Int)
    case loginRequired
    case missingRecommenderUuid
    case noPlaylists

    var errorDescription: String? {
        switch self {
        case .invalidURL: "请求地址无效"
        case .invalidResponse: "接口返回异常"
        case .unauthorized: "登录已过期，请重新登录"
        case .httpStatus(let code): "接口返回异常（HTTP \(code)）"
        case .loginRequired: "请先登录"
        case .missingRecommenderUuid: "当前账号缺少推荐标识"
        case .noPlaylists: "暂无播放列表"
        }
    }
}
