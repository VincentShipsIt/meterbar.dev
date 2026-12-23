import XCTest
@testable import MeterBar
import MeterBarShared

/// What applying a slice's result publishes and stamps.
final class CostTrackerSliceResultTests: CostTrackerTestCase {
    /// Demo mode is the vehicle rather than the subject: it stubs out the cache
    /// write, so these assert the publish/stamp decision without touching the
    /// real `~/Library/Application Support` summary.
    @MainActor
    private func makeApplyTracker(lastScan: Date) -> CostTracker {
        let tracker = CostTracker(demoMode: true)
        tracker.lastScanDate = lastScan
        return tracker
    }

    // MARK: - Applying a slice's result

    /// Prices that arrive while a scan runs did not price that scan, so it has
    /// to count as out of date (#735).
    @MainActor
    func testAScanOvertakenByNewPricesIsNotCurrent() {
        let tracker = makeApplyTracker(lastScan: Date())
        let scan = CostSummaryBuilder.CostSummaryScan(summary: DemoData.costSummary())

        tracker.apply(scan, pricedBy: CostPricingStamp(
            parserVersion: CostPricingStamp.current.parserVersion,
            priceRevision: "0000000000000000"
        ))
        XCTAssertNotEqual(tracker.pricedBy, .current)

        tracker.apply(scan)
        XCTAssertEqual(tracker.pricedBy, .current)
    }

    /// Listing milestones hop off the scan queue onto the main actor so a
    /// one-slice refresh can show file count and bytes while work is still
    /// running — the CostTracker wiring for issue #438.
    func testProgressBridgePublishesListingOnTheMainActor() {
        let tracker = CostTracker(demoMode: true)
        let bridge = CostScanProgressBridge(tracker: tracker)
        let listed = CostScanProgress(
            windowDays: 30,
            listedFiles: 4,
            listedBytes: 2_048,
            processedFiles: 0,
            isComplete: false
        )
        let published = expectation(description: "listing progress reaches the tracker")

        bridge.publish(listed)

        DispatchQueue.main.async {
            XCTAssertEqual(tracker.scanProgress?.listedFiles, 4)
            XCTAssertEqual(tracker.scanProgress?.listedBytes, 2_048)
            XCTAssertEqual(tracker.scanProgress?.processedFiles, 0)
            XCTAssertFalse(tracker.scanProgress?.isComplete ?? true)
            XCTAssertEqual(tracker.scanProgress?.fraction ?? -1, 0, accuracy: 0.000_001)
            published.fulfill()
        }

        wait(for: [published], timeout: 1)
    }

    @MainActor
    func testIncompleteScanPublishesItsPartialTotalWithoutStampingTheScanClock() {
        let previous = Date(timeIntervalSince1970: 1_000)
        let tracker = makeApplyTracker(lastScan: previous)
        let partial = CostSummary(
            costs: [],
            totalCostUSD: 4,
            totalTokens: 40,
            periodDays: 30,
            dailyUsage: [],
            lifetime: nil
        )

        tracker.apply(CostSummaryBuilder.CostSummaryScan(summary: partial, deferredProviders: [.claude]))

        // The number on screen improves with every slice...
        XCTAssertEqual(tracker.costSummary?.totalCostUSD, 4)
        // ...but an undercount must not be recorded as a finished scan: a
        // `lastScanDate` of today suppresses the background backfill for the
        // rest of the calendar day.
        XCTAssertEqual(tracker.lastScanDate, previous)
    }

    @MainActor
    func testCompleteScanStampsTheScanClock() {
        let previous = Date(timeIntervalSince1970: 1_000)
        let tracker = makeApplyTracker(lastScan: previous)
        let whole = CostSummary(
            costs: [],
            totalCostUSD: 9,
            totalTokens: 90,
            periodDays: 30,
            dailyUsage: [],
            lifetime: nil
        )

        tracker.apply(CostSummaryBuilder.CostSummaryScan(summary: whole))

        XCTAssertEqual(tracker.costSummary?.totalCostUSD, 9)
        XCTAssertNotEqual(tracker.lastScanDate, previous)
    }

    @MainActor
    func testCancelledScanLeavesBothTheSummaryAndTheScanClockAlone() {
        let previous = Date(timeIntervalSince1970: 1_000)
        let tracker = makeApplyTracker(lastScan: previous)
        let before = tracker.costSummary?.totalCostUSD

        // No slice completed, so there is nothing to publish and nothing learned.
        tracker.apply(nil)

        XCTAssertEqual(tracker.costSummary?.totalCostUSD, before)
        XCTAssertEqual(tracker.lastScanDate, previous)
    }
}
