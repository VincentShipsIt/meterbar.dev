import XCTest
@testable import MeterBar
import MeterBarShared

/// Limit row titles, routing keys and notes.
final class ProviderSnapshotLimitTests: ProviderSnapshotTestCase {
    /// The shared routing key each `(service, window, total)` triple resolves
    /// to, spelled out independently of `ServiceType` so a routing change has to
    /// be made deliberately in both places. Mirrors the widget-side table in
    /// `WidgetPresentationTests`.
    private func expectedQuotaTitleKey(
        service: ServiceType,
        kind: SnapshotLimit.Kind,
        limitTotal: Double,
        modelLimitLabel: String?
    ) -> ServiceType.QuotaTitleKey {
        switch kind {
        case .session:
            switch service {
            case .openRouter: return .keyLimit
            case .claudeCode,
                 .codexCli,
                 .xai,
                 .kimiCode,
                 .zaiCodingPlan,
                 .githubCopilot,
                 .museCode,
                 .museApp,
                 .claudePlatform,
                 .antigravity: return .session
            }
        case .weekly:
            switch service {
            case .openRouter, .claudePlatform: return .accountCredits
            case .claudeCode,
                 .codexCli,
                 .xai,
                 .kimiCode,
                 .zaiCodingPlan,
                 .githubCopilot,
                 .museCode,
                 .museApp,
                 .antigravity: return .weekly
            }
        case .codeReview:
            switch service {
            case .claudeCode: return .model(label: modelLimitLabel)
            case .xai: return .onDemand
            case .codexCli,
                 .openRouter,
                 .kimiCode,
                 .zaiCodingPlan,
                 .githubCopilot,
                 .museCode,
                 .museApp,
                 .claudePlatform,
                 .antigravity: return .codeReview
            }
        case .additional:
            return .quota
        }
    }

    // MARK: - Quota title routing

    /// Every built limit carries the shared routing key, and its English title
    /// stays that key's English words. Localization switches over the key, so a
    /// limit whose key disagreed with the routing would translate as some other
    /// window without any English-language symptom.
    func testBuiltLimitsCarryTheSharedQuotaTitleRoutingKey() {
        for service in ServiceType.allCases {
            for total in [ServiceType.xaiPercentPoolTotal, 500] {
                let metrics = UsageMetrics(
                    service: service,
                    sessionLimit: UsageLimit(used: 4, total: total, resetTime: nil),
                    weeklyLimit: UsageLimit(used: 64, total: total, resetTime: nil),
                    codeReviewLimit: UsageLimit(used: 12, total: total, resetTime: nil),
                    modelLimitLabel: service == .claudeCode ? "Fable" : nil
                )
                let limits = ProviderSnapshotBuilder.limits(for: metrics, account: ProviderAccount(service: service, scope: .providerWide))
                XCTAssertEqual(limits.count, 3, "\(service) total \(total)")

                for limit in limits {
                    let expected = expectedQuotaTitleKey(
                        service: service,
                        kind: limit.kind,
                        limitTotal: total,
                        modelLimitLabel: metrics.modelLimitLabel
                    )
                    let context = "\(service) \(limit.id) total \(total)"
                    XCTAssertEqual(limit.quotaTitleKey, expected, context)
                    XCTAssertEqual(limit.title, expected.englishTitle, context)
                }
            }
        }
    }

    /// The parsed Claude model label is provider data: it stays verbatim in the
    /// English title and in the localized one, and only a missing label falls
    /// back to translated "Model" copy.
    func testClaudeModelWindowKeepsTheParsedLabelVerbatim() {
        let labeled = ProviderSnapshotBuilder.limits(
            for: makeMetrics(service: .claudeCode, codeReview: 10, modelLimitLabel: "Fable"),
            account: ProviderAccount(service: .claudeCode, scope: .providerWide)
        )
        XCTAssertEqual(labeled.map(\.quotaTitleKey), [.model(label: "Fable")])
        XCTAssertEqual(labeled.map(\.localizedTitle), ["Fable"])

        let unlabeled = ProviderSnapshotBuilder.limits(
            for: makeMetrics(service: .claudeCode, codeReview: 10),
            account: ProviderAccount(service: .claudeCode, scope: .providerWide)
        )
        XCTAssertEqual(unlabeled.map(\.quotaTitleKey), [.model(label: nil)])
    }

    /// Copy handed in directly — pseudo-localized layout fixtures, previews —
    /// is not routed, so it renders verbatim instead of being string-matched
    /// back onto a quota window.
    func testDirectlyTitledLimitIsNotRoutedThroughTheCatalog() {
        let limit = SnapshotLimit(
            id: "credits",
            kind: .weekly,
            title: "Credits",
            usageLimit: UsageLimit(used: 4, total: 10, resetTime: nil)
        )

        XCTAssertNil(limit.quotaTitleKey)
        XCTAssertEqual(limit.localizedTitle, "Credits")
    }

