import MeterBarShared
import XCTest
@testable import MeterBar

/// Chart stacking modes, day boundaries and saturated totals.
final class UsageReportChartTests: UsageReportTestCase {
    // MARK: - Chart stacking modes

    func testProviderStackingSumsToTheDayTotalInBothMetrics() throws {
        let report = Self.report(Self.mixedSummary(), .month)

        for metric in UsageMetric.allCases {
            let series = report.series(UsageChartSelection(metric: metric, stacking: .provider))
            XCTAssertEqual(
                Set(series.categories.map(\.name)),
                [ServiceType.claudeCode.displayName, ServiceType.codexCli.displayName]
            )
            try Self.assertStacksMatchDayTotals(series, in: report)
        }
    }

    func testProviderStackingIncludesEveryTrackedServiceInBothMetrics() throws {
        let rows = ServiceType.allCases.map {
            Self.dailyRow(
                daysAgo: 0,
                provider: $0,
                input: 1000,
                output: 0,
                cacheWrite: 0,
                cacheRead: 0,
                cost: 1
            )
        }
        let report = Self.report(Self.summary(daily: rows), .week)
        let today = Self.calendar.startOfDay(for: Self.now)
        let providers = ServiceType.allCases.sorted { $0.sortOrder < $1.sortOrder }
        XCTAssertEqual(report.headline.totalTokens, providers.count * 1000)

        for metric in UsageMetric.allCases {
            let series = report.series(UsageChartSelection(metric: metric, stacking: .provider))
            XCTAssertEqual(series.categories.compactMap(\.provider), providers)
            let points = series.points.filter { $0.date == today }
            XCTAssertEqual(Set(points.map(\.category)), Set(providers.map(\.displayName)))
            XCTAssertEqual(points.count, providers.count)
            XCTAssertTrue(points.allSatisfy { $0.value == (metric == .tokens ? 1000 : 1) })
            try Self.assertStacksMatchDayTotals(series, in: report)
        }
    }

    func testTokenTypeStackingHasTheFourKindsInOrder() throws {
        let report = Self.report(Self.mixedSummary(), .week)
        let series = report.series(UsageChartSelection(metric: .tokens, stacking: .tokenType))

        XCTAssertEqual(series.categories.map(\.name), ["Input", "Output", "Cache write", "Cache read"])
        XCTAssertEqual(series.categories.compactMap(\.kind), TokenKind.allCases)
        try Self.assertStacksMatchDayTotals(series, in: report)

        // One day with both providers: input 100 + 300, output 50 + 100,
        // cache write 200 + 0, cache read 800 + 600.
        let today = Self.calendar.startOfDay(for: Self.now)
        let todayPoints = series.points.filter { $0.date == today }
        func value(_ name: String) -> Double? { todayPoints.first { $0.category == name }?.value }
        XCTAssertEqual(value("Input"), 400)
        XCTAssertEqual(value("Output"), 150)
        XCTAssertEqual(value("Cache write"), 200)
        XCTAssertEqual(value("Cache read"), 1_400)
    }

    func testModelStackingUsesTheDailyModelAttribution() throws {
        let report = Self.report(Self.mixedSummary(), .week)
        let series = report.series(UsageChartSelection(metric: .tokens, stacking: .model))

        XCTAssertEqual(
            Set(series.categories.map(\.name)),
            ["claude-opus-4-8", "claude-sonnet-4-5", "gpt-6-astra"]
        )
        try Self.assertStacksMatchDayTotals(series, in: report)
    }

    func testModelStackingKeepsTheTopFiveAndFoldsTheRestIntoOther() throws {
        let models = (1...8).map { index in
            Self.breakdown(.claudeCode, "model-\(index)", input: index * 100)
        }
        let rows = (0..<7).map { offset in
            Self.dailyRow(
                daysAgo: offset,
                provider: .claudeCode,
                input: 3_600,
                output: 0,
                cacheWrite: 0,
                cacheRead: 0,
                cost: 1,
                models: models
            )
        }
        let report = Self.report(Self.summary(daily: rows), .week)

        let series = report.series(UsageChartSelection(metric: .tokens, stacking: .model))

        XCTAssertEqual(series.categories.count, 6)
        XCTAssertEqual(series.categories.last?.name, "Other")
        XCTAssertEqual(
            series.categories.dropLast().map(\.name),
            ["model-8", "model-7", "model-6", "model-5", "model-4"]
        )
        try Self.assertStacksMatchDayTotals(series, in: report)
    }

