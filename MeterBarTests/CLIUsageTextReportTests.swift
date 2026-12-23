import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// `meterbar usage` text output. The quota titles must come from the same
/// `ServiceType` helpers the popover, widget, and notifications use — the CLI
/// spelled the code-review label out itself and printed "Code Review" over
/// Cursor's on-demand window.
final class CLIUsageTextReportTests: XCTestCase {
    private let referenceDate = Date(timeIntervalSince1970: 1_700_000_000)

    func testCursorCodeReviewWindowIsTitledOnDemand() {
        let text = render(
            .xai,
            metric: UsageMetrics(
                service: .xai,
                codeReviewLimit: UsageLimit(used: 12, total: 50, resetTime: nil),
                lastUpdated: referenceDate
            )
        )

        XCTAssertTrue(text.contains("On-demand:"), text)
        XCTAssertFalse(text.contains("Code Review"), text)
    }

    func testClaudeCodeReviewWindowUsesTheReportedModelLabel() {
        let text = render(
            .claudeCode,
            metric: UsageMetrics(
                service: .claudeCode,
                codeReviewLimit: UsageLimit(used: 12, total: 50, resetTime: nil),
                modelLimitLabel: "Fable",
                lastUpdated: referenceDate
            )
        )

        XCTAssertTrue(text.contains("Fable:"), text)
        XCTAssertFalse(text.contains("Code Review"), text)
    }

    func testCreditRemainderPrintsTheAmountWithoutAPercent() {
        let text = render(
            .codexCli,
            metric: UsageMetrics(
                service: .codexCli,
                weeklyLimit: UsageLimit(used: 100, total: 100, resetTime: nil),
                additionalLimits: [
                    UsageLimit(
                        used: 0,
                        total: 61_586.14,
                        resetTime: nil,
                        label: "Credits",
                        reading: .remainder
                    )
                ],
                lastUpdated: referenceDate
            )
        )

        XCTAssertTrue(text.contains("Credits: 61,586.14 left"), text)
        XCTAssertFalse(text.contains("Credits: ["), text)
        XCTAssertFalse(text.contains("Weekly:"), text)
        XCTAssertFalse(text.contains("$"), text)
    }

    func testCreditAllowanceBarShowsTheRemainingFraction() {
        let text = render(
            .codexCli,
            metric: UsageMetrics(
                service: .codexCli,
                additionalLimits: [
                    UsageLimit(used: 60, total: 100, resetTime: nil, label: "Credits", reading: .allowance)
                ],
                lastUpdated: referenceDate
            )
        )

        XCTAssertTrue(text.contains("40% left"), text)
        XCTAssertTrue(text.contains("60 spent / 100 credits"), text)
        XCTAssertFalse(text.contains("60%"), text)
    }

    /// No label parsed from the CLI payload: a neutral "Model", never a
    /// hardcoded model name.
    func testClaudeCodeReviewWindowFallsBackToModelWithoutALabel() {
        let text = render(
            .claudeCode,
            metric: UsageMetrics(
                service: .claudeCode,
                codeReviewLimit: UsageLimit(used: 12, total: 50, resetTime: nil),
                lastUpdated: referenceDate
            )
        )

        XCTAssertTrue(text.contains("Model:"), text)
    }

    /// Providers whose third window really is code review keep that title.
    func testCodexCodeReviewWindowKeepsTheCodeReviewTitle() {
        let text = render(
            .codexCli,
            metric: UsageMetrics(
                service: .codexCli,
                codeReviewLimit: UsageLimit(used: 12, total: 50, resetTime: nil),
                lastUpdated: referenceDate
            )
        )

        XCTAssertTrue(text.contains("Code Review:"), text)
    }

    func testAccountSnapshotsListIndependentlyInsteadOfHidingBehindTheProviderRow() {
        let work = AccountUsageSnapshot(
            id: UUID(),
            name: "Work",
            metrics: UsageMetrics(
                service: .claudeCode,
                sessionLimit: UsageLimit(used: 80, total: 100, resetTime: nil),
                lastUpdated: referenceDate
            )
        )
        let personal = AccountUsageSnapshot(
            id: UUID(),
            name: "Personal",
            metrics: UsageMetrics(
                service: .claudeCode,
                sessionLimit: UsageLimit(used: 20, total: 100, resetTime: nil),
                lastUpdated: referenceDate
            )
        )
        let text = CLIUsageTextReport.lines(
            for: [
                .claudeCode: MetricsFixtures.claudeCode(),
                .xai: MetricsFixtures.cursor(),
            ],
            accounts: [work, personal]
        ).joined(separator: "\n")

        XCTAssertTrue(text.contains("▸ Claude Code · Personal"), text)
        XCTAssertTrue(text.contains("▸ Claude Code · Work"), text)
        XCTAssertTrue(text.contains("▸ xAI"), text)
        XCTAssertFalse(text.contains("▸ Claude Code\n"), text)
    }

