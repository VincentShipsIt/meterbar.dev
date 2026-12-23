import Foundation
import MeterBarShared
import XCTest

final class WidgetPresentationTests: WidgetPresentationTestCase {
    func testFamilyBudgetsReserveOverflowSlotAndReportExactOmittedCount() {
        let cases: [(WidgetPresentationFamily, Int, Int, Int)] = [
            (.small, 3, 3, 0),
            (.small, 4, 2, 2),
            (.medium, 3, 3, 0),
            (.medium, 4, 2, 2),
            (.large, 7, 7, 0),
            (.large, 8, 6, 2)
        ]

        for (family, total, visible, hidden) in cases {
            let budget = WidgetFamilyRowBudget.plan(totalRowCount: total, family: family)
            XCTAssertEqual(budget.visibleRowCount, visible, "\(family) visible rows")
            XCTAssertEqual(budget.hiddenRowCount, hidden, "\(family) hidden rows")
        }

        XCTAssertEqual(
            WidgetFamilyRowBudget.plan(totalRowCount: -1, family: .small),
            WidgetFamilyRowBudget(visibleRowCount: 0, hiddenRowCount: 0)
        )
    }

    func testDetailedFamilyBudgetsLeaveRoomForMetadataAndOverflow() {
        XCTAssertEqual(
            WidgetFamilyRowBudget.plan(
                totalRowCount: 3,
                family: .medium,
                showsDetails: true
            ),
            WidgetFamilyRowBudget(visibleRowCount: 2, hiddenRowCount: 1)
        )
        XCTAssertEqual(
            WidgetFamilyRowBudget.plan(
                totalRowCount: 6,
                family: .large,
                showsDetails: true
            ),
            WidgetFamilyRowBudget(visibleRowCount: 5, hiddenRowCount: 1)
        )
    }

    func testEnabledResetDetailsDoNotReduceBudgetWhenNoRowHasResetMetadata() {
        var preferences = WidgetPreferences.defaults
        preferences.showsResetTime = true
        let result = presentation(
            metrics: [
                .claudeCode: makeMetrics(.claudeCode, weeklyUsed: 10),
                .codexCli: makeMetrics(.codexCli, weeklyUsed: 20),
                .xai: makeMetrics(.xai, weeklyUsed: 30)
            ],
            preferences: preferences,
            family: .medium
        )

        XCTAssertEqual(result.rows.count, 3)
        XCTAssertEqual(result.hiddenRowCount, 0)
        XCTAssertTrue(result.rows.allSatisfy { $0.resetTime == nil })
    }

    func testEveryFamilyAppliesTheSameProviderOrderingBeforeItsBudget() {
        let metrics: [ServiceType: UsageMetrics] = [
            .openRouter: makeMetrics(.openRouter, weeklyUsed: 40),
            .xai: makeMetrics(.xai, weeklyUsed: 30),
            .codexCli: makeMetrics(.codexCli, weeklyUsed: 20),
            .claudeCode: makeMetrics(.claudeCode, weeklyUsed: 10)
        ]
        let expectedOrder: [ServiceType] = [.claudeCode, .codexCli, .xai, .openRouter]

        let small = presentation(metrics: metrics, family: .small)
        let medium = presentation(metrics: metrics, family: .medium)
        let large = presentation(metrics: metrics, family: .large)

        XCTAssertEqual(small.rows.map(\.service), Array(expectedOrder.prefix(2)))
        XCTAssertEqual(small.hiddenRowCount, 2)
        XCTAssertEqual(medium.rows.map(\.service), Array(expectedOrder.prefix(2)))
        XCTAssertEqual(medium.hiddenRowCount, 2)
        XCTAssertEqual(large.rows.map(\.service), expectedOrder)
        XCTAssertEqual(large.hiddenRowCount, 0)
    }

    func testUrgencyOrderingUsesOnlySelectedWindowsAndFallsBackToProviderOrder() {
        var preferences = WidgetPreferences.defaults
        preferences.accountOrdering = .urgency
        preferences.visibleQuotaWindows = [.weekly]
        let metrics: [ServiceType: UsageMetrics] = [
            .claudeCode: makeMetrics(.claudeCode, sessionUsed: 99, weeklyUsed: 10),
            .codexCli: makeMetrics(.codexCli, sessionUsed: 5, weeklyUsed: 80),
            .xai: makeMetrics(.xai, sessionUsed: 60, weeklyUsed: 80)
        ]

        let result = presentation(
            metrics: metrics,
            preferences: preferences,
            family: .large
        )

        XCTAssertEqual(result.rows.map(\.service), [.codexCli, .xai, .claudeCode])
    }

