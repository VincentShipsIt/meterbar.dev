import MeterBarShared
import XCTest
@testable import MeterBar

/// The Usage page's numbers (issue #593). Every figure the headline strip, the
/// chart, the breakdown table and the insights column show is cut from one
/// `UsageReport`, so these tests pin the contract that the page is consistent:
/// one window, one set of rows, and no ratio built from a saturated total.
final class UsageReportTests: UsageReportTestCase {
    // MARK: - Windowed headline KPIs

    func testHeadlineFollowsTheSelectedWindow() {
        let summary = Self.mixedSummary()

        let week = Self.report(summary, .week)
        let month = Self.report(summary, .month)

        // Week: 7 Claude days (1,150 tokens, $1) + 7 Codex days (1,000, $0.50).
        XCTAssertEqual(week.headline.totalTokens, 7 * 1_150 + 7 * 1_000)
        XCTAssertEqual(week.headline.costUSD, 7 * 1.0 + 7 * 0.5, accuracy: 0.000_001)
        // Month: 21 Claude days + 10 Codex days.
        XCTAssertEqual(month.headline.totalTokens, 21 * 1_150 + 10 * 1_000)
        XCTAssertEqual(month.headline.costUSD, 21 * 1.0 + 10 * 0.5, accuracy: 0.000_001)
    }

    /// The bug behind the issue: only the tokens tile followed the window while
    /// the share, cache and ratio tiles kept reading the full scan.
    func testEveryHeadlineKPIChangesWithTheWindow() throws {
        let summary = Self.recentPremiumSummary()

        let week = Self.report(summary, .week)
        let month = Self.report(summary, .month)

        XCTAssertNotEqual(week.headline.costUSD, month.headline.costUSD)
        XCTAssertNotEqual(week.headline.totalTokens, month.headline.totalTokens)
        XCTAssertNotEqual(week.headline.cacheReadShare, month.headline.cacheReadShare)
        // Last week is all Opus; the older three weeks are all Haiku.
        XCTAssertEqual(try XCTUnwrap(week.headline.premiumShare), 1, accuracy: 0.000_001)
        XCTAssertEqual(try XCTUnwrap(month.headline.premiumShare), 7.0 / 28.0, accuracy: 0.000_001)
    }

    func testCacheReadShareIsCacheReadsOverAllTokens() throws {
        let week = Self.report(Self.mixedSummary(), .week)

        // Claude 800/day + Codex 600/day read from cache, out of 2,150/day.
        XCTAssertEqual(
            try XCTUnwrap(week.headline.cacheReadShare),
            Double(7 * 800 + 7 * 600) / Double(7 * 1_150 + 7 * 1_000),
            accuracy: 0.000_001
        )
    }

    func testPremiumShareCountsTheNewFrontierFamilies() throws {
        let week = Self.report(Self.mixedSummary(), .week)

        // Opus (600/day) and gpt-6-astra (1,000/day) are premium; Sonnet (550) is not.
        XCTAssertEqual(
            try XCTUnwrap(week.headline.premiumShare),
            Double(7 * 600 + 7 * 1_000) / Double(7 * 600 + 7 * 550 + 7 * 1_000),
            accuracy: 0.000_001
        )
    }

    func testCompositionAddsUpToTheHeadlineTotal() {
        let month = Self.report(Self.mixedSummary(), .month)

        XCTAssertEqual(month.composition.total, Double(month.headline.totalTokens), accuracy: 0.5)
        XCTAssertEqual(month.composition.cacheRead, Double(21 * 800 + 10 * 600))
        XCTAssertEqual(month.composition.cacheWrite, Double(21 * 200))
    }

    func testAnEmptyWindowHasNoDataAndNoInsights() {
        let summary = Self.mixedSummary(daysBack: 40, gapDays: 35)
        let report = Self.report(summary, .week)

        XCTAssertFalse(report.hasData)
        XCTAssertEqual(report.headline.totalTokens, 0)
        XCTAssertNil(report.headline.cacheReadShare)
        XCTAssertNil(report.headline.premiumShare)
        XCTAssertTrue(report.insights.recommendations.isEmpty)
    }

