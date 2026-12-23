import MeterBarShared
import XCTest
@testable import MeterBar

/// Fixtures shared by the `UsageReport` test classes.
class UsageReportTestCase: XCTestCase {
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }()

    static let now = date("2026-09-29T12:00:00Z")

    static func date(_ iso: String) -> Date {
        ISO8601DateFormatter().date(from: iso) ?? Date(timeIntervalSince1970: 0)
    }

    static func report(_ summary: CostSummary, _ selection: CostWindowSelection) -> UsageReport {
        UsageReport(summary: summary, selection: selection, now: now, calendar: calendar)
    }

    static func breakdown(
        _ provider: ServiceType,
        _ name: String,
        input: Int = 0,
        output: Int = 0,
        cacheWrite: Int = 0,
        cacheRead: Int = 0
    ) -> TokenUsageBreakdown {
        return TokenUsageBreakdown(
            provider: provider,
            name: name,
            inputTokens: input,
            outputTokens: output,
            cacheCreationTokens: cacheWrite,
            cacheReadTokens: cacheRead,
            estimatedCostUSD: 1,
            sessionCount: 1
        )
    }

    static func dailyRow(
        daysAgo: Int,
        provider: ServiceType,
        input: Int,
        output: Int,
        cacheWrite: Int,
        cacheRead: Int,
        cost: Double,
        cacheWriteIsAuthoritative: Bool = true,
        models: [TokenUsageBreakdown]? = [],
        projects: [TokenUsageBreakdown]? = []
    ) -> DailyTokenUsage {
        let day = CalendarDayStep.day(calendar.startOfDay(for: now), offsetBy: -daysAgo, calendar: calendar)
        return DailyTokenUsage(
            date: day.addingTimeInterval(3_600 * 5),
            provider: provider,
            inputTokens: input,
            outputTokens: output,
            cacheCreationTokens: cacheWrite,
            cacheCreationTokensAreAuthoritative: cacheWriteIsAuthoritative,
            cacheReadTokens: cacheRead,
            estimatedCostUSD: cost,
            modelBreakdowns: models,
            projectBreakdowns: projects,
            sessionBreakdowns: []
        )
    }

    static func summary(
        daily: [DailyTokenUsage],
        costs: [TokenCost] = [],
        periodDays: Int = 31,
        pricing: PricingProvenance? = nil
    ) -> CostSummary {
        CostSummary(
            costs: costs,
            totalCostUSD: costs.reduce(0) { $0 + $1.estimatedCostUSD },
            totalTokens: costs.reduce(0) { $0 + $1.totalTokens },
            periodDays: periodDays,
            dailyUsage: daily,
            pricing: pricing
        )
    }

    /// Replaces (or adds) one provider's scan-period rollup on a summary.
    static func withCost(
        _ summary: CostSummary,
        provider: ServiceType,
        models: [TokenUsageBreakdown],
        projects: [TokenUsageBreakdown]
    ) -> CostSummary {
        let cost = TokenCost(
            provider: provider,
            inputTokens: 9_000,
            outputTokens: 0,
            cacheCreationTokens: 0,
            cacheReadTokens: 0,
            estimatedCostUSD: 1,
            sessionCount: 1,
            periodStart: calendar.startOfDay(for: now),
            periodEnd: now,
            modelBreakdowns: models,
            originBreakdowns: [],
            projectBreakdowns: projects
        )
        return CostSummary(
            costs: summary.costs.filter { $0.provider != provider } + [cost],
            totalCostUSD: summary.totalCostUSD,
            totalTokens: summary.totalTokens,
            periodDays: summary.periodDays,
            dailyUsage: summary.dailyUsage,
            pricing: summary.pricing
        )
    }

    /// Claude for 21 days (input 100, output 50, cache write 200, cache read 800;
    /// $1/day; Opus + Sonnet) and Codex for 10 days (input 300, output 100, no
    /// cache writes, cache read 600; $0.50/day; gpt-6-astra). Today is day 0.
    static func mixedSummary(
        daysBack: Int = 21,
        gapDays: Int = 0,
        topOriginShare: Double = 0.6
    ) -> CostSummary {
        let opus = breakdown(.claudeCode, "claude-opus-4-8", input: 60, output: 30, cacheWrite: 100, cacheRead: 410)
        let sonnet = breakdown(.claudeCode, "claude-sonnet-4-5", input: 40, output: 20, cacheWrite: 100, cacheRead: 390)
        let astra = breakdown(.codexCli, "gpt-6-astra", input: 300, output: 100, cacheWrite: 0, cacheRead: 600)
        let project = breakdown(.claudeCode, "meterbar", input: 100, output: 50, cacheWrite: 200, cacheRead: 800)

        var daily: [DailyTokenUsage] = []
        for offset in gapDays..<max(gapDays, daysBack) {
            daily.append(dailyRow(
                daysAgo: offset,
                provider: .claudeCode,
                input: 100,
                output: 50,
                cacheWrite: 200,
                cacheRead: 800,
                cost: 1,
                models: [
                    modelSlice(opus, cost: 0.6),
                    modelSlice(sonnet, cost: 0.4),
                ],
                projects: [project]
            ))
        }
        for offset in gapDays..<max(gapDays, 10) {
            daily.append(dailyRow(
                daysAgo: offset,
                provider: .codexCli,
                input: 300,
                output: 100,
                cacheWrite: 0,
                cacheRead: 600,
                cost: 0.5,
                models: [modelSlice(astra, cost: 0.5)],
                projects: []
            ))
        }

        let heavy = Int(1_000 * topOriginShare / max(0.01, 1 - topOriginShare))
        let claudeScan = TokenCost(
            provider: .claudeCode,
            inputTokens: 21 * 100,
            outputTokens: 21 * 50,
            cacheCreationTokens: 21 * 200,
            cacheReadTokens: 21 * 800,
            estimatedCostUSD: 21,
            sessionCount: 4,
            periodStart: daily.map(\.date).min() ?? now,
            periodEnd: now,
            modelBreakdowns: [opus, sonnet],
            originBreakdowns: [
                breakdown(.claudeCode, "Agents", input: heavy),
                breakdown(.claudeCode, "Main chat", input: 1_000),
            ],
            projectBreakdowns: [project]
        )
        return summary(daily: daily, costs: [claudeScan])
    }

    /// One day's slice of a model: same components, its own price.
    static func modelSlice(_ base: TokenUsageBreakdown, cost: Double) -> TokenUsageBreakdown {
        TokenUsageBreakdown(
            provider: base.provider,
            name: base.name,
            inputTokens: base.inputTokens,
            outputTokens: base.outputTokens,
            cacheCreationTokens: base.cacheCreationTokens,
            cacheReadTokens: base.cacheReadTokens,
            estimatedCostUSD: cost,
            sessionCount: 1
        )
    }

    /// The last seven days are all Opus at 4,000 tokens a day; the 21 days
    /// before that are all Haiku at 4,000 too, priced differently. Last week is
    /// 100% premium; the 28-day month is 25% premium and no hotter per day.
    static func recentPremiumSummary() -> CostSummary {
        let opus = breakdown(.claudeCode, "claude-opus-4-8", input: 1_000, output: 500, cacheWrite: 500, cacheRead: 2_000)
        let haiku = breakdown(.claudeCode, "claude-haiku-4-5", input: 1_500, output: 300, cacheWrite: 300, cacheRead: 1_900)
        let daily = (0..<28).map { offset -> DailyTokenUsage in
            if offset < 7 {
                return dailyRow(
                    daysAgo: offset,
                    provider: .claudeCode,
                    input: 1_000,
                    output: 500,
                    cacheWrite: 500,
                    cacheRead: 2_000,
                    cost: 4,
                    models: [modelSlice(opus, cost: 4)]
                )
            }
            return dailyRow(
                daysAgo: offset,
                provider: .claudeCode,
                input: 1_500,
                output: 300,
                cacheWrite: 300,
                cacheRead: 1_900,
                cost: 0.5,
                models: [modelSlice(haiku, cost: 0.5)]
            )
        }
        return summary(daily: daily)
    }
}
