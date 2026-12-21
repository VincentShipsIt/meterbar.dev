import XCTest
@testable import MeterBar
import MeterBarShared

/// The single merged xAI card and credit remainder meters.
final class ProviderSnapshotXAICardTests: ProviderSnapshotTestCase {
    // MARK: - Merged xAI card

    /// A legacy Cursor account's monthly pools stay inside the one xAI card as
    /// extra rows; there is no separate sub-pool card.
    func testXAIWithLegacyCursorPoolsProducesOneSnapshot() {
        let metrics = UsageMetrics(
            service: .xai,
            weeklyLimit: UsageLimit(used: 20, total: ServiceType.xaiPercentPoolTotal, resetTime: nil, periodKind: .monthly),
            additionalLimits: [
                UsageLimit(used: 30, total: ServiceType.xaiPercentPoolTotal, resetTime: nil, label: ServiceType.legacyCursorModelsLabel),
                UsageLimit(used: 40, total: ServiceType.xaiPercentPoolTotal, resetTime: nil, label: ServiceType.legacyOtherModelsLabel)
            ]
        )
        let snapshots = ProviderSnapshotBuilder.snapshots(makeInput(
            metrics: [.xai: metrics],
            enabledServices: [.xai]
        ))

        XCTAssertEqual(snapshots.count, 1)
        XCTAssertEqual(snapshots.first?.title, "xAI")
        XCTAssertEqual(snapshots.first?.service, .xai)
        XCTAssertEqual(snapshots.first?.logoKind, .xai)
        XCTAssertEqual(snapshots.first?.limits.map(\.quotaTitleKey), [.monthly, .cursorModels, .otherModels])
    }

    func testXAISnapshotStaysSingularWithoutLegacyPools() {
        let snapshots = ProviderSnapshotBuilder.snapshots(makeInput(
            metrics: [.xai: makeMetrics(service: .xai, session: 10, weekly: 20)],
            enabledServices: [.xai]
        ))

        XCTAssertEqual(snapshots.count, 1)
        XCTAssertEqual(snapshots.first?.title, "xAI")
    }