    func testUrgencyOrderingIncludesVisibleAdditionalLimits() {
        var preferences = WidgetPreferences.defaults
        preferences.accountOrdering = .urgency
        preferences.visibleQuotaWindows = [.weekly]
        let metrics: [ServiceType: UsageMetrics] = [
            .claudeCode: makeMetrics(.claudeCode, weeklyUsed: 90),
            .xai: makeMetrics(
                .xai,
                weeklyUsed: 10,
                additionalLimits: [
                    UsageLimit(used: 100, total: 100, resetTime: nil, periodKind: .weekly)
                ]
            )
        ]

        let result = presentation(
            metrics: metrics,
            preferences: preferences,
            family: .large
        )

        XCTAssertEqual(uniqueServices(in: result), [.xai, .claudeCode])
    }

    func testSecondaryAdditionalExhaustionDoesNotOverrideProviderUrgency() {
        var preferences = WidgetPreferences.defaults
        preferences.accountOrdering = .urgency
        preferences.visibleQuotaWindows = [.weekly]
        let metrics: [ServiceType: UsageMetrics] = [
            .claudeCode: makeMetrics(.claudeCode, weeklyUsed: 90),
            .xai: makeMetrics(
                .xai,
                weeklyUsed: 10,
                additionalLimits: [
                    UsageLimit(used: 100, total: 100, resetTime: nil, periodKind: .daily)
                ]
            )
        ]

        let result = presentation(
            metrics: metrics,
            preferences: preferences,
            family: .large
        )

        XCTAssertEqual(result.rows.map(\.service), [.claudeCode, .xai])
        XCTAssertFalse(result.rows.contains(where: \.isBlocked))
    }

    func testUrgencyOrderingUsesWidgetWindowForAdditionalLimitPeriod() {
        var preferences = WidgetPreferences.defaults
        preferences.accountOrdering = .urgency
        preferences.visibleQuotaWindows = [.session]
        let metrics: [ServiceType: UsageMetrics] = [
            .claudeCode: makeMetrics(.claudeCode, sessionUsed: 20, weeklyUsed: 90),
            .xai: makeMetrics(
                .xai,
                sessionUsed: 5,
                weeklyUsed: 10,
                additionalLimits: [
                    UsageLimit(used: 100, total: 100, resetTime: nil, periodKind: .daily)
                ]
            )
        ]

        let result = presentation(
            metrics: metrics,
            preferences: preferences,
            family: .large
        )

        XCTAssertEqual(uniqueServices(in: result), [.xai, .claudeCode])
    }

    func testUsedAndRemainingModesProduceComplementaryValues() throws {
        let metrics: [ServiceType: UsageMetrics] = [
            .claudeCode: makeMetrics(.claudeCode, weeklyUsed: 25)
        ]
        var usedPreferences = WidgetPreferences.defaults
        usedPreferences.displayMode = .used
        var remainingPreferences = usedPreferences
        remainingPreferences.displayMode = .remaining

        let used = try XCTUnwrap(
            presentation(metrics: metrics, preferences: usedPreferences).rows.first
        )
        let remaining = try XCTUnwrap(
            presentation(metrics: metrics, preferences: remainingPreferences).rows.first
        )

        XCTAssertEqual(used.progressValue, 25)
        XCTAssertEqual(used.summaryText, "25% used")
        XCTAssertEqual(remaining.progressValue, 75)
        XCTAssertEqual(remaining.summaryText, "75% left")
        XCTAssertEqual(used.progressTotal, remaining.progressTotal)
    }

    func testOpenRouterDefaultsToLegacyRemainingBalanceUntilDisplayModeIsChosen() throws {
        let metrics: [ServiceType: UsageMetrics] = [
            .openRouter: makeMetrics(.openRouter, weeklyUsed: 25)
        ]
        let legacy = try XCTUnwrap(presentation(metrics: metrics).rows.first)
        var explicitlyUsed = WidgetPreferences.defaults
        explicitlyUsed.preservesLegacyOpenRouterBalance = false

        let used = try XCTUnwrap(
            presentation(metrics: metrics, preferences: explicitlyUsed).rows.first
        )

        XCTAssertEqual(legacy.displayMode, .used)
        XCTAssertEqual(legacy.progressValue, 25)
        XCTAssertEqual(legacy.summaryText, "$75.00 left")
        XCTAssertEqual(legacy.compactSummaryText, "$75.00")
        XCTAssertEqual(used.displayMode, .used)
        XCTAssertEqual(used.summaryText, "$25.00 used")
        XCTAssertEqual(used.compactSummaryText, "$25.00 used")
    }