    // MARK: - Limits

    func testThirdLimitUsesReportedClaudeModelLabelAndCodeReviewForCodex() {
        let claudeLimits = ProviderSnapshotBuilder.limits(
            for: makeMetrics(service: .claudeCode, codeReview: 10, modelLimitLabel: "Fable"),
            account: ProviderAccount(service: .claudeCode, scope: .providerWide)
        )
        let codexLimits = ProviderSnapshotBuilder.limits(
            for: makeMetrics(service: .codexCli, codeReview: 10),
            account: ProviderAccount(service: .codexCli, scope: .providerWide)
        )

        XCTAssertEqual(claudeLimits.map(\.title), ["Fable"])
        XCTAssertEqual(codexLimits.map(\.title), ["Code Review"])
    }

    func testLegacyClaudeModelLimitUsesNeutralLabel() {
        let limits = ProviderSnapshotBuilder.limits(
            for: makeMetrics(service: .claudeCode, codeReview: 10),
            account: ProviderAccount(service: .claudeCode, scope: .providerWide)
        )

        XCTAssertEqual(limits.map(\.title), ["Model"])
    }

    func testOpenRouterUsesCurrencyCreditLabels() {
        let limits = ProviderSnapshotBuilder.limits(
            for: makeMetrics(service: .openRouter, session: 10, weekly: 20),
            account: ProviderAccount(service: .openRouter, scope: .providerWide)
        )

        XCTAssertEqual(limits.map(\.title), ["Key limit", "Account credits"])
        XCTAssertTrue(limits.allSatisfy { $0.valueStyle == .currency })
    }

    // A legacy Cursor account's long window resets with `billingCycleEnd`. Its
    // percent-of-100 pools match the dashboard's Cursor Models / Other Models
    // bars and sit beside a monthly headline gauge; a request-count grant keeps
    // the Monthly label.
    private func legacyPool(_ used: Double, label: String) -> UsageLimit {
        UsageLimit(used: used, total: 100, resetTime: nil, label: label)
    }

    private func legacyPoolMetrics(autoUsed: Double, apiUsed: Double) -> UsageMetrics {
        let roomiest = min(autoUsed, apiUsed)
        return UsageMetrics(
            service: .xai,
            weeklyLimit: UsageLimit(used: roomiest, total: 100, resetTime: nil, periodKind: .monthly),
            additionalLimits: [
                legacyPool(autoUsed, label: ServiceType.legacyCursorModelsLabel),
                legacyPool(apiUsed, label: ServiceType.legacyOtherModelsLabel)
            ]
        )
    }

    func testCursorPercentPoolsUseDashboardTitles() {
        let limits = ProviderSnapshotBuilder.limits(
            for: legacyPoolMetrics(autoUsed: 4, apiUsed: 64),
            account: ProviderAccount(service: .xai, scope: .providerWide)
        )

        XCTAssertEqual(limits.map(\.title), ["Monthly", "Cursor Models", "Other Models"])
        XCTAssertEqual(limits.map(\.kind), [.weekly, .additional, .additional])
    }

    func testCursorLegacyRequestQuotaKeepsMonthlyLabel() {
        let metrics = UsageMetrics(
            service: .xai,
            weeklyLimit: UsageLimit(used: 137, total: 500, resetTime: nil, periodKind: .monthly)
        )
        let limits = ProviderSnapshotBuilder.limits(for: metrics, account: ProviderAccount(service: .xai, scope: .providerWide))

        XCTAssertEqual(limits.map(\.title), ["Monthly"])
    }

    func testCursorOnDemandWindowIsTitledOnDemand() {
        let metrics = UsageMetrics(
            service: .xai,
            weeklyLimit: UsageLimit(used: 64, total: 100, resetTime: nil, periodKind: .monthly),
            codeReviewLimit: UsageLimit(used: 12, total: 40, resetTime: nil),
            additionalLimits: [
                legacyPool(4, label: ServiceType.legacyCursorModelsLabel),
                legacyPool(64, label: ServiceType.legacyOtherModelsLabel)
            ]
        )
        let limits = ProviderSnapshotBuilder.limits(for: metrics, account: ProviderAccount(service: .xai, scope: .providerWide))

        XCTAssertEqual(limits.map(\.title), ["Monthly", "On-demand", "Cursor Models", "Other Models"])
    }

