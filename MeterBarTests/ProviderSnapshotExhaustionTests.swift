import XCTest
@testable import MeterBar
import MeterBarShared

/// Pace context, tightest limit and what counts as blocked.
final class ProviderSnapshotExhaustionTests: ProviderSnapshotTestCase {
    // MARK: - Limits

    func testPaceContextComesFromKindNotTitle() {
        let limits = ProviderSnapshotBuilder.limits(
            for: makeMetrics(service: .claudeCode, session: 10, weekly: 20, codeReview: 30),
            account: ProviderAccount(service: .claudeCode, scope: .providerWide)
        )

        XCTAssertEqual(limits.map(\.kind), [.session, .weekly, .codeReview])
        XCTAssertEqual(limits.map(\.paceContext), [.session, .weekly, .session])
    }

    /// Cursor's included pools now carry `periodKind: .monthly` (for the
    /// cadence-title headline) but `paceContext` still switches on `kind`, so
    /// pace copy for the session/weekly slots must stay byte-identical.
    func testPaceContextIgnoresPeriodKindForSessionAndWeeklySlots() {
        let metrics = makeMetrics(service: .xai, session: 10, weekly: 20)
        let monthlyMetrics = UsageMetrics(
            service: .xai,
            sessionLimit: UsageLimit(
                used: 10,
                total: ServiceType.xaiPercentPoolTotal,
                resetTime: metrics.sessionLimit?.resetTime,
                periodKind: .monthly
            ),
            weeklyLimit: UsageLimit(
                used: 20,
                total: ServiceType.xaiPercentPoolTotal,
                resetTime: metrics.weeklyLimit?.resetTime,
                periodKind: .monthly
            )
        )

        let limits = ProviderSnapshotBuilder.limits(for: monthlyMetrics, account: ProviderAccount(service: .xai, scope: .providerWide))

        XCTAssertEqual(limits.map(\.kind), [.session, .weekly])
        XCTAssertEqual(limits.map(\.paceContext), [.session, .weekly])
    }

    func testPrimaryLimitIsTheTightestWindow() {
        let snapshot = ProviderSnapshotBuilder.snapshot(
            title: "Codex",
            service: .codexCli,
            metrics: makeMetrics(service: .codexCli, session: 91, weekly: 20),
            emptyDetail: ""
        )

        XCTAssertEqual(snapshot.primaryLimit?.kind, .session)
        XCTAssertEqual(snapshot.band, .critical)
    }

    func testBandIsNilWithoutLimits() {
        let snapshot = ProviderSnapshotBuilder.snapshot(
            title: "Codex",
            service: .codexCli,
            metrics: nil,
            emptyDetail: "Run codex login"
        )

        XCTAssertNil(snapshot.band)
        XCTAssertTrue(snapshot.limits.isEmpty)
        XCTAssertFalse(snapshot.hasMetrics)
    }

    func testModelScopedExhaustionDoesNotMarkProviderOut() {
        let snapshot = ProviderSnapshotBuilder.snapshot(
            title: "Claude",
            service: .claudeCode,
            metrics: makeMetrics(service: .claudeCode, session: 16, weekly: 71, codeReview: 100),
            emptyDetail: ""
        )

        XCTAssertEqual(snapshot.band, .healthy)
        XCTAssertEqual(snapshot.limits.last?.percentLeft, 0)
        XCTAssertFalse(snapshot.hasExhaustedLimit)
    }

    func testTightestLimitAcrossSnapshots() {
        let snapshots = ProviderSnapshotBuilder.snapshots(makeInput(
            metrics: [
                .codexCli: makeMetrics(service: .codexCli, weekly: 50),
                .xai: makeMetrics(service: .xai, weekly: 97)
            ],
            enabledServices: [.codexCli, .xai]
        ))

        let tightest = snapshots.tightestLimit
        XCTAssertEqual(tightest?.percentLeft, 3)
        XCTAssertEqual(QuotaBand.forPercentLeft(tightest?.percentLeft ?? 100), .critical)
    }

    func testTightestLimitIgnoresModelScopedExhaustion() {
        let snapshots = ProviderSnapshotBuilder.snapshots(makeInput(
            metrics: [
                .claudeCode: makeMetrics(
                    service: .claudeCode,
                    session: 16,
                    weekly: 71,
                    codeReview: 100,
                    modelLimitLabel: "Sonnet"
                ),
                .xai: makeMetrics(service: .xai, weekly: 80)
            ],
            enabledServices: [.claudeCode, .xai]
        ))

        XCTAssertEqual(snapshots.tightestLimit?.percentLeft, 20)
    }

    func testExhaustedLimitDetection() {
        let snapshot = ProviderSnapshotBuilder.snapshot(
            title: "Claude",
            service: .claudeCode,
            metrics: makeMetrics(service: .claudeCode, session: 100, weekly: 20),
            emptyDetail: ""
        )

        XCTAssertTrue(snapshot.hasExhaustedLimit)
        XCTAssertEqual(snapshot.band, .exhausted)
        XCTAssertEqual(snapshot.resetWindows.map(\.title), ["Session"])
    }