    func testProviderOnlyOutputIsUnchangedWhenTheAccountCacheIsMissing() {
        let metric = UsageMetrics(
            service: .xai,
            codeReviewLimit: UsageLimit(used: 12, total: 50, resetTime: nil),
            lastUpdated: referenceDate
        )
        let withoutAccounts = CLIUsageTextReport.lines(for: [.xai: metric])
        let withEmptyAccounts = CLIUsageTextReport.lines(for: [.xai: metric], accounts: [])

        XCTAssertEqual(withoutAccounts, withEmptyAccounts)
        XCTAssertTrue(withoutAccounts.joined(separator: "\n").contains("▸ xAI"))
    }

    func testUnknownAccountFilterPrintsADeterministicEmptyMessage() {
        let text = CLIUsageTextReport.lines(
            for: [.claudeCode: MetricsFixtures.claudeCode()],
            accounts: [
                AccountUsageSnapshot(
                    id: UUID(),
                    name: "Work",
                    metrics: MetricsFixtures.claudeCode()
                ),
            ],
            accountFilter: "Missing"
        ).joined(separator: "\n")

        XCTAssertTrue(text.contains(UsageCLISelection.noMatchingAccountsMessage), text)
        XCTAssertFalse(text.contains("▸ Claude Code"), text)
    }

    func testGrokMonthlyWeeklySlotIsTitledMonthlyNeverWeekly() {
        let text = render(
            .xai,
            metric: UsageMetrics(
                service: .xai,
                weeklyLimit: UsageLimit(used: 41, total: 100, resetTime: nil, periodKind: .monthly),
                lastUpdated: referenceDate
            )
        )

        XCTAssertTrue(text.contains("Monthly:"), text)
        XCTAssertFalse(text.contains("Weekly"), text)
    }

    func testAdditionalLimitsAppearInTheTextReport() {
        let text = render(
            .xai,
            metric: UsageMetrics(
                service: .xai,
                weeklyLimit: UsageLimit(used: 20, total: 100, resetTime: nil, periodKind: .weekly),
                additionalLimits: [
                    UsageLimit(used: 12, total: 100, resetTime: nil, periodKind: .daily)
                ],
                lastUpdated: referenceDate
            )
        )

        XCTAssertTrue(text.contains("Weekly:"), text)
        XCTAssertTrue(text.contains("Daily:"), text)
    }

    func testCurrencyRemainderPrintsDollarsWithCents() {
        let openRouter = render(
            .openRouter,
            metric: UsageMetrics(
                service: .openRouter,
                weeklyLimit: UsageLimit(used: 0, total: 0, resetTime: nil, reading: .remainder),
                lastUpdated: referenceDate
            )
        )
        XCTAssertTrue(openRouter.contains(": $0.00 left"), openRouter)

        let platform = render(
            .claudePlatform,
            metric: UsageMetrics(
                service: .claudePlatform,
                weeklyLimit: UsageLimit(used: 0, total: 50, resetTime: nil, reading: .remainder),
                lastUpdated: referenceDate
            )
        )
        XCTAssertTrue(platform.contains(": $50.00 left"), platform)
    }

    func testResetCreditsAvailablePrintsOnlyWhenPositive() {
        let withReset = render(
            .codexCli,
            metric: UsageMetrics(
                service: .codexCli,
                weeklyLimit: UsageLimit(used: 48, total: 100, resetTime: nil),
                resetCreditsAvailable: 1,
                lastUpdated: referenceDate
            )
        )
        XCTAssertTrue(withReset.contains("Resets available: 1"), withReset)

        let zeroReset = render(
            .codexCli,
            metric: UsageMetrics(
                service: .codexCli,
                weeklyLimit: UsageLimit(used: 48, total: 100, resetTime: nil),
                resetCreditsAvailable: 0,
                lastUpdated: referenceDate
            )
        )
        XCTAssertFalse(zeroReset.contains("Resets available:"), zeroReset)
    }

    private func render(_ service: ServiceType, metric: UsageMetrics) -> String {
        CLIUsageTextReport.lines(for: [service: metric]).joined(separator: "\n")
    }

    func testRequestCountWithoutAQuotaPrintsNoBar() {
        let text = render(.xai, metric: UsageMetrics(service: .xai, requestsUsed: 1_234, lastUpdated: referenceDate))

        XCTAssertTrue(text.contains("Requests: 1,234 used (no limit reported)"), text)
        XCTAssertFalse(text.contains("["), text)
    }
}
