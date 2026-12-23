import Foundation
import MeterBarShared
import XCTest

/// Widget rows for blocked, unavailable and replaced accounts.
final class WidgetPresentationBlockedAccountTests: WidgetPresentationTestCase {
    // MARK: - Blocked accounts

    func testHiddenSessionBlockerReplacesWeeklyOnlyRowInEveryFamily() throws {
        let resetTime = now.addingTimeInterval(27 * 60)
        let metrics: [ServiceType: UsageMetrics] = [
            .claudeCode: makeMetrics(
                .claudeCode,
                sessionUsed: 100,
                weeklyUsed: 39,
                resetTime: resetTime
            )
        ]

        for family in WidgetPresentationFamily.allCases {
            let result = presentation(metrics: metrics, family: family)
            let row = try XCTUnwrap(result.rows.first, "\(family)")

            XCTAssertEqual(result.rows.count, 1, "\(family)")
            XCTAssertEqual(result.hiddenRowCount, 0, "\(family)")
            XCTAssertEqual(row.quotaWindow, .session, "\(family)")
            XCTAssertEqual(row.limit?.used, 100, "\(family)")
            XCTAssertTrue(row.isBlocked, "\(family)")
            XCTAssertEqual(row.summaryText, "OUT", "\(family)")
            XCTAssertEqual(row.accessibilityValueText, "Session, Quota exhausted", "\(family)")
            XCTAssertNil(row.resetTime, "the reset preference remains authoritative")
        }
    }

    func testVisibleExhaustedWindowUsesExplicitBlockedStateInEveryFamily() throws {
        let metrics: [ServiceType: UsageMetrics] = [
            .codexCli: makeMetrics(.codexCli, weeklyUsed: 100)
        ]

        for family in WidgetPresentationFamily.allCases {
            let row = try XCTUnwrap(presentation(metrics: metrics, family: family).rows.first)

            XCTAssertEqual(row.quotaWindow, .weekly, "\(family)")
            XCTAssertTrue(row.isBlocked, "\(family)")
            XCTAssertEqual(row.summaryText, "OUT", "\(family)")
            XCTAssertEqual(row.compactSummaryText, "OUT", "\(family)")
            XCTAssertEqual(row.usageStatus, .critical, "\(family)")
        }
    }

    func testBlockedRowKeepsSelectedRowCountAndLeadsTheAccount() {
        var preferences = WidgetPreferences.defaults
        preferences.visibleQuotaWindows = [.session, .weekly, .codeReview]
        let result = presentation(
            metrics: [
                .claudeCode: makeMetrics(
                    .claudeCode,
                    sessionUsed: 20,
                    weeklyUsed: 100,
                    codeReviewUsed: 30
                )
            ],
            preferences: preferences
        )

        XCTAssertEqual(result.rows.count, 3)
        XCTAssertEqual(result.hiddenRowCount, 0)
        XCTAssertEqual(result.rows.map(\.quotaWindow), [.weekly, .session, .codeReview])
        XCTAssertEqual(result.rows.map(\.isBlocked), [true, false, false])
    }

    func testBlockedStatePreservesFreshAndStaleHealthMeaning() throws {
        let fresh = try XCTUnwrap(
            presentation(
                metrics: [.claudeCode: makeMetrics(.claudeCode, sessionUsed: 100, weeklyUsed: 39)]
            ).rows.first
        )
        let stale = try XCTUnwrap(
            presentation(
                metrics: [
                    .claudeCode: makeMetrics(
                        .claudeCode,
                        sessionUsed: 100,
                        weeklyUsed: 39,
                        lastUpdated: now.addingTimeInterval(-24 * 60 * 60)
                    )
                ]
            ).rows.first
        )

        XCTAssertEqual(fresh.health, .healthy)
        XCTAssertEqual(fresh.usageStatus, .critical)
        XCTAssertEqual(fresh.accessibilityValueText, "Session, Quota exhausted")
        XCTAssertEqual(stale.health, .stale)
        XCTAssertEqual(stale.usageStatus, .critical)
        XCTAssertEqual(stale.accessibilityValueText, "Session, Quota exhausted, Stale usage data")
    }