    func testSelectedQuotaWindowsUseStableOrderAndIgnoreUnavailableWindows() {
        var preferences = WidgetPreferences.defaults
        preferences.visibleQuotaWindows = [.codeReview, .weekly, .session]
        let metrics: [ServiceType: UsageMetrics] = [
            .claudeCode: makeMetrics(
                .claudeCode,
                sessionUsed: 10,
                weeklyUsed: 20,
                codeReviewUsed: 30,
                modelLimitLabel: "Fable"
            ),
            .xai: makeMetrics(.xai, sessionUsed: nil, weeklyUsed: 40)
        ]

        let result = presentation(
            metrics: metrics,
            preferences: preferences,
            family: .large
        )

        XCTAssertEqual(
            result.rows.map { "\($0.service.rawValue):\($0.quotaWindow.rawValue)" },
            [
                "Claude Code:session",
                "Claude Code:weekly",
                "Claude Code:codeReview",
                "xAI:weekly"
            ]
        )
        XCTAssertEqual(result.rows[2].quotaTitle, "Fable")
        XCTAssertEqual(result.rows[1].quotaTitle, "Weekly")
        XCTAssertEqual(result.rows[3].quotaTitle, "Weekly")
    }

    func testResetAndFreshnessMetadataObeyIndependentToggles() throws {
        let resetTime = now.addingTimeInterval(600)
        let metrics: [ServiceType: UsageMetrics] = [
            .claudeCode: makeMetrics(
                .claudeCode,
                weeklyUsed: 25,
                resetTime: resetTime
            )
        ]

        for showsReset in [false, true] {
            for showsFreshness in [false, true] {
                var preferences = WidgetPreferences.defaults
                preferences.showsResetTime = showsReset
                preferences.showsFreshness = showsFreshness

                let row = try XCTUnwrap(
                    presentation(metrics: metrics, preferences: preferences).rows.first
                )

                XCTAssertEqual(row.resetTime, showsReset ? resetTime : nil)
                XCTAssertEqual(row.freshnessDate, showsFreshness ? now : nil)
            }
        }
    }

    func testStalenessBoundaryIsHealthyAndOneSecondOlderIsStale() throws {
        let threshold: TimeInterval = 3_600
        let atBoundary: [ServiceType: UsageMetrics] = [
            .claudeCode: makeMetrics(
                .claudeCode,
                weeklyUsed: 25,
                lastUpdated: now.addingTimeInterval(-threshold)
            )
        ]
        let older: [ServiceType: UsageMetrics] = [
            .claudeCode: makeMetrics(
                .claudeCode,
                weeklyUsed: 25,
                lastUpdated: now.addingTimeInterval(-threshold - 1)
            )
        ]

        let healthy = try XCTUnwrap(
            presentation(metrics: atBoundary, stalenessThreshold: threshold).rows.first
        )
        let stale = try XCTUnwrap(
            presentation(metrics: older, stalenessThreshold: threshold).rows.first
        )

        XCTAssertEqual(healthy.health, .healthy)
        XCTAssertNotNil(healthy.usageStatus)
        XCTAssertEqual(stale.health, .stale)
        XCTAssertNil(stale.usageStatus)
    }

    // MARK: - Demo mode

    func testMediumWidgetRendersDemoDataAsHealthyRowsWithSingleAmberBand() {
        let result = presentation(
            metrics: DemoData.metrics(now: now),
            family: .medium
        )

        XCTAssertNil(result.emptyState)
        XCTAssertFalse(result.rows.isEmpty)
        // Fresh (`lastUpdated == now`), so every row is healthy — never stale.
        XCTAssertTrue(result.rows.allSatisfy { $0.health == .healthy })
        // Mostly green with exactly one amber band, and zero red.
        let statuses = result.rows.map(\.usageStatus)
        XCTAssertEqual(statuses.filter { $0 == .warning }.count, 1)
        XCTAssertFalse(statuses.contains(.critical))
        // Only generic product providers, never owner project names.
        XCTAssertTrue(result.rows.allSatisfy { Set(ServiceType.allCases).contains($0.service) })
    }

    // MARK: - Quota title routing

