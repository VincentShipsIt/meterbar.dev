import MeterBarShared
import XCTest
@testable import MeterBar

/// Windowed insights and data-quality notes.
final class UsageReportInsightTests: UsageReportTestCase {
    // MARK: - Insights are windowed and carry their source number

    func testInsightsChangeWithTheWindow() throws {
        let summary = Self.recentPremiumSummary()

        let week = Self.report(summary, .week)
        let month = Self.report(summary, .month)

        let weekPremium = try XCTUnwrap(week.insights.recommendations.first { $0.id == "premium-share" })
        XCTAssertEqual(weekPremium.severity, .warning)
        XCTAssertNil(
            month.insights.recommendations.first { $0.id == "premium-share" },
            "7 of 28 days is 25% premium: below every threshold"
        )
    }

    func testEveryInsightExceptTheLeanFallbackNamesItsSourceNumber() {
        let report = Self.report(Self.recentPremiumSummary(), .month)

        for recommendation in report.insights.recommendations where recommendation.id != "lean" {
            XCTAssertFalse(recommendation.source?.isEmpty ?? true, "\(recommendation.id) shows no number")
        }
    }

    func testPremiumInsightQuotesItsShare() throws {
        let report = Self.report(Self.recentPremiumSummary(), .week)

        let premium = try XCTUnwrap(report.insights.recommendations.first { $0.id == "premium-share" })

        XCTAssertTrue(premium.source?.contains("100%") == true, premium.source ?? "nil")
        XCTAssertTrue(premium.detail.contains("$$$"))
    }

    func testTrendInsightNeedsAWindowLongerThanAWeekAndFullCoverage() throws {
        let summary = Self.hotWeekSummary()

        XCTAssertNil(Self.report(summary, .week).insights.recommendations.first { $0.id == "trend-up" })
        let trend = try XCTUnwrap(Self.report(summary, .month).insights.recommendations.first { $0.id == "trend-up" })
        XCTAssertNotNil(trend.source)

        // Five days of history is not a 30-day average.
        let sparse = Self.summary(daily: (0..<5).map { offset in
            Self.dailyRow(daysAgo: offset, provider: .claudeCode, input: 1_000, output: 100, cacheWrite: 0, cacheRead: 0, cost: 1)
        })
        XCTAssertNil(Self.report(sparse, .month).insights.recommendations.first { $0.id == "trend-up" })
    }

    func testOriginConcentrationOnlyAppearsWhenOriginsCoverTheWindow() {
        let summary = Self.mixedSummary(topOriginShare: 0.7)

        XCTAssertNotNil(Self.report(summary, .month).insights.recommendations.first { $0.id == "origin-concentration" })
        XCTAssertNil(Self.report(summary, .week).insights.recommendations.first { $0.id == "origin-concentration" })
    }

    func testRecommendationsAreSortedBySeverityDescending() {
        let report = Self.report(Self.recentPremiumSummary(), .month)
        let severities = report.insights.recommendations.map(\.severity.rawValue)

        XCTAssertEqual(severities, severities.sorted(by: >))
    }

    func testLeanUsageRaisesNoWarnings() {
        let rows = (0..<30).map { offset in
            Self.dailyRow(
                daysAgo: offset,
                provider: .claudeCode,
                input: 100,
                output: 100,
                cacheWrite: 100,
                cacheRead: 900,
                cost: 1,
                models: [Self.breakdown(.claudeCode, "claude-haiku-4-5", input: 100, output: 100, cacheWrite: 100, cacheRead: 900)]
            )
        }
        let report = Self.report(Self.summary(daily: rows), .month)

        XCTAssertFalse(report.insights.recommendations.isEmpty)
        XCTAssertFalse(report.insights.recommendations.contains { $0.severity == .warning })
    }

    // MARK: - Data-quality notes

    func testPricingProvenanceIsAlwaysNoted() {
        let report = Self.report(Self.mixedSummary(), .week)

        let note = report.notes.first { $0.id == "pricing" }
        XCTAssertNotNil(note)
        XCTAssertTrue(note?.text.contains("Rates verified") == true)
    }

