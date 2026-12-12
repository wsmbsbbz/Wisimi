import Foundation

/// Per-work playback checkpoint persisted for work-level resume entry points.
public struct WorkPlaybackProgress: Codable, Equatable, Sendable {
    public static let minimumResumePosition: TimeInterval = 5
    public static let completionRemainingThreshold: TimeInterval = 5
    public static let maxStoredWorks = 50

    public let workKey: String
    public let onlineWorkID: Int?
    public let localWorkID: UUID?
    public let trackID: String
    public let trackTitle: String
    public let position: TimeInterval
    public let duration: TimeInterval?
    public let updatedAt: Date

    public init(
        workKey: String,
        onlineWorkID: Int?,
        localWorkID: UUID?,
        trackID: String,
        trackTitle: String,
        position: TimeInterval,
        duration: TimeInterval?,
        updatedAt: Date = Date()
    ) {
        self.workKey = workKey
        self.onlineWorkID = onlineWorkID
        self.localWorkID = localWorkID
        self.trackID = trackID
        self.trackTitle = trackTitle
        self.position = position
        self.duration = duration
        self.updatedAt = updatedAt
    }

    public var isResumable: Bool {
        Self.isResumable(position: position, duration: duration)
    }

    public var remainingSeconds: TimeInterval? {
        guard let duration, duration.isFinite, duration > 0, position.isFinite else { return nil }
        return max(0, duration - max(0, position))
    }

    public var progressFraction: Double {
        guard let duration, duration.isFinite, duration > 0, position.isFinite else { return 0 }
        return min(max(position / duration, 0), 1)
    }

    public var formattedPosition: String {
        Self.formattedTimestamp(position)
    }

    public var formattedSummary: String {
        guard let remaining = remainingSeconds, remaining > 0 else {
            return formattedPosition
        }
        let remainingMinutes = max(1, Int(ceil(remaining / 60)))
        return "\(formattedPosition) · 剩 \(remainingMinutes) 分钟"
    }

    public static func isResumable(position: TimeInterval, duration: TimeInterval?) -> Bool {
        guard position.isFinite, position >= minimumResumePosition else { return false }
        if let duration, duration.isFinite, duration > 0 {
            return (duration - position) >= completionRemainingThreshold
        }
        return true
    }

    public static func primaryKey(onlineWorkID: Int?, localWorkID: UUID?) -> String? {
        if let onlineWorkID {
            return "online:\(onlineWorkID)"
        }
        if let localWorkID {
            return "local:\(localWorkID.uuidString)"
        }
        return nil
    }

    public static func lookupKeys(onlineWorkID: Int?, localWorkID: UUID?) -> [String] {
        var keys: [String] = []
        if let onlineWorkID {
            keys.append("online:\(onlineWorkID)")
        }
        if let localWorkID {
            keys.append("local:\(localWorkID.uuidString)")
        }
        return keys
    }

    public static func formattedTimestamp(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds.rounded(.towardZero))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let remainingSeconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, remainingSeconds)
        }
        return String(format: "%02d:%02d", minutes, remainingSeconds)
    }
}

/// Bounded LRU collection mapping work keys to their latest resumable playback checkpoint.
public struct WorkPlaybackProgressIndex: Codable, Equatable, Sendable {
    public private(set) var entries: [String: WorkPlaybackProgress]

    public init(entries: [String: WorkPlaybackProgress] = [:]) {
        self.entries = entries
    }

    public func progress(onlineWorkID: Int?, localWorkID: UUID?) -> WorkPlaybackProgress? {
        matchingEntries(onlineWorkID: onlineWorkID, localWorkID: localWorkID)
            .filter(\.isResumable)
            .max { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt {
                    return lhs.updatedAt < rhs.updatedAt
                }
                return lhs.workKey < rhs.workKey
            }
    }

    @discardableResult
    public mutating func upsert(
        onlineWorkID: Int?,
        localWorkID: UUID?,
        trackID: String,
        trackTitle: String,
        position: TimeInterval,
        duration: TimeInterval?,
        updatedAt: Date = Date(),
        maxCount: Int = WorkPlaybackProgress.maxStoredWorks
    ) -> WorkPlaybackProgress? {
        guard let key = WorkPlaybackProgress.primaryKey(onlineWorkID: onlineWorkID, localWorkID: localWorkID),
              WorkPlaybackProgress.isResumable(position: position, duration: duration) else {
            return nil
        }

        let resolvedDuration: TimeInterval? = {
            guard let duration, duration.isFinite, duration > 0 else { return nil }
            return duration
        }()

        let existing = matchingEntries(onlineWorkID: onlineWorkID, localWorkID: localWorkID)
        let preservedOnlineID = onlineWorkID ?? existing.compactMap(\.onlineWorkID).first
        let preservedLocalID = localWorkID ?? existing.compactMap(\.localWorkID).first
        let canonicalKey = WorkPlaybackProgress.primaryKey(
            onlineWorkID: preservedOnlineID,
            localWorkID: preservedLocalID
        ) ?? key

        for obsolete in existing {
            entries.removeValue(forKey: obsolete.workKey)
        }

        let item = WorkPlaybackProgress(
            workKey: canonicalKey,
            onlineWorkID: preservedOnlineID,
            localWorkID: preservedLocalID,
            trackID: trackID,
            trackTitle: trackTitle,
            position: position,
            duration: resolvedDuration,
            updatedAt: updatedAt
        )
        entries[canonicalKey] = item
        trimIfNeeded(maxCount: max(1, maxCount))
        return item
    }

    @discardableResult
    public mutating func remove(onlineWorkID: Int?, localWorkID: UUID?) -> Bool {
        let matches = matchingEntries(onlineWorkID: onlineWorkID, localWorkID: localWorkID)
        guard !matches.isEmpty else { return false }
        for match in matches {
            entries.removeValue(forKey: match.workKey)
        }
        return true
    }

    @discardableResult
    public mutating func removeIfMatches(
        localWorkID: UUID,
        onlineWorkID: Int?,
        trackID: String?,
        trackTitle: String? = nil
    ) -> Bool {
        guard let trackID else {
            return remove(onlineWorkID: onlineWorkID, localWorkID: localWorkID)
        }
        let matches = matchingEntries(onlineWorkID: onlineWorkID, localWorkID: localWorkID)
            .filter { entry in
                entry.trackID == trackID || (trackTitle != nil && entry.trackTitle == trackTitle)
            }
        guard !matches.isEmpty else { return false }
        for match in matches {
            entries.removeValue(forKey: match.workKey)
        }
        return true
    }

    private func matchingEntries(onlineWorkID: Int?, localWorkID: UUID?) -> [WorkPlaybackProgress] {
        let candidateKeys = Set(WorkPlaybackProgress.lookupKeys(onlineWorkID: onlineWorkID, localWorkID: localWorkID))
        return entries.values.filter { entry in
            candidateKeys.contains(entry.workKey)
                || (onlineWorkID != nil && entry.onlineWorkID == onlineWorkID)
                || (localWorkID != nil && entry.localWorkID == localWorkID)
        }
    }

    private mutating func trimIfNeeded(maxCount: Int) {
        guard entries.count > maxCount else { return }
        let sorted = entries.values.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            return lhs.workKey < rhs.workKey
        }
        entries = Dictionary(uniqueKeysWithValues: sorted.prefix(maxCount).map { ($0.workKey, $0) })
    }
}