    /// Which quota title a row shows is one decision with two readers: the app
    /// and CLI take `quotaTitle`, the widget extension localizes
    /// `quotaTitleKey`. The extension used to re-derive the routing from
    /// `(service, quotaWindow)` on its own side, so this pins the two to the
    /// same answer for every provider, window, and pool shape.
    func testQuotaTitleIsDerivedFromTheSharedRoutingKey() {
        for service in ServiceType.allCases {
            for total in [ServiceType.xaiPercentPoolTotal, 500] {
                for row in allWindowRows(service: service, total: total) {
                    XCTAssertEqual(
                        row.quotaTitle,
                        row.quotaTitleKey.englishTitle,
                        "\(service) \(row.quotaWindow) total \(total)"
                    )
                    XCTAssertEqual(
                        row.quotaTitleKey,
                        expectedQuotaTitleKey(
                            service: service,
                            window: row.quotaWindow,
                            total: total
                        ),
                        "\(service) \(row.quotaWindow) total \(total)"
                    )
                }
            }
        }
    }

    /// The routing table itself, spelled out once so a change to it has to be
    /// deliberate.
    private func expectedQuotaTitleKey(
        service: ServiceType,
        window: WidgetQuotaWindow,
        total: Double
    ) -> ServiceType.QuotaTitleKey {
        switch (service, window) {
        case (.claudeCode, .codeReview): return .model(label: "Fable")
        case (.xai, .codeReview): return .onDemand
        case (_, .codeReview): return .codeReview
        case (.openRouter, .session): return .keyLimit
        case (.xai, .session): return .session
        case (_, .session): return .session
        case (.openRouter, .weekly), (.claudePlatform, .weekly): return .accountCredits
        case (.xai, .weekly): return .weekly
        case (_, .weekly): return .weekly
        }
    }

    private func uniqueServices(in presentation: WidgetPresentation) -> [ServiceType] {
        var seen = Set<WidgetAccountIdentifier>()
        return presentation.rows.compactMap { row in
            guard seen.insert(row.accountIdentifier).inserted else { return nil }
            return row.service
        }
    }

    /// One row per quota window for a single provider, built through the real
    /// planner rather than a hand-made row.
    private func allWindowRows(service: ServiceType, total: Double) -> [WidgetPresentationRow] {
        var preferences = WidgetPreferences.defaults
        preferences.visibleQuotaWindows = Set(WidgetQuotaWindow.allCases)
        let rows = presentation(
            metrics: [
                service: makeMetrics(
                    service,
                    sessionUsed: 10,
                    weeklyUsed: 10,
                    codeReviewUsed: 10,
                    total: total,
                    modelLimitLabel: "Fable"
                )
            ],
            preferences: preferences,
            family: .large
        ).rows
        XCTAssertEqual(
            Set(rows.map(\.quotaWindow)),
            Set(WidgetQuotaWindow.allCases),
            "\(service): every quota window must be represented"
        )
        return rows
    }

    func testGrokMonthlyWeeklySlotIsTitledMonthlyNeverWeekly() {
        var preferences = WidgetPreferences.defaults
        preferences.visibleQuotaWindows = [.weekly]
        let presentation = presentation(
            metrics: [
                .xai: UsageMetrics(
                    service: .xai,
                    weeklyLimit: UsageLimit(used: 41, total: 100, resetTime: nil, periodKind: .monthly),
                    lastUpdated: now
                )
            ],
            preferences: preferences
        )
        let row = presentation.rows.first { $0.service == .xai && $0.quotaWindow == .weekly }

        XCTAssertEqual(row?.quotaTitleKey, .monthly)
        XCTAssertEqual(row?.quotaTitle, "Monthly")
        XCTAssertNotEqual(row?.quotaTitle, "Weekly")
    }

    func testAdditionalLimitsAppearAsExtraWidgetRows() {
        var preferences = WidgetPreferences.defaults
        preferences.visibleQuotaWindows = Set(WidgetQuotaWindow.allCases)
        let presentation = presentation(
            metrics: [
                .xai: UsageMetrics(
                    service: .xai,
                    sessionLimit: UsageLimit(used: 10, total: 100, resetTime: nil, periodKind: .session),
                    weeklyLimit: UsageLimit(used: 20, total: 100, resetTime: nil, periodKind: .weekly),
                    additionalLimits: [
                        UsageLimit(used: 30, total: 100, resetTime: nil, periodKind: .daily)
                    ],
                    lastUpdated: now
                )
            ],
            preferences: preferences
        )
        let titles = presentation.rows.filter { $0.service == .xai }.map(\.quotaTitle)

        XCTAssertTrue(titles.contains("Session"))
        XCTAssertTrue(titles.contains("Weekly"))
        XCTAssertTrue(titles.contains("Daily"), titles.joined(separator: ", "))
    }