    func testEstimatedAtLimitWindowDoesNotClaimTheAccountIsBlocked() throws {
        let result = presentation(
            metrics: [
                .claudeCode: UsageMetrics(
                    service: .claudeCode,
                    sessionLimit: UsageLimit(
                        used: 100,
                        total: 100,
                        resetTime: now.addingTimeInterval(60 * 60),
                        isEstimated: true
                    ),
                    weeklyLimit: UsageLimit(used: 39, total: 100, resetTime: nil),
                    lastUpdated: now
                )
            ]
        )
        let row = try XCTUnwrap(result.rows.first)

        XCTAssertEqual(row.quotaWindow, .weekly)
        XCTAssertFalse(row.isBlocked)
        XCTAssertEqual(row.summaryText, "39% used")
    }

    func testSecondaryExhaustionRemainsVisibleWithoutClaimingProviderIsOut() {
        var preferences = WidgetPreferences.defaults
        preferences.visibleQuotaWindows = Set(WidgetQuotaWindow.allCases)
        let result = presentation(
            metrics: [
                .codexCli: UsageMetrics(
                    service: .codexCli,
                    sessionLimit: UsageLimit(used: 20, total: 100, resetTime: nil),
                    weeklyLimit: UsageLimit(used: 30, total: 100, resetTime: nil),
                    codeReviewLimit: UsageLimit(used: 100, total: 100, resetTime: nil),
                    additionalLimits: [
                        UsageLimit(used: 100, total: 100, resetTime: nil, periodKind: .daily)
                    ],
                    lastUpdated: now
                )
            ],
            preferences: preferences
        )

        XCTAssertEqual(result.rows.count, 4)
        XCTAssertTrue(result.rows.filter { $0.limit?.isAtLimit == true }.allSatisfy { !$0.isBlocked })
        XCTAssertFalse(result.rows.map(\.summaryText).contains("OUT"))
    }

    func testEnabledExtraUsageKeepsExhaustedPrimaryWindowNonblocking() throws {
        let metrics = UsageMetrics(
            service: .codexCli,
            sessionLimit: UsageLimit(used: 100, total: 100, resetTime: nil),
            weeklyLimit: UsageLimit(used: 20, total: 100, resetTime: nil),
            extraUsage: ExtraUsageStatus(state: .on),
            lastUpdated: now
        )

        let row = try XCTUnwrap(presentation(metrics: [.codexCli: metrics]).rows.first)

        XCTAssertEqual(row.quotaWindow, .weekly)
        XCTAssertFalse(row.isBlocked)
        XCTAssertNotEqual(row.summaryText, "OUT")
    }

    func testOneDepletedXAIWindowBlocksTheProvider() {
        var preferences = WidgetPreferences.defaults
        preferences.visibleQuotaWindows = [.session, .weekly]
        let result = presentation(
            metrics: [.xai: makeMetrics(.xai, sessionUsed: 100, weeklyUsed: 20)],
            preferences: preferences
        )

        XCTAssertEqual(result.rows.count, 2)
        XCTAssertTrue(result.rows.contains(where: \.isBlocked))
    }

    func testBothDepletedXAIWindowsBlockTheProvider() {
        var preferences = WidgetPreferences.defaults
        preferences.visibleQuotaWindows = [.session, .weekly]
        let result = presentation(
            metrics: [.xai: makeMetrics(.xai, sessionUsed: 100, weeklyUsed: 100)],
            preferences: preferences
        )

        XCTAssertEqual(result.rows.count, 2)
        XCTAssertTrue(result.rows.allSatisfy(\.isBlocked))
        XCTAssertTrue(result.rows.allSatisfy { $0.summaryText == "OUT" })
    }

    func testExhaustedAdditionalXAIPoolDoesNotBlockTheProvider() throws {
        var preferences = WidgetPreferences.defaults
        preferences.visibleQuotaWindows = [.session, .weekly]
        let metrics = UsageMetrics(
            service: .xai,
            sessionLimit: UsageLimit(used: 10, total: 100, resetTime: nil),
            weeklyLimit: UsageLimit(used: 20, total: 100, resetTime: nil),
            additionalLimits: [
                UsageLimit(used: 100, total: 100, resetTime: nil, periodKind: .weekly, label: "Spend pool")
            ],
            lastUpdated: now
        )
        let result = presentation(metrics: [.xai: metrics], preferences: preferences)

        let pool = try XCTUnwrap(result.rows.first { $0.quotaTitleKey == .model(label: "Spend pool") })
        XCTAssertTrue(pool.isAdditionalLimit)
        XCTAssertFalse(pool.isBlocked, "a legacy Cursor pool is secondary and never blocks xAI")
        XCTAssertFalse(result.rows.contains(where: \.isBlocked))
    }

