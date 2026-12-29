import Foundation
import Observation

@MainActor
@Observable
final class PlaylistCatalog {
    private(set) var playlists: [PlaylistSummary] = []
    private(set) var pagination: WorksPagination?
    private(set) var currentPage = 1
    private(set) var isLoadingMore = false
    var selectedID: String?
    private let client: ASMRClient
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var ownerToken: String?

    init(client: ASMRClient) { self.client = client }

    var selectedPlaylist: PlaylistSummary? {
        playlists.first { $0.id == selectedID }
    }

    var hasMore: Bool {
        guard let pagination else { return false }
        return currentPage < pagination.totalPages
    }

    func reset() {
        generation = UUID()
        ownerToken = nil
        playlists = []
        pagination = nil
        currentPage = 1
        isLoadingMore = false
        selectedID = nil
    }

    func syncToken(_ token: String?) {
        let normalized = Self.normalizedToken(token)
        guard ownerToken != normalized else { return }
        reset()
        ownerToken = normalized
    }

    func ensureSelection(token: String) async throws -> String {
        let id = try beginOperation(token: token)
        if let selectedPlaylist { return selectedPlaylist.id }
        let response = try await client.fetchPlaylists(page: 1, token: token)
        try checkActive(id)
        playlists = response.playlists
        pagination = response.pagination
        currentPage = response.pagination.currentPage
        guard let first = playlists.first else { throw ASMRClientError.noPlaylists }
        selectedID = first.id
        return first.id
    }

    func loadMore(token: String) async throws {
        let id = try beginOperation(token: token)
        guard hasMore, !isLoadingMore else { return }
        let nextPage = currentPage + 1
        isLoadingMore = true
        defer {
            if generation == id {
                isLoadingMore = false
            }
        }
        let response = try await client.fetchPlaylists(page: nextPage, token: token)
        try checkActive(id)
        let existingIDs = Set(playlists.map(\.id))
        let incoming = response.playlists.filter { !existingIDs.contains($0.id) }
        playlists.append(contentsOf: incoming)
        pagination = response.pagination
        currentPage = response.pagination.currentPage
    }

    func save(id: String?, name: String, privacy: Int, description: String, token: String) async throws -> PlaylistSummary {
        let generation = try beginOperation(token: token)
        let playlist: PlaylistSummary
        if let id {
            playlist = try await client.updatePlaylistMetadata(id: id, name: name, privacy: privacy, description: description, token: token)
        } else {
            playlist = try await client.createPlaylist(name: name, privacy: privacy, description: description, token: token)
        }
        try checkActive(generation)
        if let index = playlists.firstIndex(where: { $0.id == playlist.id }) {
            playlists[index] = playlist
        } else {
            playlists.append(playlist)
        }
        return playlist
    }

    func delete(id: String, token: String) async throws {
        let generation = try beginOperation(token: token)
        let deletedID = try await client.deletePlaylist(id: id, token: token)
        try checkActive(generation)
        playlists.removeAll { $0.id == deletedID }
        if selectedID == deletedID { selectedID = playlists.first?.id }
    }

    private static func normalizedToken(_ token: String?) -> String? {
        token.flatMap { $0.isEmpty ? nil : $0 }
    }

    private func beginOperation(token: String) throws -> UUID {
        try Task.checkCancellation()
        guard let normalized = Self.normalizedToken(token) else {
            throw CancellationError()
        }
        if let ownerToken {
            guard ownerToken == normalized else { throw CancellationError() }
        } else {
            ownerToken = normalized
        }
        return generation
    }

    private func checkActive(_ id: UUID) throws {
        try Task.checkCancellation()
        guard id == generation else { throw CancellationError() }
    }
}
