import CryptoKit
import Foundation

public enum NarrationSkipParseError: Error, Equatable, Sendable {
    case missingJSONObject
}

public struct NarrationSkipResponse: Decodable, Sendable, Equatable {
    public let skip: [Int]

    public init(skip: [Int]) {
        self.skip = skip
    }

    public static func parse(from rawContent: String, itemCount: Int) throws -> Set<Int> {
        let cleaned = stripCodeFences(rawContent)
        guard let start = cleaned.firstIndex(of: "{"),
              let end = cleaned.lastIndex(of: "}"),
              start <= end else {
            throw NarrationSkipParseError.missingJSONObject
        }
        let jsonSlice = String(cleaned[start...end])
        let decoded = try JSONDecoder().decode(NarrationSkipResponse.self, from: Data(jsonSlice.utf8))
        guard itemCount > 0 else { return [] }
        let validRange = 0..<itemCount
        return Set(decoded.skip.filter { validRange.contains($0) })
    }

    public static func isHighSkipRatio(
        skippedCount: Int,
        itemCount: Int,
        threshold: Double = 0.85
    ) -> Bool {
        itemCount > 0 && Double(skippedCount) / Double(itemCount) > threshold
    }

    private static func stripCodeFences(_ raw: String) -> String {
        raw.replacingOccurrences(of: "```json", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "```", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public struct NarrationSkipMap: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let contentFingerprint: String
    public let modelID: String
    public let promptVersion: Int
    public let skippedIndices: Set<Int>
    public let completedBatches: Int
    public let totalBatches: Int
    public let createdAt: Date

    public init(
        schemaVersion: Int = currentSchemaVersion,
        contentFingerprint: String,
        modelID: String,
        promptVersion: Int,
        skippedIndices: Set<Int>,
        completedBatches: Int,
        totalBatches: Int,
        createdAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.contentFingerprint = contentFingerprint
        self.modelID = modelID
        self.promptVersion = promptVersion
        self.skippedIndices = skippedIndices
        self.completedBatches = completedBatches
        self.totalBatches = totalBatches
        self.createdAt = createdAt
    }

    public var isComplete: Bool {
        completedBatches >= totalBatches && totalBatches > 0
    }

    public func isValid(
        for fingerprint: String,
        expectedModelID: String,
        expectedPromptVersion: Int
    ) -> Bool {
        schemaVersion == Self.currentSchemaVersion
            && contentFingerprint == fingerprint
            && modelID == expectedModelID
            && promptVersion == expectedPromptVersion
    }
}

public enum NarrationSkipFingerprint {
    public static let currentPromptVersion = 1
    public static let batchSize = 100
    public static let contextLineCount = 2

    public static func narrationLines(for subtitles: [SubtitleLine]) -> [String] {
        subtitles.map(\.narrationText)
    }

    public static func compute(
        narrationLines: [String],
        modelID: String,
        promptVersion: Int = currentPromptVersion
    ) -> String {
        var hasher = SHA256()
        updateLengthPrefixed(String(promptVersion), into: &hasher)
        updateLengthPrefixed(modelID, into: &hasher)
        var lineCount = UInt64(narrationLines.count).bigEndian
        withUnsafeBytes(of: &lineCount) { hasher.update(bufferPointer: $0) }
        for line in narrationLines {
            updateLengthPrefixed(line, into: &hasher)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func compute(
        subtitles: [SubtitleLine],
        modelID: String,
        promptVersion: Int = currentPromptVersion
    ) -> String {
        compute(
            narrationLines: narrationLines(for: subtitles),
            modelID: modelID,
            promptVersion: promptVersion
        )
    }

    public static func batchOrder(
        totalCount: Int,
        batchSize: Int = batchSize,
        prioritizedLineIndex: Int?
    ) -> [Range<Int>] {
        guard totalCount > 0, batchSize > 0 else { return [] }
        var ranges: [Range<Int>] = []
        ranges.reserveCapacity((totalCount + batchSize - 1) / batchSize)
        var start = 0
        while start < totalCount {
            let end = min(start + batchSize, totalCount)
            ranges.append(start..<end)
            start = end
        }
        if let prioritizedLineIndex, (0..<totalCount).contains(prioritizedLineIndex) {
            let batchIndex = prioritizedLineIndex / batchSize
            if batchIndex > 0 {
                let prioritized = ranges.remove(at: batchIndex)
                ranges.insert(prioritized, at: 0)
            }
        }
        return ranges
    }

    private static func updateLengthPrefixed(_ value: String, into hasher: inout SHA256) {
        let bytes = Data(value.utf8)
        var byteCount = UInt64(bytes.count).bigEndian
        withUnsafeBytes(of: &byteCount) { hasher.update(bufferPointer: $0) }
        hasher.update(data: bytes)
    }
}