    func testProviderBlockerLeadsAndKeepsTheSelectedRowBudget() throws {
        let sessionReset = now.addingTimeInterval(60 * 60)
        let weeklyReset = now.addingTimeInterval(2 * 60 * 60)
        let metrics = UsageMetrics(
            service: .xai,
            sessionLimit: UsageLimit(used: 100, total: 100, resetTime: sessionReset),
            weeklyLimit: UsageLimit(used: 100, total: 100, resetTime: weeklyReset),
            additionalLimits: [
                UsageLimit(used: 100, total: 100, resetTime: nil, periodKind: .weekly, label: "Other Models")
            ],
            lastUpdated: now
        )

        var hiddenPreferences = WidgetPreferences.defaults
        hiddenPreferences.visibleQuotaWindows = [.session]
        hiddenPreferences.showsResetTime = true
        let hidden = presentation(
            metrics: [.xai: metrics],
            preferences: hiddenPreferences,
            family: .small
        )
        let hiddenHeadline = try XCTUnwrap(hidden.rows.first)

        XCTAssertEqual(hidden.rows.count, 1, "the blocker must keep the selected row budget")
        XCTAssertFalse(hiddenHeadline.isAdditionalLimit)
        XCTAssertTrue(hiddenHeadline.isBlocked)
        XCTAssertEqual(hiddenHeadline.quotaTitleKey, .weekly)
        XCTAssertEqual(hiddenHeadline.resetTime, weeklyReset)
    }

    func testBlockedResetTimeHonorsRecentDueGraceAndHidesExpiredDates() throws {
        var preferences = WidgetPreferences.defaults
        preferences.showsResetTime = true
        let recentReset = now.addingTimeInterval(-ProviderBlockingPolicy.resetDueGracePeriod + 1)
        let expiredReset = now.addingTimeInterval(-ProviderBlockingPolicy.resetDueGracePeriod - 1)

        let recent = try XCTUnwrap(
            presentation(
                metrics: [
                    .claudeCode: makeMetrics(
                        .claudeCode,
                        sessionUsed: 100,
                        weeklyUsed: 20,
                        resetTime: recentReset
                    )
                ],
                preferences: preferences
            ).rows.first
        )
        let expired = try XCTUnwrap(
            presentation(
                metrics: [
                    .claudeCode: makeMetrics(
                        .claudeCode,
                        sessionUsed: 100,
                        weeklyUsed: 20,
                        resetTime: expiredReset
                    )
                ],
                preferences: preferences
            ).rows.first
        )

        XCTAssertTrue(recent.isBlocked)
        XCTAssertEqual(recent.resetTime, recentReset)
        XCTAssertTrue(expired.isBlocked)
        XCTAssertNil(expired.resetTime)
    }

    func testHiddenAdditionalLimitDoesNotBlockAnAccount() throws {
        var preferences = WidgetPreferences.defaults
        preferences.visibleQuotaWindows = [.session]
        let result = presentation(
            metrics: [
                .xai: UsageMetrics(
                    service: .xai,
                    sessionLimit: UsageLimit(used: 12, total: 100, resetTime: nil),
                    weeklyLimit: UsageLimit(used: 23, total: 100, resetTime: nil),
                    additionalLimits: [
                        UsageLimit(
                            used: 100,
                            total: ServiceType.xaiPercentPoolTotal,
                            resetTime: nil,
                            periodKind: .weekly,
                            label: "Other Models"
                        )
                    ],
                    lastUpdated: now
                )
            ],
            preferences: preferences
        )
        let row = try XCTUnwrap(result.rows.first)

        XCTAssertEqual(result.rows.count, 1)
        XCTAssertFalse(row.isBlocked)
        XCTAssertFalse(row.isAdditionalLimit)
        XCTAssertEqual(row.quotaWindow, .session)
    }

    func testUrgencyAndOverflowAccountForBlockersHiddenByWindowPreferences() {
        var preferences = WidgetPreferences.defaults
        preferences.accountOrdering = .urgency
        let metrics: [ServiceType: UsageMetrics] = [
            .claudeCode: makeMetrics(.claudeCode, sessionUsed: 100, weeklyUsed: 10),
            .codexCli: makeMetrics(.codexCli, sessionUsed: 100, weeklyUsed: 20),
            .xai: makeMetrics(.xai, sessionUsed: 100, weeklyUsed: 30),
            .openRouter: makeMetrics(.openRouter, sessionUsed: nil, weeklyUsed: 99)
        ]

        let result = presentation(metrics: metrics, preferences: preferences, family: .medium)

        XCTAssertEqual(result.rows.count, 2)
        XCTAssertEqual(result.hiddenRowCount, 2)
        XCTAssertTrue(result.rows.allSatisfy(\.isBlocked))
        XCTAssertFalse(result.rows.contains { $0.service == .openRouter })
    }

