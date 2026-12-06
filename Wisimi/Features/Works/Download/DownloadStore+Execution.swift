import Foundation
import WisimiCore

extension DownloadStore: URLSessionDownloadDelegate {
    func start(_ entry: DownloadEntry) {
        guard let url = entry.track.downloadSourceURL else { return }
        guard url.scheme == "https" || url.scheme == "http" else {
            finish(entry.id, staged: nil, error: "不支持的下载地址")
            return
        }
        lastProgressUpdate.removeValue(forKey: entry.id)
        let task = session.downloadTask(with: url)
        task.taskDescription = entry.id.uuidString
        tasks[entry.id] = task
        task.resume()
    }

    func finish(_ id: UUID, staged: URL?, error: String?) {
        defer { if let staged { try? FileManager.default.removeItem(at: staged) } }
        tasks.removeValue(forKey: id)
        lastProgressUpdate.removeValue(forKey: id)
        guard let index = entries.firstIndex(where: { $0.id == id }),
              entries[index].state == .downloading || entries[index].state == .paused else { return }
        do {
            if let error { throw DownloadError(message: error) }
            guard let staged else { throw DownloadError(message: "没有收到文件") }
            let size = try staged.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            let validatedSize: Int64
            do {
                validatedSize = try DownloadQueueCore.validateDownloadedFileSize(
                    size,
                    expectedTrackSize: entries[index].track.size
                )
            } catch {
                throw DownloadError(message: error.userMessage)
            }
            let destination = fileURL(for: entries[index])
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: staged)
            } else {
                try FileManager.default.moveItem(at: staged, to: destination)
            }
            entries[index].received = validatedSize
            entries[index].expected = validatedSize
            entries[index].state = .completed
            entries[index].error = nil
            let entry = entries[index]
            if let workIdx = works.firstIndex(where: { $0.localWorkID == entry.localWorkID }),
               works[workIdx].coverFilename == nil,
               DownloadQueueCore.isRootCoverFilename(entry.relativePath) {
                works[workIdx].coverFilename = entry.relativePath
            }
        } catch {
            entries[index].state = .failed
            entries[index].error = error.localizedDescription
        }
        let didComplete = entries[index].state == .completed
        if !persist(localWorkIDs: didComplete ? [entries[index].localWorkID] : []), didComplete {
            entries[index].state = .failed
            entries[index].error = "文件已保存，但下载记录保存失败，请重启应用恢复"
        }
        if entries[index].state == .completed {
            notifyCatalogChanged()
        }
    }

    func downloadCoverIfNeeded(for saved: DownloadedWork) {
        let localWorkID = saved.localWorkID
        guard saved.coverFilename == nil,
              coverTasks[localWorkID] == nil,
              let coverURL = saved.work.mainCoverURL,
              coverURL.scheme == "https" || coverURL.scheme == "http" else { return }
        let hasPendingCover = entries.contains {
            $0.localWorkID == localWorkID && DownloadQueueCore.isRootCoverFilename($0.relativePath)
        }
        guard !hasPendingCover else { return }
        let ext = DownloadQueueCore.safeCoverExtension(from: coverURL)
        let coverFilename = "cover.\(ext)"
        let coverSession = self.coverSession!
        coverTasks[localWorkID] = Task { [weak self] in
            defer { self?.coverTasks.removeValue(forKey: localWorkID) }
            do {
                let (data, response) = try await coverSession.data(from: coverURL)
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse,
                      200..<300 ~= http.statusCode,
                      http.mimeType != "text/html",
                      !data.isEmpty,
                      let self,
                      let index = self.works.firstIndex(where: { $0.localWorkID == localWorkID }),
                      self.works[index].coverFilename == nil else { return }
                let filesDir = self.filesDirectory(for: localWorkID)
                try FileManager.default.createDirectory(at: filesDir, withIntermediateDirectories: true)
                try data.write(to: filesDir.appendingPathComponent(coverFilename), options: .atomic)
                self.works[index].coverFilename = coverFilename
                if self.persist(localWorkIDs: [localWorkID]) {
                    self.notifyCatalogChanged()
                }
            } catch {}
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard let id = downloadTask.taskDescription.flatMap(UUID.init(uuidString:)) else { return }
        Task { @MainActor in
            guard let index = self.entries.firstIndex(where: { $0.id == id }),
                  self.entries[index].state == .downloading || self.entries[index].state == .paused else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let isComplete = totalBytesExpectedToWrite > 0 && totalBytesWritten == totalBytesExpectedToWrite
            if let last = self.lastProgressUpdate[id], !isComplete, now - last < 0.25 { return }
            self.lastProgressUpdate[id] = now
            self.entries[index].received = totalBytesWritten
            if totalBytesExpectedToWrite > 0 { self.entries[index].expected = totalBytesExpectedToWrite }
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let id = downloadTask.taskDescription.flatMap(UUID.init(uuidString:)) else { return }
        let staged = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var failure: String?
        do {
            guard let response = downloadTask.response as? HTTPURLResponse, 200..<300 ~= response.statusCode else {
                throw DownloadError(message: "服务器返回异常，请重试")
            }
            if downloadTask.response?.mimeType == "text/html" {
                throw DownloadError(message: "服务器返回了网页，请重试")
            }
            try FileManager.default.moveItem(at: location, to: staged)
        } catch { failure = error.localizedDescription }
        let result = failure
        Task { @MainActor in self.finish(id, staged: staged, error: result) }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let id = task.taskDescription.flatMap(UUID.init(uuidString:)) else { return }
        let message = error.localizedDescription
        Task { @MainActor in self.finish(id, staged: nil, error: message) }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            self.backgroundCompletion?()
            self.backgroundCompletion = nil
        }
    }
}

private struct DownloadError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