    func testRowsWithoutModelAttributionStackAsUnattributed() throws {
        let rows = (0..<7).map { offset in
            Self.dailyRow(
                daysAgo: offset,
                provider: .claudeCode,
                input: 100,
                output: 0,
                cacheWrite: 0,
                cacheRead: 0,
                cost: 1,
                models: nil
            )
        }
        let report = Self.report(Self.summary(daily: rows), .week)

        let series = report.series(UsageChartSelection(metric: .tokens, stacking: .model))

        XCTAssertEqual(series.categories.map(\.name), ["Unattributed"])
        try Self.assertStacksMatchDayTotals(series, in: report)
    }

    /// Cost is one number per row, not per token type, so a cost chart cannot be
    /// split four ways without inventing prices. The combination is unavailable
    /// and a stale selection is coerced rather than drawn wrong.
    func testTokenTypeStackingIsOnlyAvailableForTokens() {
        XCTAssertEqual(UsageStacking.available(for: .tokens), [.provider, .tokenType, .model])
        XCTAssertEqual(UsageStacking.available(for: .cost), [.provider, .model])

        let coerced = UsageChartSelection(metric: .cost, stacking: .tokenType).normalized()
        XCTAssertEqual(coerced, UsageChartSelection(metric: .cost, stacking: .provider))
        let kept = UsageChartSelection(metric: .tokens, stacking: .tokenType).normalized()
        XCTAssertEqual(kept, UsageChartSelection(metric: .tokens, stacking: .tokenType))
    }

    func testSeriesDaysCoverTheWholeWindowOldestFirst() {
        let report = Self.report(Self.mixedSummary(), .week)
        let series = report.series(UsageChartSelection(metric: .tokens, stacking: .provider))

        XCTAssertEqual(series.days.count, 7)
        XCTAssertEqual(series.days.first, report.windowStart)
        XCTAssertEqual(series.days.last, Self.calendar.startOfDay(for: Self.now))
    }

    func testEveryProviderCanDraw() {
        let rows = ServiceType.allCases.map { provider in
            Self.dailyRow(
                daysAgo: 0,
                provider: provider,
                input: 1_000,
                output: 0,
                cacheWrite: 0,
                cacheRead: 0,
                cost: 1
            )
        }
        let report = Self.report(Self.summary(daily: rows), .week)

        let series = report.series(UsageChartSelection(metric: .tokens, stacking: .provider))

        XCTAssertEqual(Set(series.categories.compactMap(\.provider)), Set(ServiceType.allCases))
        XCTAssertEqual(
            series.categories.compactMap(\.provider),
            ServiceType.allCases.sorted { $0.sortOrder < $1.sortOrder }
        )
    }

    /// `America/Santiago` springs forward *at* local midnight on 2026-09-06, so
    /// the local day starts at 01:00. Stepping back from that instant without
    /// re-normalizing every hop misses every earlier row.
    func testWindowSurvivesTheSantiagoMidnightTransition() throws {
        var santiago = Calendar(identifier: .gregorian)
        santiago.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Santiago"))
        let dstNow = Self.date("2026-09-06T13:00:00Z")
        let today = santiago.startOfDay(for: dstNow)
        let sixDaysAgo = CalendarDayStep.day(today, offsetBy: -6, calendar: santiago)
        let rows = [
            DailyTokenUsage(
                date: today.addingTimeInterval(3_600 * 3),
                provider: .claudeCode,
                inputTokens: 100,
                outputTokens: 0,
                cacheReadTokens: 0,
                estimatedCostUSD: 1
            ),
            DailyTokenUsage(
                date: sixDaysAgo.addingTimeInterval(3_600 * 5),
                provider: .claudeCode,
                inputTokens: 100,
                outputTokens: 0,
                cacheReadTokens: 0,
                estimatedCostUSD: 1
            ),
        ]

        let report = UsageReport(
            summary: Self.summary(daily: rows),
            selection: .week,
            now: dstNow,
            calendar: santiago
        )

        XCTAssertEqual(report.headline.totalTokens, 200)
        let series = report.series(UsageChartSelection(metric: .tokens, stacking: .provider))
        XCTAssertEqual(series.days.count, 7)
        XCTAssertEqual(series.days.first, sixDaysAgo)
        XCTAssertEqual(series.days.last, today)
    }

