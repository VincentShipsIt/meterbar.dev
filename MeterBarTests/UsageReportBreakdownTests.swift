import MeterBarShared
import XCTest
@testable import MeterBar

/// The windowed breakdown table.
final class UsageReportBreakdownTests: UsageReportTestCase {
    // MARK: - Breakdown table

    func testModelBreakdownIsWindowedAndCarriesTheFourPartComposition() throws {
        let report = Self.report(Self.mixedSummary(), .week)

        let rows = report.breakdown(.model)

        XCTAssertEqual(rows.map(\.name), ["gpt-6-astra", "claude-opus-4-8", "claude-sonnet-4-5"])
        let opus = try XCTUnwrap(rows.first { $0.name == "claude-opus-4-8" })
        XCTAssertEqual(opus.composition, TokenComposition(input: 7 * 60, output: 7 * 30, cacheWrite: 7 * 100, cacheRead: 7 * 410))
        XCTAssertEqual(opus.provider, .claudeCode)
        XCTAssertEqual(opus.costUSD, 7 * 0.6, accuracy: 0.000_001)
        XCTAssertEqual(opus.tier, .premium)
        XCTAssertEqual(rows.map(\.share).reduce(0, +), 1, accuracy: 0.000_001)
        XCTAssertNil(report.notes.first { $0.id == "model-detail-scan-period" })
    }

    func testModelBreakdownFallsBackToTheScanWhenRowsPredateAttribution() throws {
        let rows = (0..<7).map { offset in
            Self.dailyRow(
                daysAgo: offset,
                provider: .claudeCode,
                input: 100,
                output: 0,
                cacheWrite: 0,
                cacheRead: 0,
                cost: 1,
                models: nil,
                projects: nil
            )
        }
        var summary = Self.summary(daily: rows)
        summary = Self.withCost(
            summary,
            provider: .claudeCode,
            models: [Self.breakdown(.claudeCode, "claude-opus-4-8", input: 9_000)],
            projects: [Self.breakdown(.claudeCode, "meterbar", input: 9_000)]
        )

        let report = Self.report(summary, .week)

        XCTAssertEqual(report.breakdown(.model).map(\.name), ["claude-opus-4-8"])
        XCTAssertEqual(report.breakdown(.project).map(\.name), ["meterbar"])
        XCTAssertNotNil(report.notes.first { $0.id == "model-detail-scan-period" })
        XCTAssertNotNil(report.notes.first { $0.id == "project-detail-scan-period" })
    }

    func testPartiallyAttributedRowsSurfaceAnUnattributedRemainder() throws {
        let rows = [
            Self.dailyRow(
                daysAgo: 0,
                provider: .claudeCode,
                input: 1_000,
                output: 0,
                cacheWrite: 0,
                cacheRead: 0,
                cost: 1,
                models: [Self.breakdown(.claudeCode, "claude-opus-4-8", input: 600)]
            ),
        ]
        let report = Self.report(Self.summary(daily: rows), .week)

        let models = report.breakdown(.model)

        XCTAssertEqual(models.map(\.name), ["claude-opus-4-8", "Unattributed"])
        XCTAssertEqual(models.last?.composition.total, 400)
        XCTAssertEqual(models.map(\.share).reduce(0, +), 1, accuracy: 0.000_001)
        // Unattributed tokens are not evidence about the mix.
        XCTAssertEqual(try XCTUnwrap(report.headline.premiumShare), 1, accuracy: 0.000_001)
    }

    func testProviderBreakdownComesFromTheWindowRows() {
        let report = Self.report(Self.mixedSummary(), .week)

        let rows = report.breakdown(.provider)

        XCTAssertEqual(Set(rows.map(\.name)), [ServiceType.claudeCode.displayName, ServiceType.codexCli.displayName])
        XCTAssertEqual(rows.first { $0.provider == .claudeCode }?.composition.total, 7 * 1_150)
        XCTAssertEqual(rows.first { $0.provider == .codexCli }?.costUSD ?? 0, 7 * 0.5, accuracy: 0.000_001)
    }

