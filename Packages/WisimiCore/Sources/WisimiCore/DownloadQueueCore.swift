import CryptoKit
import Foundation

public enum DownloadEntryState: String, Codable, Sendable, Equatable {
    case downloading
    case paused
    case completed
    case failed

    public var title: String {
        switch self {
        case .downloading: "下载中"
        case .paused: "已暂停"
        case .completed: "已下载"
        case .failed: "下载失败"
        }
    }

    public var symbol: String {
        switch self {
        case .downloading: "arrow.down.circle"
        case .paused: "pause.circle"
        case .completed: "checkmark.circle.fill"
        case .failed: "exclamationmark.circle"
        }
    }
}

public protocol DownloadQueueItem {
    var id: UUID { get }
    var localWorkID: UUID { get }
    var state: DownloadEntryState { get set }
    var received: Int64 { get }
    var expected: Int64 { get }
}

public struct DownloadQueueItemSnapshot: DownloadQueueItem, Equatable, Sendable {
    public let id: UUID
    public let workID: Int
    public let localWorkID: UUID
    public var state: DownloadEntryState
    public var received: Int64
    public var expected: Int64
    public var error: String?

    public init(
        id: UUID,
        workID: Int,
        localWorkID: UUID,
        state: DownloadEntryState,
        received: Int64 = 0,
        expected: Int64 = 0,
        error: String? = nil
    ) {
        self.id = id
        self.workID = workID
        self.localWorkID = localWorkID
        self.state = state
        self.received = received
        self.expected = expected
        self.error = error
    }

    public var progress: Double? {
        DownloadQueueCore.itemProgress(received: received, expected: expected)
    }
}

public enum DownloadCompletionError: Error, Equatable, Sendable {
    case emptyFile
    case sizeMismatch(expected: Int, actual: Int)

    public var userMessage: String {
        switch self {
        case .emptyFile: "下载文件为空"
        case .sizeMismatch: "文件不完整，请重试"
        }
    }
}

public enum DownloadQueueCore {
    public static let rootCoverFilenames = ["cover.jpg", "cover.jpeg", "cover.png", "cover.webp"]

    public static func entryKey(workID: Int, identity: String) -> String {
        let payload = "\(workID):\(identity)"
        return SHA256.hash(data: Data(payload.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public static func sanitizedPathComponent(_ raw: String, used: inout Set<String>) -> String {
        var base = raw.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "\0", with: "_")
        if base.isEmpty || base == "." || base == ".." {
            base = "_"
        }
        var candidate = base
        var suffix = 2
        let ext = (base as NSString).pathExtension
        let stem = ext.isEmpty ? base : (base as NSString).deletingPathExtension
        while !used.insert(candidate).inserted {
            candidate = ext.isEmpty ? "\(stem) (\(suffix))" : "\(stem) (\(suffix)).\(ext)"
            suffix += 1
        }
        return candidate
    }

    public static func isRootCoverFilename(_ relativePath: String) -> Bool {
        rootCoverFilenames.contains(relativePath.lowercased())
    }

    public static func safeCoverExtension(from url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        let allowed = ["jpg", "jpeg", "png", "webp", "gif"]
        return allowed.contains(ext) ? ext : "jpg"
    }

    public static func itemProgress(received: Int64, expected: Int64) -> Double? {
        expected > 0 ? min(1, max(0, Double(received) / Double(expected))) : nil
    }

    public static func aggregateProgress(for items: [(received: Int64, expected: Int64)]) -> Double? {
        guard !items.isEmpty, items.allSatisfy({ $0.expected > 0 }) else { return nil }
        let total = items.reduce(0.0) { $0 + Double($1.expected) }
        guard total > 0 else { return nil }
        let received = items.reduce(0.0) { $0 + Double(min(max($1.received, 0), $1.expected)) }
        return received / total
    }

    public static func validateDownloadedFileSize(
        _ actualSize: Int,
        expectedTrackSize: Int?
    ) throws(DownloadCompletionError) -> Int64 {
        guard actualSize > 0 else {
            throw .emptyFile
        }
        if let expectedTrackSize, expectedTrackSize > 0, actualSize != expectedTrackSize {
            throw .sizeMismatch(expected: expectedTrackSize, actual: actualSize)
        }
        return Int64(actualSize)
    }

    public static func pause<Item: DownloadQueueItem>(id: UUID, in items: inout [Item]) -> Int? {
        guard let index = items.firstIndex(where: { $0.id == id }),
              items[index].state == .downloading else { return nil }
        items[index].state = .paused
        return index
    }

    public static func pauseAll<Item: DownloadQueueItem>(localWorkID: UUID? = nil, in items: inout [Item]) -> [Int] {
        var indices: [Int] = []
        for index in items.indices
            where items[index].state == .downloading && (localWorkID == nil || items[index].localWorkID == localWorkID) {
            items[index].state = .paused
            indices.append(index)
        }
        return indices
    }

    public static func resume<Item: DownloadQueueItem>(id: UUID, in items: inout [Item]) -> Int? {
        guard let index = items.firstIndex(where: { $0.id == id }),
              items[index].state == .paused else { return nil }
        items[index].state = .downloading
        return index
    }

    public static func resumeAll<Item: DownloadQueueItem>(localWorkID: UUID? = nil, in items: inout [Item]) -> [Int] {
        var indices: [Int] = []
        for index in items.indices
            where items[index].state == .paused && (localWorkID == nil || items[index].localWorkID == localWorkID) {
            items[index].state = .downloading
            indices.append(index)
        }
        return indices
    }
}