    /// OpenRouter buckets its rows in UTC; a Pacific viewer must still see
    /// September 29th as the 29th rather than the evening of the 28th.
    func testUTCKeyedRowsLandOnTheirOwnCalendarDay() throws {
        var pacific = Calendar(identifier: .gregorian)
        pacific.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let now = Self.date("2026-09-29T20:00:00Z")
        let row = DailyTokenUsage(
            date: Self.date("2026-09-29T00:00:00Z"),
            provider: .openRouter,
            inputTokens: 500,
            outputTokens: 0,
            cacheReadTokens: 0,
            estimatedCostUSD: 2
        )

        let report = UsageReport(summary: Self.summary(daily: [row]), selection: .week, now: now, calendar: pacific)

        let series = report.series(UsageChartSelection(metric: .cost, stacking: .provider))
        XCTAssertEqual(series.points.map(\.date), [pacific.startOfDay(for: now)])
        XCTAssertEqual(series.points.first?.value, 2)
    }

    func testDailyDetailsMatchesChartForMixedProviderDaysAtWindowBounds() throws {
        var pacific = Calendar(identifier: .gregorian)
        pacific.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let now = Self.date("2026-09-29T20:00:00Z")
        func row(_ iso: String, _ provider: ServiceType) -> DailyTokenUsage {
            DailyTokenUsage(
                date: Self.date(iso),
                provider: provider,
                inputTokens: 100,
                outputTokens: 0,
                cacheReadTokens: 0,
                estimatedCostUSD: 1
            )
        }
        let firstDay = pacific.startOfDay(for: Self.date("2026-09-23T20:00:00Z"))
        let today = pacific.startOfDay(for: now)
        let included = [
            row("2026-09-23T00:00:00Z", .openRouter),
            row("2026-09-23T00:00:00Z", .githubCopilot),
            row("2026-09-23T07:00:00Z", .claudeCode),
            row("2026-09-29T00:00:00Z", .openRouter),
            row("2026-09-29T07:00:00Z", .claudeCode),
        ]
        let excluded = [
            row("2026-09-22T00:00:00Z", .openRouter),
            row("2026-09-22T07:00:00Z", .claudeCode),
            row("2026-09-30T00:00:00Z", .githubCopilot),
            row("2026-09-30T07:00:00Z", .claudeCode),
        ]
        let report = UsageReport(
            summary: Self.summary(daily: included + excluded),
            selection: .week,
            now: now,
            calendar: pacific
        )

        XCTAssertEqual(report.windowRows.map(\.id), included.map(\.id))
        let days = DailyUsageBreakdownList.usageDays(from: report.windowRows, calendar: pacific)
        XCTAssertEqual(days.map(\.date), [today, firstDay])
        XCTAssertEqual(days.map(\.totalTokens), [200, 300])
        XCTAssertEqual(Set(days.last?.providers.map(\.provider) ?? []), [.openRouter, .githubCopilot, .claudeCode])
        let series = report.series(UsageChartSelection(metric: .tokens, stacking: .provider))
        XCTAssertEqual(Set(series.points.map(\.date)), Set(days.map(\.date)))
        for day in days {
            XCTAssertEqual(Double(day.totalTokens), report.dayTotal(on: day.date, metric: .tokens))
        }
    }