    // Cursor spends the included pool before it touches credits, so the weekly
    // gauge says so, but only while there are credits for that to matter.
    func testCursorWeeklyRowExplainsIncludedUsageComesBeforeCredits() {
        let metrics = UsageMetrics(
            service: .xai,
            weeklyLimit: UsageLimit(used: 64, total: 100, resetTime: nil),
            codeReviewLimit: UsageLimit(used: 12, total: 40, resetTime: nil)
        )
        let limits = ProviderSnapshotBuilder.limits(for: metrics, account: ProviderAccount(service: .xai, scope: .providerWide))

        XCTAssertEqual(limits.first { $0.id == "weekly" }?.footnote, .includedBeforeCredits)
        XCTAssertEqual(
            limits.first { $0.id == "weekly" }?.localizedFootnote,
            "Included usage is spent before credits."
        )
        XCTAssertNil(limits.first { $0.id == "codeReview" }?.footnote)
    }

    func testCursorWeeklyRowHasNoNoteWithoutCredits() {
        let metrics = UsageMetrics(
            service: .xai,
            sessionLimit: UsageLimit(used: 4, total: 100, resetTime: nil),
            weeklyLimit: UsageLimit(used: 64, total: 100, resetTime: nil)
        )
        let limits = ProviderSnapshotBuilder.limits(for: metrics, account: ProviderAccount(service: .xai, scope: .providerWide))

        XCTAssertTrue(limits.allSatisfy { $0.footnote == nil })
    }

    func testCursorSessionRowNeverCarriesTheCreditsNote() {
        let metrics = UsageMetrics(
            service: .xai,
            sessionLimit: UsageLimit(used: 4, total: 100, resetTime: nil),
            weeklyLimit: UsageLimit(used: 64, total: 100, resetTime: nil),
            codeReviewLimit: UsageLimit(used: 12, total: 40, resetTime: nil)
        )
        let limits = ProviderSnapshotBuilder.limits(for: metrics, account: ProviderAccount(service: .xai, scope: .providerWide))

        XCTAssertNil(limits.first { $0.id == "session" }?.footnote)
        XCTAssertEqual(limits.first { $0.id == "weekly" }?.footnote, .includedBeforeCredits)
    }

    func testOtherProvidersNeverGetThexAICreditsNote() {
        let metrics = UsageMetrics(
            service: .claudeCode,
            weeklyLimit: UsageLimit(used: 64, total: 100, resetTime: nil),
            codeReviewLimit: UsageLimit(used: 12, total: 40, resetTime: nil)
        )
        let limits = ProviderSnapshotBuilder.limits(for: metrics, account: ProviderAccount(service: .claudeCode, scope: .providerWide))

        XCTAssertTrue(limits.allSatisfy { $0.footnote == nil })
    }

    // Cursor sometimes omits the pool reset; the row must not invent one.
    func testCursorWeeklyRowWithoutResetShowsNoReset() {
        let metrics = UsageMetrics(
            service: .xai,
            weeklyLimit: UsageLimit(used: 64, total: 100, resetTime: nil),
            codeReviewLimit: UsageLimit(used: 12, total: 40, resetTime: nil)
        )
        let weekly = ProviderSnapshotBuilder.limits(for: metrics, account: ProviderAccount(service: .xai, scope: .providerWide))
            .first { $0.id == "weekly" }

        XCTAssertNotNil(weekly)
        XCTAssertFalse(weekly.map { LimitRow.RowContent(limit: $0).showsReset } ?? true)
    }

    func testCursorSinglePoolExhaustionDoesNotCollapseTheCard() {
        let snapshot = ProviderSnapshotBuilder.snapshot(
            title: "xAI",
            service: .xai,
            metrics: legacyPoolMetrics(autoUsed: 4, apiUsed: 100),
            emptyDetail: ""
        )

        // Spillover: the header follows the pool that still has room, not the
        // one that ran dry — the account is only "Out" when both are gone.
        XCTAssertEqual(snapshot.primaryLimit?.kind, .weekly)
        XCTAssertEqual(snapshot.band, .healthy)
        XCTAssertFalse(snapshot.hasExhaustedLimit)
        XCTAssertFalse(snapshot.hasExhaustedWeeklyLimit)
        XCTAssertTrue(snapshot.blockingLimits.isEmpty)
        XCTAssertEqual(snapshot.detailLimits.map(\.kind), [.weekly, .additional, .additional])
    }

    func testCursorOtherModelsExhaustedStillReadsCursorModelsHeadroom() {
        let snapshot = ProviderSnapshotBuilder.snapshot(
            title: "xAI",
            service: .xai,
            metrics: legacyPoolMetrics(autoUsed: 27, apiUsed: 100),
            emptyDetail: ""
        )

        XCTAssertEqual(snapshot.primaryLimit?.kind, .weekly)
        XCTAssertEqual(snapshot.primaryLimit?.percentLeft, 73)
        XCTAssertEqual(snapshot.band, .healthy)
        XCTAssertFalse(snapshot.hasExhaustedLimit)
    }