    func testPricingNoteWarnsWhenEventsPredateTheTable() {
        var provenance = PricingProvenance(verificationDates: ["2026-07-02"])
        provenance.record(
            ResolvedPricing(
                pricing: TokenPricing(input: 1, output: 1, cacheCreation: 1, cacheRead: 1),
                effectiveFrom: Date(timeIntervalSince1970: 0),
                verifiedOn: "2026-07-02",
                precedesFirstEntry: true
            )
        )
        let summary = Self.summary(daily: [Self.dailyRow(daysAgo: 0, provider: .claudeCode, input: 10, output: 1, cacheWrite: 0, cacheRead: 0, cost: 1)], pricing: provenance)

        let report = Self.report(summary, .week)

        XCTAssertEqual(report.notes.first { $0.id == "pricing" }?.severity, .warning)
    }

    func testGrokCostIsNotedAsReportedNotEstimated() {
        let rows = [Self.dailyRow(daysAgo: 0, provider: .xai, input: 10, output: 1, cacheWrite: 0, cacheRead: 5, cost: 1)]
        let report = Self.report(Self.summary(daily: rows), .week)

        XCTAssertNotNil(report.notes.first { $0.id == "grok-reported-cost" })
        XCTAssertNil(Self.report(Self.mixedSummary(), .week).notes.first { $0.id == "grok-reported-cost" })
    }

    func testCoverageGapIsNotedWhenHistoryIsShorterThanTheWindow() {
        let sparse = Self.summary(daily: (0..<5).map { offset in
            Self.dailyRow(daysAgo: offset, provider: .claudeCode, input: 1_000, output: 100, cacheWrite: 0, cacheRead: 0, cost: 1)
        })

        let month = Self.report(sparse, .month)
        let week = Self.report(sparse, .week)

        XCTAssertEqual(month.coveredDays, 5)
        XCTAssertNotNil(month.notes.first { $0.id == "coverage" })
        XCTAssertNil(Self.report(Self.mixedSummary(), .week).notes.first { $0.id == "coverage" })
        XCTAssertNotNil(week.notes.first { $0.id == "coverage" })
    }

    func testCompressedRolloutsAreWarnedAbout() {
        let report = UsageReport(
            summary: Self.mixedSummary(),
            selection: .week,
            compressedCodexRollouts: 3,
            now: Self.now,
            calendar: Self.calendar
        )

        let note = report.notes.first { $0.id == "compressed-rollouts" }
        XCTAssertEqual(note?.severity, .warning)
        XCTAssertTrue(note?.text.contains("3") == true)
        XCTAssertNil(Self.report(Self.mixedSummary(), .week).notes.first { $0.id == "compressed-rollouts" })
    }

    func testLegacyModelAttributionDoesNotFeedTheWindowPremiumSignal() {
        let daily = [
            Self.dailyRow(daysAgo: 0, provider: .claudeCode, input: 100, output: 0,
                          cacheWrite: 0, cacheRead: 0, cost: 1,
                          models: [Self.breakdown(.claudeCode, "claude-haiku-4-5", input: 100)]),
            Self.dailyRow(daysAgo: 1, provider: .claudeCode, input: 100, output: 0,
                          cacheWrite: 0, cacheRead: 0, cost: 1, models: nil, projects: nil),
        ]
        let summary = Self.withCost(Self.summary(daily: daily), provider: .claudeCode,
                                    models: [Self.breakdown(.claudeCode, "claude-opus-5", input: 9_000)],
                                    projects: [Self.breakdown(.claudeCode, "project", input: 9_000)])
        let report = Self.report(summary, .week)

        XCTAssertEqual(report.headline.totalTokens, 200)
        XCTAssertNil(report.headline.premiumShare)
        XCTAssertNil(report.insights.premiumTokenShare)
        XCTAssertNil(report.insights.recommendations.first { $0.id == "premium-share" })
        XCTAssertEqual(report.breakdown(.model).first?.tokens, 9_000)
        XCTAssertEqual(UsageBreakdownCard.scopeCaption(for: .model, in: report), "31-day scan")
        XCTAssertEqual(UsageBreakdownCard.scopeCaption(for: .project, in: report), "31-day scan")
        XCTAssertEqual(UsageBreakdownCard.scopeCaption(for: .provider, in: report), "Last 7 days")
    }