    func testDailyDetailsDayGroupingPreservesSaturatedProviderTotals() throws {
        let rows = [
            Self.dailyRow(
                daysAgo: 0,
                provider: .claudeCode,
                input: Int.max,
                output: 0,
                cacheWrite: 0,
                cacheRead: 0,
                cost: 1
            ),
            Self.dailyRow(
                daysAgo: 0,
                provider: .claudeCode,
                input: Int.max,
                output: 0,
                cacheWrite: 0,
                cacheRead: 0,
                cost: 1
            ),
            Self.dailyRow(
                daysAgo: 0,
                provider: .codexCli,
                input: Int.max,
                output: 0,
                cacheWrite: 0,
                cacheRead: 0,
                cost: 1
            ),
        ]
        let report = Self.report(Self.summary(daily: rows), .week)
        let days = DailyUsageBreakdownList.usageDays(from: report.windowRows, calendar: Self.calendar)
        let day = try XCTUnwrap(days.first)

        XCTAssertEqual(days.count, 1)
        XCTAssertEqual(day.totalTokens, Int.max)
        XCTAssertEqual(day.providers.count, 2)
        XCTAssertTrue(day.providers.allSatisfy { $0.inputTokens == Int.max && $0.totalTokens == Int.max })
        XCTAssertEqual(day.estimatedCostUSD, 3)
    }

    // MARK: - Saturated totals

    /// Two providers each carrying `Int.max` in one day must stay inside one
    /// column and keep their real proportion (issue #591's failure mode, on the
    /// new chart).
    func testTwoSaturatedProvidersStayInOneColumnAtTheirRealProportion() throws {
        let rows = [
            Self.dailyRow(daysAgo: 0, provider: .claudeCode, input: Int.max, output: 0, cacheWrite: 0, cacheRead: 0, cost: 1),
            Self.dailyRow(daysAgo: 0, provider: .codexCli, input: Int.max, output: 0, cacheWrite: 0, cacheRead: 0, cost: 1),
        ]
        let report = Self.report(Self.summary(daily: rows), .week)

        let series = report.series(UsageChartSelection(metric: .tokens, stacking: .provider))
        let total = try XCTUnwrap(series.maxDayTotal)

        XCTAssertEqual(total, 2 * Double(Int.max))
        XCTAssertEqual(series.points.map(\.value).reduce(0, +), total)
        for point in series.points {
            XCTAssertEqual(point.value / total, 0.5, accuracy: 1e-12)
        }
    }

    /// Two days that both read `Int.max` as a displayed total still differ by
    /// their real size, so the taller column stays taller.
    func testColumnsKeepTheirRelativeSizeForDaysThatBothSaturateTheirTotals() throws {
        let rows = [
            Self.dailyRow(daysAgo: 0, provider: .claudeCode, input: Int.max, output: Int.max, cacheWrite: 0, cacheRead: 0, cost: 1),
            Self.dailyRow(daysAgo: 1, provider: .claudeCode, input: Int.max, output: 0, cacheWrite: 0, cacheRead: 0, cost: 1),
        ]
        let report = Self.report(Self.summary(daily: rows), .week)

        let series = report.series(UsageChartSelection(metric: .tokens, stacking: .provider))
        let today = Self.calendar.startOfDay(for: Self.now)
        let yesterday = CalendarDayStep.day(today, offsetBy: -1, calendar: Self.calendar)

        XCTAssertEqual(series.points.first { $0.date == today }?.value, 2 * Double(Int.max))
        XCTAssertEqual(series.points.first { $0.date == yesterday }?.value, Double(Int.max))
        XCTAssertEqual(try XCTUnwrap(series.maxDayTotal), 2 * Double(Int.max))
    }

    func testEquallyOverflowingModelsShareEvenly() throws {
        let rows = [
            Self.dailyRow(
                daysAgo: 0,
                provider: .claudeCode,
                input: Int.max,
                output: 0,
                cacheWrite: 0,
                cacheRead: 0,
                cost: 2,
                models: [
                    Self.breakdown(.claudeCode, "claude-opus-5", input: Int.max),
                    Self.breakdown(.claudeCode, "claude-haiku-4-5", input: Int.max),
                ]
            ),
        ]
        let report = Self.report(Self.summary(daily: rows), .week)

        XCTAssertEqual(try XCTUnwrap(report.headline.premiumShare), 0.5, accuracy: 1e-9)
        XCTAssertEqual(report.breakdown(.model).map(\.share), [0.5, 0.5])
    }