    func testWeeklyExhaustionIsDistinctFromSessionExhaustion() {
        let weeklyOut = ProviderSnapshotBuilder.snapshot(
            title: "Claude",
            service: .claudeCode,
            metrics: makeMetrics(service: .claudeCode, session: 0, weekly: 100),
            emptyDetail: ""
        )
        let sessionOut = ProviderSnapshotBuilder.snapshot(
            title: "Codex",
            service: .codexCli,
            metrics: makeMetrics(service: .codexCli, session: 100, weekly: 0),
            emptyDetail: ""
        )

        XCTAssertTrue(weeklyOut.hasExhaustedLimit)
        XCTAssertTrue(weeklyOut.hasExhaustedWeeklyLimit)
        XCTAssertTrue(sessionOut.hasExhaustedLimit)
        XCTAssertFalse(sessionOut.hasExhaustedWeeklyLimit)
    }

    func testSecondaryQuotaExhaustionDoesNotBlockProvider() {
        let snapshot = ProviderSnapshotBuilder.snapshot(
            title: "Codex",
            service: .codexCli,
            metrics: makeMetrics(
                service: .codexCli,
                session: 20,
                weekly: 30,
                codeReview: 100,
                extraUsage: ExtraUsageStatus(state: .off)
            ),
            emptyDetail: ""
        )

        XCTAssertFalse(snapshot.hasExhaustedLimit)
        XCTAssertFalse(snapshot.hasExhaustedWeeklyLimit)
        XCTAssertTrue(snapshot.blockingLimits.isEmpty)
        XCTAssertTrue(snapshot.resetWindows.isEmpty)
        XCTAssertEqual(snapshot.detailLimits.map(\.id), ["session", "weekly", "codeReview"])
        XCTAssertNotNil(snapshot.displayedExtraUsage)
        XCTAssertTrue(ProviderStatusBadges(snapshot: snapshot).hasContent)
    }

    func testConfirmedExtraUsageKeepsExhaustedPrimaryWindowNonblocking() {
        let snapshot = ProviderSnapshotBuilder.snapshot(
            title: "Codex",
            service: .codexCli,
            metrics: makeMetrics(
                service: .codexCli,
                session: 100,
                weekly: 20,
                extraUsage: ExtraUsageStatus(state: .on, detail: "$5.00 in credits")
            ),
            emptyDetail: ""
        )

        XCTAssertFalse(snapshot.hasExhaustedLimit)
        XCTAssertTrue(snapshot.blockingLimits.isEmpty)
        XCTAssertTrue(snapshot.resetWindows.isEmpty)
        XCTAssertEqual(snapshot.displayedExtraUsage?.state, .on)
    }

    func testPrimaryExhaustionStillBlocksWhenExtraUsageIsOff() {
        let snapshot = ProviderSnapshotBuilder.snapshot(
            title: "Codex",
            service: .codexCli,
            metrics: makeMetrics(
                service: .codexCli,
                session: 100,
                weekly: 20,
                extraUsage: ExtraUsageStatus(state: .off)
            ),
            emptyDetail: ""
        )

        XCTAssertTrue(snapshot.hasExhaustedLimit)
        XCTAssertEqual(snapshot.blockingLimits.map(\.kind), [.session])
        XCTAssertEqual(snapshot.resetWindows.map(\.title), ["Session"])
        XCTAssertTrue(
            ProviderStatusBadges(snapshot: snapshot).hasContent,
            "Overage On/Off remains relevant when the subscription quota is exhausted."
        )
    }

    func testEstimatedExhaustionDoesNotClaimProviderIsBlocked() {
        let metrics = UsageMetrics(
            service: .xai,
            weeklyLimit: UsageLimit(
                used: 500,
                total: 500,
                resetTime: nil,
                isEstimated: true
            )
        )
        let snapshot = ProviderSnapshotBuilder.snapshot(
            title: "Cursor",
            service: .xai,
            metrics: metrics,
            emptyDetail: ""
        )

        XCTAssertEqual(snapshot.band, .exhausted)
        XCTAssertFalse(snapshot.hasExhaustedLimit)
        XCTAssertFalse(snapshot.hasExhaustedWeeklyLimit)
        XCTAssertTrue(snapshot.blockingLimits.isEmpty)
    }

    func testBlockingResetWindowsExcludeSimultaneouslyExhaustedSecondaryQuota() {
        let snapshot = ProviderSnapshotBuilder.snapshot(
            title: "Claude",
            service: .claudeCode,
            metrics: makeMetrics(service: .claudeCode, session: 100, weekly: 30, codeReview: 100),
            emptyDetail: ""
        )

        XCTAssertTrue(snapshot.hasExhaustedLimit)
        XCTAssertEqual(snapshot.blockingLimits.map(\.kind), [.session])
        XCTAssertEqual(snapshot.resetWindows.map(\.title), ["Session"])
    }

    func testDetailLimitsKeepOnlyWeeklyWhenWeeklyIsExhausted() {
        let snapshot = ProviderSnapshotBuilder.snapshot(
            title: "Claude",
            service: .claudeCode,
            metrics: makeMetrics(service: .claudeCode, session: 0, weekly: 100, codeReview: 40),
            emptyDetail: ""
        )

        XCTAssertEqual(snapshot.limits.map(\.id), ["session", "weekly", "codeReview"])
        XCTAssertEqual(snapshot.detailLimits.map(\.id), ["weekly"])
    }

    func testDetailLimitsKeepSessionWhenOnlySessionIsExhausted() {
        let snapshot = ProviderSnapshotBuilder.snapshot(
            title: "Codex",
            service: .codexCli,
            metrics: makeMetrics(service: .codexCli, session: 100, weekly: 25),
            emptyDetail: ""
        )

        XCTAssertEqual(snapshot.detailLimits.map(\.id), ["session", "weekly"])
    }
}
