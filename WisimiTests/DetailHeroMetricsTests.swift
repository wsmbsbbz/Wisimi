import Foundation
import Testing
@testable import Wisimi

@Suite("DetailHeroMetrics")
struct DetailHeroMetricsTests {
    private static func makeWork(
        reference: WorkReference = .asmrOne(123_456),
        title: String = "测试作品",
        circle: String? = "夜风社团",
        duration: Double? = 3725,
        rating: Double? = 4.82,
        sales: Int? = 1284,
        catalogCode: String? = "RJ123456",
        hasSubtitle: Bool = true,
        tags: [String] = ["耳语", "助眠"],
        voiceActors: [String] = ["花泽", "早见"],
        byteCount: Int64? = nil
    ) -> WorkPresentation {
        WorkPresentation(
            reference: reference,
            title: title,
            circle: circle,
            duration: duration,
            rating: rating,
            sales: sales,
            catalogCode: catalogCode,
            hasSubtitle: hasSubtitle,
            coverURL: nil,
            tags: tags.enumerated().map { NameItem(id: FlexibleID("t-\($0.offset)"), name: $0.element) },
            voiceActors: voiceActors.enumerated().map { NameItem(id: FlexibleID("v-\($0.offset)"), name: $0.element) },
            byteCount: byteCount
        )
    }

