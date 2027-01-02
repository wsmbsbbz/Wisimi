import Foundation

nonisolated struct WorkCatalogPage: Sendable {
    let works: [WorkPresentation]
    let pagination: WorksPagination
    let unreadableCount: Int
    var totalBytes: Int64 = 0
}

nonisolated struct WorkPresentation: Equatable, Identifiable, Sendable {
    let reference: WorkReference
    let title: String
    let circle: String?
    let duration: Double?
    let rating: Double?
    let sales: Int?
    let catalogCode: String?
    let hasSubtitle: Bool
    let coverURL: URL?
    let tags: [NameItem]
    let voiceActors: [NameItem]
    var catalogMainCoverURL: URL?
    var byteCount: Int64?

    var id: WorkReference { reference }

    var trimmedCircleName: String? {
        guard let trimmed = circle?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    var trimmedVoiceActors: [NameItem] {
        NameItem.deduplicatingIDs(voiceActors)
    }

    var trimmedTags: [NameItem] {
        NameItem.deduplicatingIDs(tags)
    }

    var formattedDiskUsage: String? {
        byteCount.map { max($0, 0).formattedFileSize }
    }

    func catalogCoverURLs(pixelSize: CGSize) -> [URL] {
        guard let coverURL else { return catalogMainCoverURL.map { [$0] } ?? [] }
        // A 4:3 card can use the service's 240 px thumbnail without upscaling up to 240×180.
        guard pixelSize.width > 240 || pixelSize.height > 180,
              let catalogMainCoverURL, catalogMainCoverURL != coverURL else { return [coverURL] }
        return [catalogMainCoverURL, coverURL]
    }
}

extension WorkSummary {
    var presentation: WorkPresentation {
        WorkPresentation(
            reference: .asmrOne(id),
            title: title,
            circle: name,
            duration: duration,
            rating: rateAverage,
            sales: nil,
            catalogCode: nil,
            hasSubtitle: hasSubtitle,
            coverURL: thumbnailCoverURL,
            tags: tags,
            voiceActors: vas,
            catalogMainCoverURL: mainCoverURL
        )
    }
}

extension WorkDetail {
    var presentation: WorkPresentation {
        WorkPresentation(
            reference: .asmrOne(id),
            title: title,
            circle: name,
            duration: duration,
            rating: rateAverage,
            sales: dlCount,
            catalogCode: rjCode,
            hasSubtitle: hasSubtitle,
            coverURL: mainCoverURL,
            tags: tags,
            voiceActors: vas
        )
    }
}

nonisolated struct SourceWork: Sendable {
    let work: WorkPresentation
    let tracks: [TrackNode]
    var metadataWarning: String?
    var onlineWorkID: Int?
}

@MainActor
struct WorkSource {
    let client: ASMRClient
    let library: LocalWorkLibrary

    func loadWork(_ reference: WorkReference) async throws -> SourceWork {
        switch reference {
        case .asmrOne(let id):
            let (work, tracks) = try await client.fetchWorkWithTracks(id: id)
            return SourceWork(work: work.presentation, tracks: tracks, onlineWorkID: id)
        case .local(let id):
            return try await library.loadWork(id)
        }
    }

    func subtitleText(at url: URL) async throws -> String {
        if url.isFileURL {
            let data = try await Data.load(from: url, maxBytes: TrackTextDecoder.defaultMaxBytes)
            return try await Task.detached(priority: .userInitiated) {
                try TrackTextDecoder.decode(data, maxBytes: TrackTextDecoder.defaultMaxBytes)
            }.value
        }
        return try await client.fetchText(url)
    }
}