    func testMonthToDateWindowStartsOnTheFirst() {
        let report = Self.report(Self.mixedSummary(), .monthToDate)

        // Now is 2026-09-29: the 1st through the 29th is 29 days.
        XCTAssertEqual(report.windowDays, 29)
        XCTAssertEqual(report.windowStart, Self.calendar.startOfDay(for: Self.date("2026-09-01T00:00:00Z")))
    }

    // MARK: - Cache reuse is qualified when a provider reports no cache writes

    func testCacheReuseIgnoresProvidersThatDoNotReportCacheWrites() throws {
        let week = Self.report(Self.mixedSummary(), .week)

        // Claude only: 5,600 reads / (5,600 reads + 1,400 writes). Folding Codex's
        // reads in against zero writes would read 87.5% and drift toward 100%.
        XCTAssertEqual(try XCTUnwrap(week.insights.cacheReuseRatio), 0.8, accuracy: 0.000_001)
    }

    func testCacheReuseIsAbsentWhenNoProviderReportsCacheWrites() {
        let summary = Self.codexOnlySummary()
        let report = Self.report(summary, .month)

        XCTAssertNil(report.insights.cacheReuseRatio, "a 100% tile from zero writes is a lie")
        XCTAssertFalse(report.insights.recommendations.contains { $0.id == "cache-reuse" })
        XCTAssertNotNil(report.headline.cacheReadShare, "reads over all tokens is still measured")
        let note = report.notes.first { $0.id == "cache-writes-unreported" }
        XCTAssertNotNil(note)
        XCTAssertTrue(note?.text.contains("Codex") == true)
    }

    func testLegacyRowsWithoutAuthoritativeCacheWritesDoNotCountAsReporting() {
        let legacy = (0..<7).map { offset in
            Self.dailyRow(
                daysAgo: offset,
                provider: .claudeCode,
                input: 100,
                output: 50,
                cacheWrite: 0,
                cacheRead: 900,
                cost: 1,
                cacheWriteIsAuthoritative: false
            )
        }
        let summary = Self.summary(daily: legacy)

        let report = Self.report(summary, .week)

        XCTAssertNil(report.insights.cacheReuseRatio)
    }

    func testLowCacheReuseWarnsWhenAProviderReportsWrites() {
        let rows = (0..<7).map { offset in
            Self.dailyRow(
                daysAgo: offset,
                provider: .claudeCode,
                input: 100,
                output: 100,
                cacheWrite: 900,
                cacheRead: 100,
                cost: 1
            )
        }
        let report = Self.report(Self.summary(daily: rows), .week)

        let cache = report.insights.recommendations.first { $0.id == "cache-reuse" }
        XCTAssertEqual(cache?.severity, .warning)
        XCTAssertNotNil(cache?.source)
    }

    // MARK: - Tiers for the new model families

    func testFrontierAndGrokFamiliesAreClassified() {
        XCTAssertEqual(ModelTier.classify("gpt-6-astra"), .premium)
        XCTAssertEqual(ModelTier.classify("gpt-6"), .premium)
        XCTAssertEqual(ModelTier.classify("gpt-5.6-sol"), .premium)
        XCTAssertEqual(ModelTier.classify("gpt-6-mini"), .economy, "economy markers still win")
        XCTAssertEqual(ModelTier.classify("grok-4.6-build"), .standard)
        XCTAssertEqual(ModelTier.classify("grok-4.5"), .standard)
        XCTAssertEqual(ModelTier.classify("grok-4.6-mini"), .economy)
        XCTAssertNotEqual(ModelTier.classify("grok-4.6-build"), .unknown)
        XCTAssertNotEqual(ModelTier.classify("gpt-6-astra"), .unknown)
    }

    /// Codex only: no provider in the window reports cache writes.
    static func codexOnlySummary() -> CostSummary {
        let astra = breakdown(.codexCli, "gpt-6-astra", input: 300, output: 100, cacheWrite: 0, cacheRead: 600)
        let daily = (0..<14).map { offset in
            dailyRow(
                daysAgo: offset,
                provider: .codexCli,
                input: 300,
                output: 100,
                cacheWrite: 0,
                cacheRead: 600,
                cost: 0.5,
                models: [modelSlice(astra, cost: 0.5)]
            )
        }
        return summary(daily: daily)
    }
}
