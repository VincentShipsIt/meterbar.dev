import XCTest
@testable import MeterBar
import MeterBarShared

/// First direct coverage for CostTracker's parsing/pricing internals — the
/// audit found ~1,000 lines of money math with zero tests, which is exactly
/// where the CLI-vs-app cost divergence hid.
final class CostTrackerTests: CostTrackerTestCase {
    // MARK: - Demo mode

    func testDemoModePublishesSyntheticNonAlarmingSummaryWithoutScanning() {
        let tracker = CostTracker(demoMode: true)

        let summary = tracker.costSummary
        XCTAssertNotNil(summary, "demo mode should publish a summary at construction")
        XCTAssertEqual(summary?.totalCostUSD ?? 0, 240.10, accuracy: 0.001)
        XCTAssertEqual(summary?.periodDays, 30)
        XCTAssertNil(summary?.lifetime)
        XCTAssertNotNil(tracker.lastScanDate)
        XCTAssertFalse(tracker.isScanning)

        // Breakdowns are synthetic-only: every name comes from the fixture's
        // fixed vocabulary, so no real project path or routing can leak.
        for cost in summary?.costs ?? [] {
            for breakdown in cost.modelBreakdowns + cost.originBreakdowns {
                XCTAssertTrue(
                    DemoData.syntheticBreakdownNames.contains(breakdown.name),
                    "unexpected demo breakdown name: \(breakdown.name)"
                )
            }
        }
    }

    // MARK: - Scan outcome

    func testOnlyACompletedScanIsAuthoritative() {
        XCTAssertTrue(CostTracker.ScanOutcome.completed.isAuthoritative)
        XCTAssertFalse(CostTracker.ScanOutcome.partial.isAuthoritative)
        XCTAssertFalse(CostTracker.ScanOutcome.skipped.isAuthoritative)
    }

    func testDemoModeScanReportsThatItReadNothing() async {
        let outcome = await CostTracker(demoMode: true).scanCosts(days: 30)

        XCTAssertEqual(outcome, .skipped)
    }

    @MainActor
    func testScanReportsSkippedWhileTheBackgroundBackfillHoldsTheTracker() async {
        let tracker = CostTracker()
        tracker.isRefreshingMissingDays = true

        let outcome = await tracker.scanCosts(days: 30)

        XCTAssertEqual(outcome, .skipped)
        XCTAssertFalse(outcome.isAuthoritative)
    }

    /// New prices must not arrive while a scan is pricing usage.
    @MainActor
    func testTheBackgroundRefreshSeesAScanThatStartsBeforeTheDownload() async {
        var answers: [Bool] = []
        var tracker: CostTracker?
        let subject = CostTracker(refreshPrices: { isScanning in
            answers.append(isScanning())
            tracker?.isScanning = true
            answers.append(isScanning())
        })
        tracker = subject

        await subject.refreshMissingDaysInBackground(days: 30)

        XCTAssertEqual(answers, [false, true])
    }

    // MARK: - Model-id normalization

    func testNormalizeClaudeModelStripsDateSuffix() {
        XCTAssertEqual(ClaudeCostScanner.normalizeModel("claude-opus-4-8-20260101"), "claude-opus-4-8")
        XCTAssertEqual(ClaudeCostScanner.normalizeModel("claude-fable-5-20260315"), "claude-fable-5")
    }

    func testNormalizeClaudeModelStripsBedrockStylePrefixes() {
        XCTAssertEqual(ClaudeCostScanner.normalizeModel("anthropic.claude-sonnet-4-5"), "claude-sonnet-4-5")
        XCTAssertEqual(ClaudeCostScanner.normalizeModel("us.anthropic.claude-opus-4-8"), "claude-opus-4-8")
    }

    func testNormalizeClaudeModelStripsVersionSuffix() {
        XCTAssertEqual(ClaudeCostScanner.normalizeModel("anthropic.claude-sonnet-4-5-v1:0"), "claude-sonnet-4-5")
    }

    func testNormalizeClaudeModelPassesThroughCleanIds() {
        XCTAssertEqual(ClaudeCostScanner.normalizeModel("claude-fable-5"), "claude-fable-5")
        XCTAssertEqual(ClaudeCostScanner.normalizeModel("  claude-haiku-4-5 "), "claude-haiku-4-5")
    }

    // MARK: - Pricing lookup

    func testClaudePricingExactAndFamilyMatches() {
        XCTAssertEqual(ClaudeCostScanner.pricing(for: "claude-fable-5").input, 10.0)
        // Dated ids normalize onto the base id.
        XCTAssertEqual(ClaudeCostScanner.pricing(for: "claude-opus-4-8-20260101").input, 5.0)
        // An unknown fable version uses the family's newest verified rate.
        XCTAssertEqual(ClaudeCostScanner.pricing(for: "claude-fable-9").input, 8.0)
        // Unknown models get the default (sonnet-rate) pricing.
        XCTAssertEqual(ClaudeCostScanner.pricing(for: "mystery-model").input, 3.0)
        XCTAssertEqual(ClaudeCostScanner.pricing(for: nil).input, 3.0)
    }

    // MARK: - Cost formula

    func testCalculateCostMatchesClaudeCostWithoutOneHourTier() {
        let pricing = TokenPricing(input: 3.0, output: 15.0, cacheCreation: 3.75, cacheRead: 0.30)

        let simple = TokenCostMath.calculateCost(
            input: 1_000_000, output: 2_000_000, cacheCreation: 500_000, cacheRead: 4_000_000, pricing: pricing
        )
        let claude = TokenCostMath.calculateClaudeCost(
            input: 1_000_000, output: 2_000_000, cacheCreation: 500_000,
            cacheCreationOneHour: 0, cacheRead: 4_000_000, pricing: pricing
        )

        XCTAssertEqual(simple, claude, accuracy: 0.0001)
        // 3 + 30 + 1.875 + 1.2
        XCTAssertEqual(simple, 36.075, accuracy: 0.0001)
    }

    func testCalculateCostClampsNegativeInputs() {
        // Both variants share one formula now, so negative token counts clamp
        // to zero instead of producing negative dollars (previously only the
        // Claude variant clamped).
        let pricing = TokenPricing(input: 3.0, output: 15.0, cacheCreation: 3.75, cacheRead: 0.30)
        let cost = TokenCostMath.calculateCost(
            input: -500, output: -1, cacheCreation: -2, cacheRead: -3, pricing: pricing
        )
        XCTAssertEqual(cost, 0, accuracy: 0.0001)
    }

    func testOneHourCacheTierPricedSeparately() {
        let pricing = TokenPricing(input: 5.0, output: 25.0, cacheCreation: 6.25, cacheRead: 0.50, cacheCreationOneHour: 10.0)
        let cost = TokenCostMath.calculateClaudeCost(
            input: 0, output: 0,
            cacheCreation: 2_000_000, cacheCreationOneHour: 1_000_000,
            cacheRead: 0, pricing: pricing
        )
        // 1M at the 5-minute rate (6.25) + 1M at the 1-hour rate (10.0)
        XCTAssertEqual(cost, 16.25, accuracy: 0.0001)
    }
}
