import Foundation

nonisolated struct LocalWorkMetadata: Codable, Sendable {
    var title: String?
    var circle: String?
    var duration: Double?
    var rating: Double?
    var sales: Int?
    var catalogCode: String?
    var tags: [String]?
    var voiceActors: [String]?
    var cover: String?
}

nonisolated struct LocalWorkEntry: Codable, Identifiable, Sendable {
    let id: UUID
    let importedAt: Date
    let folderName: String
    let metadata: LocalWorkMetadata
    let hasSubtitle: Bool
    let metadataWarning: String?
    var needsDLsiteSync: Bool = false
    var onlineWorkID: Int?
    var byteCount: Int64 = 0

    var title: String { Self.text(metadata.title) ?? folderName }

    func updating(
        metadata: LocalWorkMetadata,
        hasSubtitle: Bool? = nil,
        needsDLsiteSync: Bool,
        warning: String?,
        byteCount: Int64? = nil
    ) -> LocalWorkEntry {
        LocalWorkEntry(
            id: id,
            importedAt: importedAt,
            folderName: folderName,
            metadata: metadata,
            hasSubtitle: hasSubtitle ?? self.hasSubtitle,
            metadataWarning: warning,
            needsDLsiteSync: needsDLsiteSync,
            onlineWorkID: onlineWorkID,
            byteCount: byteCount ?? self.byteCount
        )
    }

    func presentation(in directory: URL) -> WorkPresentation {
        WorkPresentation(
            reference: .local(id), title: title, circle: Self.text(metadata.circle),
            duration: metadata.duration.flatMap { $0 >= 0 && Int(exactly: $0.rounded()) != nil ? $0 : nil },
            rating: metadata.rating.flatMap { (0...5).contains($0) ? $0 : nil },
            sales: metadata.sales.flatMap { $0 >= 0 ? $0 : nil }, catalogCode: Self.text(metadata.catalogCode),
            hasSubtitle: hasSubtitle, coverURL: metadata.cover.map { directory.appendingPathComponent($0) },
            tags: Self.names(metadata.tags), voiceActors: Self.names(metadata.voiceActors),
            byteCount: max(byteCount, 0)
        )
    }

    private static func text(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func names(_ values: [String]?) -> [NameItem] {
        var seen: Set<String> = []
        return (values ?? []).compactMap { value in
            guard let name = text(value), seen.insert(name).inserted else { return nil }
            return NameItem(id: FlexibleID(name), name: name)
        }
    }
}

nonisolated struct LocalImportPlan: Sendable {
    let source: URL
    let title: String
    let bytes: Int64
}

nonisolated struct DownloadWorkRecord: Codable, Sendable {
    var work: WorkDetail
    var tracks: [TrackNode]
    var coverFilename: String?
    var entries: [DownloadEntry]
}

nonisolated struct LocalWorkManifest: Codable, Sendable {
    let entry: LocalWorkEntry
    let tracks: [TrackNode]
    var downloadRecord: DownloadWorkRecord?
}

enum LocalLibraryError: LocalizedError {
    case accessDenied, noMedia, insufficientSpace

    var errorDescription: String? {
        switch self {
        case .accessDenied: "无法读取所选文件夹，请在「文件」中重新选择。"
        case .noMedia: "这个文件夹中没有可导入的音频或 MP4。"
        case .insufficientSpace: "设备空间不足，无法导入此作品。"
        }
    }
}