    @Test("Derives complete metrics and stat items in display order")
    func fullMetricsDerivation() {
        let work = Self.makeWork()
        let metrics = DetailHeroMetrics(work: work)

        #expect(metrics.voiceActorNames == ["花泽", "早见"])
        #expect(metrics.voiceActorsDisplayText == "花泽、早见")
        #expect(metrics.circleName == "夜风社团")
        #expect(metrics.hasCreatorLine)
        #expect(metrics.ratingText == "4.8")
        #expect(metrics.catalogCode == "RJ123456")
        #expect(metrics.catalogCopyLabel == "RJ 号")
        #expect(metrics.durationText == "1:02:05")
        #expect(metrics.hasSubtitle)
        #expect(metrics.salesText == "1,284 售")
        #expect(metrics.tagNames == ["耳语", "助眠"])
        #expect(metrics.statItems == [
            .rating("4.8"),
            .catalogCode("RJ123456", copyLabel: "RJ 号"),
            .duration("1:02:05"),
            .subtitle,
            .sales("1,284 售")
        ])
    }

    @Test("Omits zero, negative, and non-finite rating and duration; handles missing fields")
    func edgeCasesForRatingDurationAndSales() {
        let zeroAndMissing = Self.makeWork(
            reference: .local(UUID()),
            circle: nil,
            duration: nil,
            rating: 0,
            sales: nil,
            catalogCode: nil,
            hasSubtitle: false,
            tags: [],
            voiceActors: []
        )
        let metrics = DetailHeroMetrics(work: zeroAndMissing)

        #expect(metrics.voiceActorNames.isEmpty)
        #expect(metrics.voiceActorsDisplayText == nil)
        #expect(metrics.circleName == nil)
        #expect(!metrics.hasCreatorLine)
        #expect(metrics.ratingText == nil)
        #expect(metrics.catalogCode == nil)
        #expect(metrics.catalogCopyLabel == "作品编号")
        #expect(metrics.durationText == nil)
        #expect(!metrics.hasSubtitle)
        #expect(metrics.salesText == nil)
        #expect(metrics.tagNames.isEmpty)
        #expect(metrics.statItems.isEmpty)

        let invalidNumbers = Self.makeWork(
            duration: 0,
            rating: -1,
            sales: -5
        )
        let invalidMetrics = DetailHeroMetrics(work: invalidNumbers)
        #expect(invalidMetrics.ratingText == nil)
        #expect(invalidMetrics.durationText == nil)
        #expect(invalidMetrics.salesText == nil)

        let nonFinite = Self.makeWork(
            duration: .infinity,
            rating: .nan,
            sales: 0
        )
        let nonFiniteMetrics = DetailHeroMetrics(work: nonFinite)
        #expect(nonFiniteMetrics.ratingText == nil)
        #expect(nonFiniteMetrics.durationText == nil)
        #expect(nonFiniteMetrics.salesText == "0 售")

        let shortDuration = Self.makeWork(duration: 125)
        #expect(DetailHeroMetrics(work: shortDuration).durationText == "02:05")
    }

    @Test("Falls back to RJ catalog code from onlineWorkID when work catalogCode is nil or blank")
    func catalogCodeFallbackFromOnlineWorkID() {
        let localID = UUID()
        let missingCode = Self.makeWork(
            reference: .local(localID),
            catalogCode: nil
        )
        let fallbackMetrics = DetailHeroMetrics(work: missingCode, onlineWorkID: 987_654)
        #expect(fallbackMetrics.catalogCode == "RJ987654")
        #expect(fallbackMetrics.catalogCopyLabel == "RJ 号")

        let blankCode = Self.makeWork(
            reference: .local(localID),
            catalogCode: "   \n  "
        )
        let blankFallback = DetailHeroMetrics(work: blankCode, onlineWorkID: 654_321)
        #expect(blankFallback.catalogCode == "RJ654321")
        #expect(blankFallback.catalogCopyLabel == "RJ 号")

        let explicitCode = Self.makeWork(
            reference: .local(localID),
            catalogCode: "VJ001234"
        )
        let explicitMetrics = DetailHeroMetrics(work: explicitCode, onlineWorkID: nil)
        #expect(explicitMetrics.catalogCode == "VJ001234")
        #expect(explicitMetrics.catalogCopyLabel == "作品编号")

        let explicitRJLocal = Self.makeWork(
            reference: .local(localID),
            catalogCode: "RJ001234"
        )
        let explicitRJMetrics = DetailHeroMetrics(work: explicitRJLocal, onlineWorkID: nil)
        #expect(explicitRJMetrics.catalogCode == "RJ001234")
        #expect(explicitRJMetrics.catalogCopyLabel == "RJ 号")
    }

    @Test("Trims whitespace, drops blank entries, deduplicates in order, and preserves 20+ tags")
    func whitespaceFilteringAndFullTagPreservation() {
        let rawTags = (1...24).map { "  标签\($0)  " } + ["", "   ", "\t\n", "标签1"]
        let work = Self.makeWork(
            circle: "  夜风社团 \n",
            tags: rawTags,
            voiceActors: ["  声优A ", "", "   ", "声优B\n", "声优A"]
        )
        let metrics = DetailHeroMetrics(work: work)

        #expect(metrics.circleName == "夜风社团")
        #expect(metrics.voiceActorNames == ["声优A", "声优B"])
        #expect(metrics.tagNames.count == 24)
        #expect(metrics.tagNames == (1...24).map { "标签\($0)" })
    }

    @Test("Includes disk usage metric only when byteCount is present and clamps negatives to 0 KB")
    func diskUsageMetricAndFormattingEdgeCases() {
        let online = Self.makeWork(byteCount: nil)
        let onlineMetrics = DetailHeroMetrics(work: online)
        #expect(onlineMetrics.diskUsageText == nil)
        #expect(!onlineMetrics.statItems.contains {
            if case .diskUsage = $0 { return true }
            return false
        })

        let zeroLocal = Self.makeWork(reference: .local(UUID()), byteCount: 0)
        let zeroMetrics = DetailHeroMetrics(work: zeroLocal)
        #expect(zeroMetrics.diskUsageText == "0 KB")
        #expect(zeroMetrics.statItems.last == .diskUsage("0 KB"))

        let negativeLocal = Self.makeWork(reference: .local(UUID()), byteCount: -128)
        let negativeMetrics = DetailHeroMetrics(work: negativeLocal)
        #expect(negativeMetrics.diskUsageText == "0 KB")
        #expect(negativeMetrics.statItems.last == .diskUsage("0 KB"))

        let sizedLocal = Self.makeWork(reference: .local(UUID()), byteCount: 1_500_000)
        let sizedMetrics = DetailHeroMetrics(work: sizedLocal)
        #expect(sizedMetrics.diskUsageText == Int64(1_500_000).formattedFileSize)
        #expect(sizedMetrics.statItems.last == .diskUsage(Int64(1_500_000).formattedFileSize))
    }
}
