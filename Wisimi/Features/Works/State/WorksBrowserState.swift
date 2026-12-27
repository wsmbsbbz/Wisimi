import Foundation
import Observation

@MainActor
@Observable
final class WorksBrowserState {
    private struct QueryKey: Equatable {
        let mode: WorksMode
        let keyword: String
        let filter: WorksFilter
        let reviewFilter: ReviewFilter
        let playlistID: String?
    }

    let page = WorksPageState()
    let catalog: PlaylistCatalog
    var mode: WorksMode = .latest
    var keyword = ""
    var filter = WorksFilter.default
    var reviewFilter = ReviewFilter.default
    private let client: ASMRClient
    private var loadedQuery: QueryKey?

    init(client: ASMRClient, catalog: PlaylistCatalog) {
        self.client = client
        self.catalog = catalog
    }

    private var currentQueryKey: QueryKey {
        QueryKey(
            mode: mode,
            keyword: keyword,
            filter: filter,
            reviewFilter: reviewFilter,
            playlistID: keyword.isEmpty && mode == .playlists ? catalog.selectedID : nil
        )
    }

    var filterContext: WorksFilterContext {
        WorksFilterContext.resolve(isSearchActive: !keyword.isEmpty, mode: mode)
    }

    var summaryText: String? {
        let totalCount = page.pagination?.totalCount
        let countText = totalCount.map { "共 \($0) 部" }

        if !keyword.isEmpty {
            let parts = ["搜索：\(keyword)"] + filterParts(includeSort: true, countText: countText)
            return parts.joined(separator: " · ")
        }

        switch mode {
        case .favorites:
            var parts = [
                reviewFilter.status.title,
                reviewFilter.order.title,
                reviewFilter.sort.title(for: reviewFilter.order)
            ]
            if let countText { parts.append(countText) }
            return parts.joined(separator: " · ")
        case .playlists:
            guard let selectedPlaylist = catalog.selectedPlaylist else { return "播放列表" }
            let count = totalCount ?? selectedPlaylist.worksCount
            return "\(selectedPlaylist.displayName) · \(count) 个作品"
        case .latest:
            let parts = filterParts(includeSort: true, countText: countText)
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        case .popular, .recommended:
            let parts = filterParts(includeSort: false, countText: countText)
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
    }

    private func filterParts(includeSort: Bool, countText: String?) -> [String] {
        var parts: [String] = []
        if filter.hasSubtitle { parts.append("有字幕") }
        if includeSort, hasCustomSort { parts.append("\(filter.order.title) \(filter.sort.title)") }
        if let countText { parts.append(countText) }
        return parts
    }

    private var hasCustomSort: Bool {
        filter.order != WorksFilter.default.order || filter.sort != WorksFilter.default.sort
    }

    enum SearchUpdate: Equatable {
        case unchanged(searchText: String)
        case reload(searchText: String)
    }

    static func parsedStructuredKeyword(_ keyword: String) -> (prefixLabel: String, value: String)? {
        guard keyword.hasPrefix("$"), keyword.hasSuffix("$"), keyword.count > 3 else { return nil }
        let inner = keyword.dropFirst().dropLast()
        guard let colon = inner.firstIndex(of: ":") else { return nil }
        let prefix = String(inner[..<colon])
        let value = String(inner[inner.index(after: colon)...])
        guard !value.isEmpty else { return nil }
        switch prefix {
        case "tag": return ("标签", value)
        case "va": return ("声优", value)
        case "circle": return ("社团", value)
        default: return nil
        }
    }

    static func isStructuredKeyword(_ keyword: String) -> Bool {
        parsedStructuredKeyword(keyword) != nil
    }

    func submitSearchDraft(_ draft: String) -> SearchUpdate {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return clearSearchDraft()
        }
        keyword = trimmed
        return .reload(searchText: trimmed)
    }

    func clearSearchDraft() -> SearchUpdate {
        if !keyword.isEmpty, !Self.isStructuredKeyword(keyword) {
            keyword = ""
            return .reload(searchText: "")
        }
        return .unchanged(searchText: "")
    }

    func clearActiveKeyword() -> SearchUpdate {
        guard !keyword.isEmpty else { return .unchanged(searchText: "") }
        keyword = ""
        return .reload(searchText: "")
    }

    func applySearchQuery(_ query: String) -> SearchUpdate {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return clearSearchDraft()
        }
        keyword = trimmed
        let nextSearchText = Self.isStructuredKeyword(trimmed) ? "" : trimmed
        return .reload(searchText: nextSearchText)
    }

    func reload(token: String?, recommenderUUID: String?) async {
        await load(page: 1, token: token, recommenderUUID: recommenderUUID)
    }

    func load(
        page requestedPage: Int = 1,
        token: String?,
        recommenderUUID: String?
    ) async {
        let queryKey = currentQueryKey
        let isSameQuery = loadedQuery == queryKey
        guard requestedPage >= 1 else { return }
        if isSameQuery, let totalPages = page.pagination?.totalPages, requestedPage > totalPages { return }
        let keyword = keyword, mode = mode, filter = filter, reviewFilter = reviewFilter
        let didApply = await page.loadWorks(page: requestedPage, clearItemsOnFailure: !isSameQuery) {
            if !keyword.isEmpty {
                return try await self.client.searchWorks(keyword: keyword, page: requestedPage, filter: filter)
            }
            switch mode {
            case .latest:
                return try await self.client.fetchWorks(page: requestedPage, filter: filter)
            case .popular:
                return try await self.client.fetchPopular(page: requestedPage, filter: filter)
            case .favorites:
                guard let token else { throw ASMRClientError.loginRequired }
                return try await self.client.fetchFavorites(page: requestedPage, token: token, filter: reviewFilter)
            case .playlists:
                guard let token else { throw ASMRClientError.loginRequired }
                let id = try await self.catalog.ensureSelection(token: token)
                try Task.checkCancellation()
                return try await self.client.fetchPlaylistWorks(id: id, page: requestedPage, token: token)
            case .recommended:
                guard let token else { throw ASMRClientError.loginRequired }
                guard let recommenderUUID, !recommenderUUID.isEmpty else { throw ASMRClientError.missingRecommenderUuid }
                return try await self.client.fetchRecommended(page: requestedPage, uuid: recommenderUUID, token: token, filter: filter)
            }
        }
        if didApply {
            loadedQuery = QueryKey(
                mode: mode,
                keyword: keyword,
                filter: filter,
                reviewFilter: reviewFilter,
                playlistID: keyword.isEmpty && mode == .playlists ? catalog.selectedID : nil
            )
        } else if page.works.isEmpty {
            loadedQuery = nil
        }
    }
}
