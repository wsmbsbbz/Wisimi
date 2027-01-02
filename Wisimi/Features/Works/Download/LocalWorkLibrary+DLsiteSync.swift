import Foundation
import OSLog
import WisimiCore

extension LocalWorkLibrary {
    func syncPendingDLsiteMetadataIfNeeded() async -> Bool {
        do {
            try loadCatalogIfNeeded()
        } catch {
            Self.logger.error("同步 DLsite 元数据前加载目录失败（\(error.localizedDescription, privacy: .public)）")
            return false
        }
        var didUpdate = false
        var attemptedIDs: Set<UUID> = []
        while !Task.isCancelled {
            guard let entry = (catalog ?? []).first(where: { $0.needsDLsiteSync && !attemptedIDs.contains($0.id) }) else {
                break
            }
            attemptedIDs.insert(entry.id)
            if await performDLsiteSync(for: entry) {
                didUpdate = true
            }
        }
        return didUpdate
    }

    private func performDLsiteSync(for entry: LocalWorkEntry) async -> Bool {
        guard entry.onlineWorkID == nil, let rjCode = RJCodeExtractor.extract(from: entry.folderName) else {
            clearPendingDLsiteSync(for: entry, context: "missing-rj-code")
            return false
        }
        let root = contentDirectory(for: entry.id)
        let jsonURL = root.appendingPathComponent("wisimi.json")
        if files.fileExists(atPath: jsonURL.path) {
            clearPendingDLsiteSync(for: entry, context: "existing-wisimi-json")
            return false
        }

        do {
            let result = try await dlsiteClient.fetchMetadata(for: rjCode)
            try Task.checkCancellation()
            guard files.fileExists(atPath: workDirectory(entry.id).path) else { return false }

            var merged = result.metadata
            merged.duration = merged.duration ?? entry.metadata.duration
            merged.cover = entry.metadata.cover
            if merged.cover == nil, let coverURL = result.coverURL {
                do {
                    let coverData = try await dlsiteClient.downloadCover(from: coverURL)
                    try Task.checkCancellation()
                    guard files.fileExists(atPath: workDirectory(entry.id).path) else { return false }
                    let ext = DownloadQueueCore.safeCoverExtension(from: coverURL)
                    let coverName = "cover.\(ext)"
                    try coverData.write(to: root.appendingPathComponent(coverName), options: .atomic)
                    merged.cover = coverName
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    if let urlError = error as? URLError, urlError.code == .cancelled {
                        throw CancellationError()
                    }
                    Self.logger.warning("下载或写入 DLsite 封面失败（\(DiagnosticRedactor.shortHash(rjCode), privacy: .public)）：\(error.localizedDescription, privacy: .public)")
                }
                try Task.checkCancellation()
            }

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(merged).write(to: jsonURL, options: .atomic)
            try mutateEntry(id: entry.id) { fresh in
                var latestMerged = merged
                latestMerged.duration = latestMerged.duration ?? fresh.metadata.duration
                latestMerged.cover = fresh.metadata.cover ?? latestMerged.cover
                return fresh.updating(metadata: latestMerged, needsDLsiteSync: false, warning: nil)
            }
            try refreshCachedByteCount(for: entry.id)
            return true
        } catch DLsiteMetadataError.notFound {
            guard files.fileExists(atPath: workDirectory(entry.id).path) else { return false }
            clearPendingDLsiteSync(for: entry, context: "dlsite-not-found")
            return false
        } catch is CancellationError {
            return false
        } catch {
            Self.logger.warning("同步 DLsite 元数据失败（\(DiagnosticRedactor.shortHash(rjCode), privacy: .public)）：\(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func clearPendingDLsiteSync(for entry: LocalWorkEntry, context: String) {
        do {
            try mutateEntry(id: entry.id) { fresh in
                fresh.updating(metadata: fresh.metadata, needsDLsiteSync: false, warning: fresh.metadataWarning)
            }
        } catch {
            Self.logger.error("清除 DLsite 同步标记失败（\(context, privacy: .public)）：\(error.localizedDescription, privacy: .public)")
        }
    }
}