    func testCursorSpilloverBandTracksTheRoomiestPool() {
        let snapshot = ProviderSnapshotBuilder.snapshot(
            title: "xAI",
            service: .xai,
            metrics: legacyPoolMetrics(autoUsed: 100, apiUsed: 92),
            emptyDetail: ""
        )

        XCTAssertEqual(snapshot.primaryLimit?.kind, .weekly)
        XCTAssertEqual(snapshot.band, .critical)
        XCTAssertFalse(snapshot.hasExhaustedLimit)
    }

    func testCursorLegacySinglePoolStillUsesTightestWindow() {
        let snapshot = ProviderSnapshotBuilder.snapshot(
            title: "Cursor",
            service: .xai,
            metrics: makeMetrics(service: .xai, weekly: 100),
            emptyDetail: ""
        )

        XCTAssertEqual(snapshot.band, .exhausted)
        XCTAssertTrue(snapshot.hasExhaustedLimit)
    }

    func testCursorLegacyTwoWindowsKeepTheTightestWindowRule() {
        // Legacy Cursor payloads map an on-demand session limit plus a
        // request-count monthly quota — two provider-blocking windows that do
        // not share a budget, so neither spills into the other. Only the
        // percent-of-100 included pools do.
        let metrics = UsageMetrics(
            service: .xai,
            sessionLimit: UsageLimit(used: 5, total: 50, resetTime: nil),
            weeklyLimit: UsageLimit(used: 500, total: 500, resetTime: nil),
            codeReviewLimit: nil
        )
        let snapshot = ProviderSnapshotBuilder.snapshot(
            title: "Cursor",
            service: .xai,
            metrics: metrics,
            emptyDetail: ""
        )

        XCTAssertEqual(snapshot.primaryLimit?.kind, .weekly)
        XCTAssertEqual(snapshot.band, .exhausted)
        XCTAssertTrue(snapshot.hasExhaustedLimit)
        XCTAssertEqual(snapshot.blockingLimits.map(\.kind), [.weekly])
    }

    func testCursorBothPoolsExhaustedBlocksTheProvider() {
        let snapshot = ProviderSnapshotBuilder.snapshot(
            title: "xAI",
            service: .xai,
            metrics: legacyPoolMetrics(autoUsed: 100, apiUsed: 100),
            emptyDetail: ""
        )

        XCTAssertEqual(snapshot.band, .exhausted)
        XCTAssertTrue(snapshot.hasExhaustedLimit)
        XCTAssertTrue(snapshot.hasExhaustedWeeklyLimit)
        XCTAssertEqual(snapshot.blockingLimits.map(\.kind), [.weekly])
    }

    func testGrokMonthlyWeeklySlotIsTitledMonthlyNeverWeekly() {
        let metrics = UsageMetrics(
            service: .xai,
            weeklyLimit: UsageLimit(used: 41, total: 100, resetTime: nil, periodKind: .monthly)
        )
        let limits = ProviderSnapshotBuilder.limits(for: metrics, account: ProviderAccount(service: .xai, scope: .providerWide))
        let weekly = try? XCTUnwrap(limits.first { $0.id == "weekly" })

        XCTAssertEqual(weekly?.quotaTitleKey, .monthly)
        XCTAssertEqual(weekly?.title, "Monthly")
        XCTAssertEqual(weekly?.localizedTitle, "Monthly")
        XCTAssertFalse(weekly?.title.contains("Weekly") == true)
    }

    func testAdditionalLimitsBecomeExtraSnapshotRows() {
        let metrics = UsageMetrics(
            service: .xai,
            sessionLimit: UsageLimit(used: 10, total: 100, resetTime: nil, periodKind: .session),
            weeklyLimit: UsageLimit(used: 20, total: 100, resetTime: nil, periodKind: .weekly),
            additionalLimits: [
                UsageLimit(used: 30, total: 100, resetTime: nil, periodKind: .daily),
                UsageLimit(used: 40, total: 100, resetTime: nil, periodKind: .billing),
                UsageLimit(used: 50, total: 100, resetTime: nil, periodKind: .unknown)
            ]
        )
        let limits = ProviderSnapshotBuilder.limits(for: metrics, account: ProviderAccount(service: .xai, scope: .providerWide))

        XCTAssertEqual(limits.map(\.id), ["session", "weekly", "additional-0", "additional-1", "additional-2"])
        XCTAssertEqual(limits.map(\.quotaTitleKey), [.session, .weekly, .daily, .billingCycle, .quota])
        XCTAssertEqual(limits.map(\.title), ["Session", "Weekly", "Daily", "Billing cycle", "Quota"])
        XCTAssertEqual(limits.last?.localizedTitle, "Quota")
    }
}