    func testUnequalOverflowingModelsKeepTheirRatiosAndOrdering() throws {
        // Opus overflows twice over (input + cache read); Haiku once.
        let opus = Self.breakdown(.claudeCode, "claude-opus-5", input: Int.max, cacheRead: Int.max)
        let haiku = Self.breakdown(.claudeCode, "claude-haiku-4-5", input: Int.max)
        let rows = [
            Self.dailyRow(
                daysAgo: 0,
                provider: .claudeCode,
                input: Int.max,
                output: 0,
                cacheWrite: 0,
                cacheRead: Int.max,
                cost: 2,
                models: [opus, haiku]
            ),
        ]
        let report = Self.report(Self.summary(daily: rows), .week)

        let models = report.breakdown(.model)

        XCTAssertEqual(models.map(\.name), ["claude-opus-5", "claude-haiku-4-5"])
        XCTAssertEqual(models[0].share, 2.0 / 3.0, accuracy: 1e-9)
        XCTAssertEqual(models[1].share, 1.0 / 3.0, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(report.headline.premiumShare), 2.0 / 3.0, accuracy: 1e-9)
    }

    // MARK: - Data-quality notes

    func testSaturatedModelDetailRecoversOneCommonTotalForAllStacks() throws {
        let opus = Self.breakdown(.claudeCode, "claude-opus-5", input: Int.max, cacheRead: Int.max)
        let haiku = Self.breakdown(.claudeCode, "claude-haiku-4-5", input: Int.max)
        let daily = Self.dailyRow(daysAgo: 0, provider: .claudeCode, input: Int.max, output: 100,
                                 cacheWrite: 0, cacheRead: Int.max, cost: 2, models: [opus, haiku])
        let report = Self.report(Self.summary(daily: [daily]), .week)

        XCTAssertEqual(report.composition.input, 2 * Double(Int.max))
        XCTAssertEqual(report.composition.cacheRead, Double(Int.max))
        XCTAssertEqual(report.breakdown(.model).first?.share ?? 0, 2.0 / 3.0, accuracy: 1e-12)
        for stacking in UsageStacking.allCases {
            try Self.assertStacksMatchDayTotals(report.series(.init(metric: .tokens, stacking: stacking)), in: report)
        }
    }

    func testUnsaturatedAttributionCannotExceedAuthoritativeComponentsOrCost() throws {
        let daily = Self.dailyRow(daysAgo: 0, provider: .claudeCode, input: 100, output: 0,
                                 cacheWrite: 0, cacheRead: 0, cost: 1, models: [
                                    Self.breakdown(.claudeCode, "claude-opus-5", input: 100),
                                    Self.breakdown(.claudeCode, "claude-haiku-4-5", input: 100),
                                 ])
        let report = Self.report(Self.summary(daily: [daily]), .week)
        XCTAssertEqual(report.composition.total, 100)
        XCTAssertEqual(report.breakdown(.model).map(\.tokens), [50, 50])
        for metric in UsageMetric.allCases {
            for stacking in UsageStacking.available(for: metric) {
                try Self.assertStacksMatchDayTotals(report.series(.init(metric: metric, stacking: stacking)), in: report)
            }
        }
    }

    /// Every stacked column must sum to that day's total, whatever the stacking.
    private static func assertStacksMatchDayTotals(
        _ series: UsageSeries,
        in report: UsageReport,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let byDay = Dictionary(grouping: series.points, by: \.date)
        XCTAssertFalse(byDay.isEmpty, file: file, line: line)
        for (day, points) in byDay {
            let stacked = points.map(\.value).reduce(0, +)
            let expected = report.dayTotal(on: day, metric: series.metric)
            XCTAssertEqual(stacked, expected, accuracy: max(1e-6, expected * 1e-12), "\(day)", file: file, line: line)
        }
        XCTAssertEqual(
            series.maxDayTotal,
            byDay.values.map { $0.map(\.value).reduce(0, +) }.max(),
            file: file,
            line: line
        )
    }
}