    func testLegacyCursorMonthlyPoolsKeepTheirTitlesInsideTheXAICard() {
        var preferences = WidgetPreferences.defaults
        preferences.visibleQuotaWindows = Set(WidgetQuotaWindow.allCases)
        let presentation = presentation(
            metrics: [
                .xai: UsageMetrics(
                    service: .xai,
                    weeklyLimit: UsageLimit(
                        used: 64,
                        total: ServiceType.xaiPercentPoolTotal,
                        resetTime: nil
                    ),
                    additionalLimits: [
                        UsageLimit(
                            used: 18,
                            total: ServiceType.xaiPercentPoolTotal,
                            resetTime: nil,
                            label: ServiceType.legacyCursorModelsLabel
                        ),
                        UsageLimit(
                            used: 22,
                            total: ServiceType.xaiPercentPoolTotal,
                            resetTime: nil,
                            label: ServiceType.legacyOtherModelsLabel
                        )
                    ],
                    lastUpdated: now
                )
            ],
            preferences: preferences
        )
        let keys = presentation.rows.filter { $0.service == .xai }.map(\.quotaTitleKey)

        XCTAssertTrue(keys.contains(.weekly), "\(keys)")
        XCTAssertTrue(keys.contains(.cursorModels), "\(keys)")
        XCTAssertTrue(keys.contains(.otherModels), "\(keys)")
    }

    func testCreditRemainderLeadsTheWidgetWithoutAPercentOrBar() {
        let preferences = WidgetPreferences.defaults
        let result = presentation(
            metrics: [
                .codexCli: makeMetrics(
                    .codexCli,
                    weeklyUsed: 100,
                    additionalLimits: [
                        UsageLimit(
                            used: 0,
                            total: 61_586.14,
                            resetTime: nil,
                            label: "Credits",
                            reading: .remainder
                        )
                    ]
                )
            ],
            preferences: preferences,
            family: .medium
        )

        XCTAssertEqual(result.rows.map(\.quotaTitle), ["Credits"])
        let first = result.rows.first
        XCTAssertEqual(first?.quotaTitle, "Credits")
        XCTAssertEqual(first?.summaryText, "61,586.14 left")
        XCTAssertEqual(first?.drawsDepletingBar, false)
        XCTAssertFalse(first?.summaryText.contains("%") ?? true)
    }

    func testOpenRouterZeroBalanceWidgetSummaryReadsAsDollars() throws {
        var preferences = WidgetPreferences.defaults
        preferences.preservesLegacyOpenRouterBalance = false
        let result = presentation(
            metrics: [
                .openRouter: UsageMetrics(
                    service: .openRouter,
                    weeklyLimit: UsageLimit(used: 0, total: 0, resetTime: nil, reading: .remainder)
                )
            ],
            preferences: preferences
        )

        let row = try XCTUnwrap(result.rows.first)
        XCTAssertEqual(row.summaryText, "$0.00 left")
    }

    func testRequestCountWithoutAQuotaShowsTheNumberAndNoBar() throws {
        let counted = UsageMetrics(service: .xai, requestsUsed: 1_234, lastUpdated: now)
        let row = try XCTUnwrap(presentation(metrics: [.xai: counted]).rows.first)
        XCTAssertEqual(row.summaryText, "1,234 used")
        XCTAssertEqual(row.quotaTitle, "Monthly")
        XCTAssertEqual(row.health, .healthy)
        XCTAssertFalse(row.drawsDepletingBar)
        XCTAssertNil(row.progressValue)
        XCTAssertNil(row.usageStatus)
        XCTAssertEqual(
            WidgetBurnDownPlanner.makePresentation(
                metrics: [.xai: counted], accountMetrics: [], preferences: .defaults, family: .large, now: now
            ).emptyState,
            .unavailable
        )

        let measured = UsageMetrics(
            service: .xai,
            weeklyLimit: UsageLimit(used: 10, total: 100, resetTime: nil),
            requestsUsed: 1_234,
            lastUpdated: now
        )
        XCTAssertEqual(presentation(metrics: [.xai: measured]).rows.map(\.requestsUsed), [nil])
    }
}