    func testExplicitMissingSelectionIsUnavailableRatherThanHealthy() throws {
        var preferences = WidgetPreferences.defaults
        let missing = WidgetAccountIdentifier.account(
            service: .codexCli,
            id: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 9))
        )
        preferences.accountSelection = .explicit([missing])

        let row = try XCTUnwrap(
            presentation(metrics: [:], preferences: preferences).rows.first
        )

        XCTAssertEqual(row.accountIdentifier, missing)
        XCTAssertEqual(row.service, .codexCli)
        XCTAssertEqual(row.health, .unavailable)
        XCTAssertNil(row.usageStatus)
        XCTAssertEqual(row.summaryText, "Unavailable")
    }

    func testMissingAccountProducesOneUnavailableRowWithoutHidingHealthyRows() {
        var preferences = WidgetPreferences.defaults
        let missing = WidgetAccountIdentifier.account(
            service: .codexCli,
            id: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 9))
        )
        preferences.accountSelection = .explicit([.provider(.claudeCode), missing])
        preferences.visibleQuotaWindows = [.session, .weekly, .codeReview]

        let result = presentation(
            metrics: [
                .claudeCode: makeMetrics(
                    .claudeCode,
                    sessionUsed: 10,
                    weeklyUsed: 20,
                    codeReviewUsed: 30
                )
            ],
            preferences: preferences,
            family: .large
        )

        XCTAssertEqual(result.rows.count, 4)
        XCTAssertEqual(result.rows.filter { $0.health == .unavailable }.count, 1)
        XCTAssertEqual(result.hiddenRowCount, 0)
    }

    func testExplicitEmptySelectionAndUnavailableCacheHaveDistinctStates() {
        var noSelectionPreferences = WidgetPreferences.defaults
        noSelectionPreferences.accountSelection = .explicit([])

        let noSelection = presentation(
            metrics: [.xai: makeMetrics(.xai, weeklyUsed: 20)],
            preferences: noSelectionPreferences
        )
        let unavailable = presentation(metrics: [:])

        XCTAssertEqual(noSelection.emptyState, .noSelection)
        XCTAssertTrue(noSelection.emptyState?.detail.contains("MeterBar Settings") ?? false)
        XCTAssertEqual(unavailable.emptyState, .unavailable)
        XCTAssertNotEqual(noSelection.emptyState, unavailable.emptyState)
    }

    func testOverflowCountsOnlySelectedAvailableQuotaRows() {
        var preferences = WidgetPreferences.defaults
        preferences.visibleQuotaWindows = [.session, .weekly]
        preferences.accountSelection = .explicit([.provider(.claudeCode)])
        let metrics: [ServiceType: UsageMetrics] = [
            .claudeCode: makeMetrics(.claudeCode, sessionUsed: 10, weeklyUsed: 20),
            .codexCli: makeMetrics(.codexCli, sessionUsed: 30, weeklyUsed: 40),
            .xai: makeMetrics(.xai, sessionUsed: nil, weeklyUsed: 50)
        ]

        let result = presentation(
            metrics: metrics,
            preferences: preferences,
            family: .small
        )

        XCTAssertEqual(result.rows.map(\.quotaWindow), [.session, .weekly])
        XCTAssertEqual(result.hiddenRowCount, 0)
    }

    func testAccountSnapshotsReplaceAggregateProviderRowAndPreserveNames() {
        let firstID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))
        let secondID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2))
        let aggregate: [ServiceType: UsageMetrics] = [
            .claudeCode: makeMetrics(.claudeCode, weeklyUsed: 90)
        ]
        let accounts = [
            AccountUsageSnapshot(
                id: firstID,
                name: "Personal",
                metrics: makeMetrics(.claudeCode, weeklyUsed: 10)
            ),
            AccountUsageSnapshot(
                id: secondID,
                name: "Work",
                metrics: makeMetrics(.claudeCode, weeklyUsed: 20)
            )
        ]

        let result = presentation(
            metrics: aggregate,
            accountMetrics: accounts,
            family: .large
        )

        XCTAssertEqual(result.rows.map(\.accountName), ["Personal", "Work"])
        XCTAssertEqual(
            result.rows.map(\.accountIdentifier),
            [
                .account(service: .claudeCode, id: firstID),
                .account(service: .claudeCode, id: secondID)
            ]
        )
    }
}
