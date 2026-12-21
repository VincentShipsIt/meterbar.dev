import XCTest
@testable import MeterBar
import MeterBarShared

/// Whether the scan loop should run another slice.
final class CostTrackerSliceLoopTests: CostTrackerTestCase {
    // MARK: - Slice loop control

    func testAnotherSliceRunsOnlyWhenThePreviousOneLeftResumableProgress() {
        let partial = CostSummaryBuilder.CostSummaryScan(
            summary: makeEmptySummary(), deferredProviders: [.claude, .codex])
        let whole = CostSummaryBuilder.CostSummaryScan(summary: makeEmptySummary())
        let failed = persistReport(claude: .failed, codex: .failed, grok: .failed, antigravity: .failed, muse: .failed)

        XCTAssertTrue(CostTracker.shouldRunAnotherSlice(after: partial, persistence: .persisted))
        // A slice whose caches never landed leaves the store exactly as it found
        // it, so 63 more slices would re-read the same bytes and defer in the
        // same place.
        XCTAssertFalse(CostTracker.shouldRunAnotherSlice(after: partial, persistence: failed))
        // Same waste, different cause: with no store at all every slice rebuilds
        // an empty cache and re-reads the corpus from offset 0.
        XCTAssertFalse(CostTracker.shouldRunAnotherSlice(after: partial, persistence: .unavailable))
        XCTAssertFalse(CostTracker.shouldRunAnotherSlice(after: whole, persistence: .persisted))
    }

    /// The stop condition is per provider, not per slice: one provider that
    /// cannot write must not end the other's scan, and must not keep the loop
    /// alive once it is the only one left with work.
    func testAnotherSliceRunsWhileAnyDeferringProviderStillPersistsItsProgress() {
        let bothDeferred = CostSummaryBuilder.CostSummaryScan(
            summary: makeEmptySummary(), deferredProviders: [.claude, .codex])
        let claudeDeferred = CostSummaryBuilder.CostSummaryScan(
            summary: makeEmptySummary(), deferredProviders: [.claude])
        let report = persistReport(claude: .failed, grok: .failed)

        XCTAssertTrue(CostTracker.shouldRunAnotherSlice(after: bothDeferred, persistence: report))
        // Codex has finished; the only provider still deferring is the one whose
        // offsets never reach disk, so another slice would read the same bytes.
        XCTAssertFalse(CostTracker.shouldRunAnotherSlice(after: claudeDeferred, persistence: report))
        // ...and the mirror image: Codex still has work and can still resume it.
        XCTAssertTrue(
            CostTracker.shouldRunAnotherSlice(
                after: CostSummaryBuilder.CostSummaryScan(
                    summary: makeEmptySummary(), deferredProviders: [.codex]),
                persistence: report
            )
        )
    }

    /// Each scanner defers its own corpus. A shared flag would report Claude as
    /// unfinished because Codex ran out of budget, and the slice loop's
    /// per-provider stop condition reads this set.
    func testDeferringOneProviderLeavesTheOtherReportedAsFinished() {
        let session = CostScanSession(
            cutoff: Date(timeIntervalSince1970: 1_780_000_000), options: .unlimited, store: nil)

        XCTAssertTrue(session.isComplete)
        XCTAssertEqual(session.deferredProviders, [])

        session.noteDeferred(.codex)

        XCTAssertFalse(session.isComplete)
        XCTAssertEqual(session.deferredProviders, [.codex])
    }

    private func makeEmptySummary() -> CostSummary {
        CostSummary(
            costs: [],
            totalCostUSD: 0,
            totalTokens: 0,
            periodDays: 30,
            dailyUsage: [],
            lifetime: nil
        )
    }
}