    func testCreditRemainderBecomesThePrimaryMeterAndHidesTheInventedPercent() throws {
        let metrics = UsageMetrics(
            service: .codexCli,
            weeklyLimit: UsageLimit(used: 100, total: 100, resetTime: nil),
            extraUsage: ExtraUsageStatus(state: .on, detail: "$61,586.14 in credits"),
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
        let snapshot = ProviderSnapshotBuilder.snapshot(
            title: "shipshitdev",
            service: .codexCli,
            metrics: metrics,
            emptyDetail: ""
        )

        XCTAssertEqual(snapshot.primaryLimit?.id, "credits")
        XCTAssertEqual(snapshot.primaryLimit?.usageLimit.reading, .remainder)
        XCTAssertEqual(snapshot.limits.map(\.title), ["Credits"])
        XCTAssertEqual(
            ProviderCardPresentation.statusText(for: snapshot),
            "61,586.14 left"
        )
        XCTAssertNotEqual(snapshot.band, .exhausted)

        let creditLimit = try XCTUnwrap(snapshot.limits.first { $0.id == "credits" })
        XCTAssertEqual(creditLimit.valueStyle, .quota)
        let row = LimitRow.RowContent(limit: creditLimit)
        XCTAssertFalse(row.showsUsageBar)
        XCTAssertEqual(row.trailingText, "61,586.14 left")
        XCTAssertEqual(creditLimit.accessibilityValue, "61,586.14 left")
    }

    /// OpenRouter reports a zero-credit account as a remainder. The balance is
    /// money, so every surface that names it — the row, the card status and
    /// both VoiceOver paths — must say `$0.00`, never a unit-less `0`.
    func testOpenRouterZeroBalanceRemainderReadsAsDollarsEverywhere() throws {
        let metrics = UsageMetrics(
            service: .openRouter,
            weeklyLimit: UsageLimit(used: 0, total: 0, resetTime: nil, reading: .remainder)
        )
        let snapshot = ProviderSnapshotBuilder.snapshot(
            title: "OpenRouter",
            service: .openRouter,
            metrics: metrics,
            emptyDetail: ""
        )

        let credit = try XCTUnwrap(snapshot.limits.first { $0.kind == .weekly })
        XCTAssertEqual(credit.valueStyle, .currency)
        XCTAssertEqual(credit.formattedRemainder, "$0.00")
        XCTAssertEqual(LimitRow.RowContent(limit: credit).trailingText, "$0.00 left")
        XCTAssertEqual(credit.accessibilityValue, "$0.00 left")
        XCTAssertEqual(credit.localizedAccessibilityValue, "$0.00 left")
        XCTAssertEqual(ProviderCardPresentation.statusText(for: snapshot), "$0.00 left")
    }

    /// Spending past a zero-credit total must not render a negative balance.
    func testOpenRouterOverspentRemainderClampsToZeroDollars() throws {
        let limit = SnapshotLimit(
            id: "weekly",
            kind: .weekly,
            title: "Credits",
            usageLimit: UsageLimit(used: 3.5, total: 0, resetTime: nil, reading: .remainder),
            valueStyle: .currency
        )

        XCTAssertEqual(limit.formattedRemainder, "$0.00")
        XCTAssertEqual(LimitRow.RowContent(limit: limit).trailingText, "$0.00 left")
        XCTAssertEqual(limit.accessibilityValue, "$0.00 left")
    }

    /// A Claude Platform balance without a readable grant is also a dollar
    /// remainder, and keeps cent precision.
    func testClaudePlatformBalanceRemainderKeepsCents() throws {
        let metrics = UsageMetrics(
            service: .claudePlatform,
            weeklyLimit: UsageLimit(used: 0, total: 1_234.5, resetTime: nil, reading: .remainder)
        )
        let snapshot = ProviderSnapshotBuilder.snapshot(
            title: "Claude Platform",
            service: .claudePlatform,
            metrics: metrics,
            emptyDetail: ""
        )

        let balance = try XCTUnwrap(snapshot.limits.first { $0.kind == .weekly })
        XCTAssertEqual(balance.valueStyle, .currency)
        XCTAssertEqual(LimitRow.RowContent(limit: balance).trailingText, "$1,234.50 left")
        XCTAssertEqual(balance.accessibilityValue, "$1,234.50 left")
        XCTAssertEqual(balance.localizedAccessibilityValue, "$1,234.50 left")
        XCTAssertEqual(ProviderCardPresentation.statusText(for: snapshot), "$1,234.50 left")
    }

    /// Quota-styled credit counts (Codex) are not money and keep their
    /// grouped credit formatting with no currency symbol.
    func testQuotaStyledRemainderKeepsCreditFormatting() {
        let limit = SnapshotLimit(
            id: "credits",
            kind: .additional,
            title: "Credits",
            usageLimit: UsageLimit(used: 0, total: 61_586.14, resetTime: nil, reading: .remainder)
        )

        XCTAssertEqual(limit.valueStyle, .quota)
        XCTAssertEqual(limit.formattedRemainder, "61,586.14")
        XCTAssertEqual(LimitRow.RowContent(limit: limit).trailingText, "61,586.14 left")
        XCTAssertEqual(limit.accessibilityValue, "61,586.14 left")
        XCTAssertEqual(limit.localizedAccessibilityValue, "61,586.14 left")
    }

    func testCreditAllowanceUsesARemainingBarAndWeeklyQuotaStaysPrimary() throws {
        let allowance = ProviderSnapshotBuilder.snapshot(
            title: "Codex",
            service: .codexCli,
            metrics: UsageMetrics(
                service: .codexCli,
                weeklyLimit: UsageLimit(used: 100, total: 100, resetTime: nil),
                additionalLimits: [
                    UsageLimit(used: 60, total: 100, resetTime: nil, label: "Credits", reading: .allowance)
                ]
            ),
            emptyDetail: ""
        )
        XCTAssertEqual(allowance.limits.map(\.title), ["Credits"])
        XCTAssertEqual(allowance.primaryLimit?.usageLimit.reading, .allowance)
        XCTAssertEqual(allowance.primaryLimit?.percentLeft, 40)
        XCTAssertEqual(ProviderCardPresentation.statusText(for: allowance), "40 left")
        let allowanceLimit = try XCTUnwrap(
            allowance.limits.first { $0.usageLimit.reading == .allowance }
        )
        let allowanceRow = LimitRow.RowContent(limit: allowanceLimit)
        XCTAssertTrue(allowanceRow.showsUsageBar)
        XCTAssertEqual(allowanceRow.trailingText, "40 left")

        let spentAllowance = LimitRow.RowContent(limit: SnapshotLimit(
            id: "credits",
            kind: .additional,
            quotaTitleKey: .model(label: "Credits"),
            usageLimit: UsageLimit(used: 100, total: 100, resetTime: nil, label: "Credits", reading: .allowance)
        ))
        XCTAssertTrue(spentAllowance.showsUsageBar)
        XCTAssertEqual(spentAllowance.trailingText, "0 left")

        let stillOnSubscription = ProviderSnapshotBuilder.snapshot(
            title: "Codex",
            service: .codexCli,
            metrics: UsageMetrics(
                service: .codexCli,
                weeklyLimit: UsageLimit(used: 36, total: 100, resetTime: nil)
            ),
            emptyDetail: ""
        )
        XCTAssertEqual(stillOnSubscription.primaryLimit?.title, "Weekly")
        XCTAssertEqual(stillOnSubscription.primaryLimit?.percentLeft, 64)
    }

    /// The dashboard Costs panel's per-provider selection: the merged xAI card
    /// is the only xAI snapshot, exhausted or not.
    func testAccountSnapshotSelectionReturnsTheXAICard() {
        let snapshots = ProviderSnapshotBuilder.snapshots(makeInput(
            metrics: [.xai: makeMetrics(service: .xai, session: 100)],
            enabledServices: [.xai]
        ))
        XCTAssertTrue(snapshots.first?.hasExhaustedLimit == true, "fixture should be exhausted")

        XCTAssertEqual(snapshots.accountSnapshot(for: .xai)?.title, "xAI")
    }

    func testAccountCardCountIsOneForXAI() {
        let snapshots = ProviderSnapshotBuilder.snapshots(makeInput(
            metrics: [.xai: makeMetrics(service: .xai, session: 10, weekly: 20)],
            enabledServices: [.xai]
        ))

        XCTAssertEqual(snapshots.accountCardCount(for: .xai), 1)
    }
}
