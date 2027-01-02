import Foundation
import WisimiCore

nonisolated enum DetailHeroStatItem: Equatable, Hashable, Sendable {
    case rating(String)
    case catalogCode(String, copyLabel: String)
    case duration(String)
    case subtitle
    case sales(String)
    case diskUsage(String)
}

nonisolated struct DetailHeroMetrics: Equatable, Sendable {
    private static let posixLocale = Locale(identifier: "en_US_POSIX")
    private static let groupingLocale = Locale(identifier: "en_US")

    let voiceActorNames: [String]
    let circleName: String?
    let ratingText: String?
    let catalogCode: String?
    let catalogCopyLabel: String
    let durationText: String?
    let hasSubtitle: Bool
    let salesText: String?
    let diskUsageText: String?
    let tagNames: [String]
    let statItems: [DetailHeroStatItem]

    var hasCreatorLine: Bool {
        !voiceActorNames.isEmpty || circleName != nil
    }

    var voiceActorsDisplayText: String? {
        voiceActorNames.isEmpty ? nil : voiceActorNames.joined(separator: "、")
    }

    init(work: WorkPresentation, onlineWorkID: Int? = nil) {
        let voiceActorNames = Self.uniqueTrimmedNames(work.voiceActors)
        let circleName = Self.trimmed(work.circle)
        let ratingText = Self.formattedRating(work.rating)
        let catalogCode = Self.trimmed(work.catalogCode) ?? onlineWorkID.map { "RJ\($0)" }
        let isRJCode = work.reference.onlineID != nil
            || onlineWorkID != nil
            || (catalogCode?.uppercased().hasPrefix("RJ") ?? false)
        let catalogCopyLabel = isRJCode ? "RJ 号" : "作品编号"
        let durationText = Self.formattedDuration(work.duration)
        let hasSubtitle = work.hasSubtitle
        let salesText = Self.formattedSales(work.sales)
        let diskUsageText = work.formattedDiskUsage
        let tagNames = Self.uniqueTrimmedNames(work.tags)

        var items: [DetailHeroStatItem] = []
        if let ratingText {
            items.append(.rating(ratingText))
        }
        if let catalogCode {
            items.append(.catalogCode(catalogCode, copyLabel: catalogCopyLabel))
        }
        if let durationText {
            items.append(.duration(durationText))
        }
        if hasSubtitle {
            items.append(.subtitle)
        }
        if let salesText {
            items.append(.sales(salesText))
        }
        if let diskUsageText {
            items.append(.diskUsage(diskUsageText))
        }

        self.voiceActorNames = voiceActorNames
        self.circleName = circleName
        self.ratingText = ratingText
        self.catalogCode = catalogCode
        self.catalogCopyLabel = catalogCopyLabel
        self.durationText = durationText
        self.hasSubtitle = hasSubtitle
        self.salesText = salesText
        self.diskUsageText = diskUsageText
        self.tagNames = tagNames
        self.statItems = items
    }

    private static func trimmed(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func uniqueTrimmedNames(_ items: [NameItem]) -> [String] {
        var seen: Set<String> = []
        return items.compactMap { item in
            guard let name = trimmed(item.name), seen.insert(name).inserted else {
                return nil
            }
            return name
        }
    }

    private static func formattedRating(_ rating: Double?) -> String? {
        guard let rating, rating.isFinite, rating > 0 else { return nil }
        return String(format: "%.1f", locale: posixLocale, rating)
    }

    private static func formattedDuration(_ duration: Double?) -> String? {
        guard let duration, duration.isFinite, duration > 0 else { return nil }
        return PlayerTimelineIndex.formatPlaybackTime(duration)
    }

    private static func formattedSales(_ sales: Int?) -> String? {
        guard let sales, sales >= 0 else { return nil }
        let count = sales.formatted(.number.grouping(.automatic).locale(groupingLocale))
        return "\(count) 售"
    }
}