    func testProjectBreakdownIsWindowed() {
        let report = Self.report(Self.mixedSummary(), .week)

        let rows = report.breakdown(.project)

        // Codex's rows carry no project, so its week is the honest remainder.
        XCTAssertEqual(rows.map(\.name), ["meterbar", "Unattributed"])
        XCTAssertEqual(rows.first?.composition.total, 7 * 1_150)
        XCTAssertEqual(rows.last?.composition.total, 7 * 1_000)
        XCTAssertEqual(rows.last?.provider, .codexCli)
    }

    /// Origins are a scan-period rollup; the daily rows carry no origin split. A
    /// week cannot be cut from them, so the table says so instead of scaling.
    func testOriginBreakdownIsScanPeriodAndFlaggedWhenTheWindowIsNarrower() {
        let summary = Self.mixedSummary()

        let week = Self.report(summary, .week)
        let month = Self.report(summary, .month)

        XCTAssertEqual(week.breakdown(.origin).map(\.name), ["Agents", "Main chat"])
        XCTAssertFalse(week.originsCoverWindow)
        XCTAssertNotNil(week.notes.first { $0.id == "origin-scan-period" })
        XCTAssertTrue(month.originsCoverWindow, "the actual origin dates fit, regardless of requested scan width")
        XCTAssertNil(month.notes.first { $0.id == "origin-scan-period" })
    }

    func testNoOriginDataHasNoOriginScanPeriodNote() {
        let daily = Self.dailyRow(
            daysAgo: 0,
            provider: .codexCli,
            input: 100,
            output: 0,
            cacheWrite: 0,
            cacheRead: 0,
            cost: 1
        )
        let legacy = Self.withCost(Self.summary(daily: [daily]), provider: .codexCli, models: [], projects: [])
        let emptyOrigin = TokenCost(
            provider: .claudeCode,
            inputTokens: 0,
            outputTokens: 0,
            cacheCreationTokens: 0,
            cacheReadTokens: 0,
            estimatedCostUSD: 0,
            sessionCount: 0,
            periodStart: Self.date("2026-09-01T00:00:00Z"),
            periodEnd: Self.now,
            originBreakdowns: [TokenUsageBreakdown(
                provider: .claudeCode,
                name: "Main chat",
                inputTokens: 0,
                outputTokens: 0,
                cacheCreationTokens: 0,
                cacheReadTokens: 0,
                estimatedCostUSD: 0,
                sessionCount: 0
            )]
        )
        let summaries = [
            Self.summary(daily: []),
            Self.summary(daily: [daily]),
            legacy,
            Self.summary(daily: [daily], costs: [emptyOrigin]),
        ]
        for summary in summaries {
            let report = Self.report(summary, .week)
            XCTAssertTrue(report.breakdown(.origin).isEmpty)
            XCTAssertFalse(report.originsCoverWindow)
            XCTAssertNil(report.notes.first { $0.id == "origin-scan-period" })
        }
    }

    func testBreakdownRowsAreSortedByTokensAndSharesAreFractions() {
        let report = Self.report(Self.mixedSummary(), .month)

        for tab in UsageBreakdownTab.allCases {
            let rows = report.breakdown(tab)
            XCTAssertEqual(rows.map(\.composition.total), rows.map(\.composition.total).sorted(by: >), "\(tab)")
            for row in rows {
                XCTAssertGreaterThanOrEqual(row.share, 0)
                XCTAssertLessThanOrEqual(row.share, 1)
            }
        }
    }

    func testCompositionFractionsSplitIntoFourSegments() {
        let composition = TokenComposition(input: 10, output: 20, cacheWrite: 30, cacheRead: 40)

        XCTAssertEqual(composition.total, 100)
        XCTAssertEqual(composition.fraction(.input), 0.1, accuracy: 1e-12)
        XCTAssertEqual(composition.fraction(.cacheRead), 0.4, accuracy: 1e-12)
        XCTAssertEqual(TokenKind.allCases.map(composition.fraction).reduce(0, +), 1, accuracy: 1e-12)
        XCTAssertEqual(TokenComposition.zero.fraction(.input), 0, "an empty row draws an empty bar")
    }
}