    func testOriginInsightRequiresActualScanDatesInsideTheWindow() {
        let today = Self.calendar.startOfDay(for: Self.now)
        func report(scanDaysAgo: Int, periodDays: Int) -> UsageReport {
            let cost = TokenCost(provider: .claudeCode, inputTokens: 10_000, outputTokens: 0,
                                 cacheCreationTokens: 0, cacheReadTokens: 0, estimatedCostUSD: 1,
                                 sessionCount: 1,
                                 periodStart: CalendarDayStep.day(today, offsetBy: -scanDaysAgo, calendar: Self.calendar),
                                 periodEnd: Self.now,
                                 originBreakdowns: [Self.breakdown(.claudeCode, "Agents", input: 9_900),
                                                    Self.breakdown(.claudeCode, "Main chat", input: 100)])
            let daily = Self.dailyRow(daysAgo: 0, provider: .claudeCode, input: 100, output: 0,
                                     cacheWrite: 0, cacheRead: 0, cost: 1)
            return Self.report(Self.summary(daily: [daily], costs: [cost], periodDays: periodDays), .month)
        }
        let outside = report(scanDaysAgo: 30, periodDays: 31)
        XCTAssertFalse(outside.originsCoverWindow)
        XCTAssertNil(outside.insights.recommendations.first { $0.id == "origin-concentration" })
        XCTAssertEqual(UsageBreakdownCard.scopeCaption(for: .origin, in: outside), "31-day scan")
        XCTAssertNotNil(outside.notes.first { $0.id == "origin-scan-period" })
        XCTAssertTrue(report(scanDaysAgo: 29, periodDays: 31).originsCoverWindow)
        XCTAssertFalse(report(scanDaysAgo: 30, periodDays: 7).originsCoverWindow,
                       "a short rounded scan width does not prove its date bounds")
    }

    func testSaturatedTrendUsesRawComponentsWithFullHistoryCoverage() throws {
        let rows = (0..<30).map { offset in
            Self.dailyRow(daysAgo: offset, provider: .claudeCode,
                          input: offset < 7 ? Int.max : Int.max / 4, output: 0,
                          cacheWrite: 0, cacheRead: 0, cost: 1)
        }
        let report = Self.report(Self.summary(daily: rows), .month)
        let trend = try XCTUnwrap(report.insights.inputs.trend)
        XCTAssertEqual(trend.recentDailyTokens, Double(Int.max), accuracy: 1_000)
        XCTAssertEqual(trend.windowDailyTokens / Double(Int.max), 0.425, accuracy: 1e-12)
        let recommendation = try XCTUnwrap(report.insights.recommendations.first { $0.id == "trend-up" })
        XCTAssertTrue(recommendation.detail.contains("whole-window average"))
    }

    /// Thirty days of Haiku: 1,000 tokens a day, then 4,000 a day for the last
    /// week. The last seven days run well ahead of the month's average.
    static func hotWeekSummary() -> CostSummary {
        let haiku = breakdown(.claudeCode, "claude-haiku-4-5", input: 500, output: 100, cacheWrite: 100, cacheRead: 300)
        let daily = (0..<30).map { offset -> DailyTokenUsage in
            let scale = offset < 7 ? 4 : 1
            return dailyRow(
                daysAgo: offset,
                provider: .claudeCode,
                input: 500 * scale,
                output: 100 * scale,
                cacheWrite: 100 * scale,
                cacheRead: 300 * scale,
                cost: 0.5,
                models: [modelSlice(haiku, cost: 0.5)]
            )
        }
        return summary(daily: daily)
    }
}
