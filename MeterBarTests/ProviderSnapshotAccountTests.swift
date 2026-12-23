import XCTest
@testable import MeterBar
import MeterBarShared

/// Per-account snapshots and status item pin options.
final class ProviderSnapshotAccountTests: ProviderSnapshotTestCase {
    // MARK: - Claude accounts

    func testSingleDefaultClaudeAccountIsTitledClaude() {
        let accountMetrics = [ClaudeCodeAccount.defaultID: makeMetrics(service: .claudeCode, weekly: 40)]
        let snapshots = ProviderSnapshotBuilder.snapshots(makeInput(
            claudeAccountMetrics: accountMetrics,
            enabledServices: [.claudeCode]
        ))

        XCTAssertEqual(snapshots.map(\.title), ["Claude"])
    }

    func testRenamedSoleDefaultAccountsUseConfiguredNames() {
        let codex = CodexAccount(
            id: CodexAccount.defaultID,
            name: "Codex Work",
            homeDirectory: nil
        )
        let claude = ClaudeCodeAccount(
            id: ClaudeCodeAccount.defaultID,
            name: "Claude Personal",
            configDirectory: nil
        )
        let grok = GrokAccount(
            id: GrokAccount.defaultID,
            name: "Grok Studio",
            homeDirectory: nil
        )

        let snapshots = ProviderSnapshotBuilder.snapshots(makeInput(
            codexAccounts: [codex],
            grokAccounts: [grok],
            claudeAccounts: [claude],
            enabledServices: [.codexCli, .claudeCode, .xai]
        ))

        XCTAssertEqual(snapshots.map(\.title), ["Claude Personal", "Codex Work", "Grok Studio"])
    }

    func testMultipleClaudeAccountsUseAccountNames() {
        let work = ClaudeCodeAccount(id: UUID(), name: "Work", configDirectory: "/tmp/work")
        let accounts = [ClaudeCodeAccount.defaultAccount, work]
        let accountMetrics = [
            ClaudeCodeAccount.defaultID: makeMetrics(service: .claudeCode, weekly: 40),
            work.id: makeMetrics(service: .claudeCode, weekly: 60)
        ]

        let snapshots = ProviderSnapshotBuilder.snapshots(makeInput(
            claudeAccounts: accounts,
            claudeAccountMetrics: accountMetrics,
            enabledServices: [.claudeCode]
        ))

        XCTAssertEqual(snapshots.map(\.title), [ClaudeCodeAccount.defaultAccount.name, "Work"])
        // Two accounts sharing a name must still produce distinct card ids.
        XCTAssertEqual(Set(snapshots.map(\.id)).count, snapshots.count)
    }

    func testDisabledClaudeAccountsAreExcludedEvenWithCachedMetrics() {
        let disabled = ClaudeCodeAccount(
            id: UUID(),
            name: "Disabled",
            configDirectory: "/tmp/disabled",
            isEnabled: false
        )
        let enabled = ClaudeCodeAccount(id: UUID(), name: "Enabled", configDirectory: "/tmp/enabled")
        let accountMetrics = [
            disabled.id: makeMetrics(service: .claudeCode, weekly: 80),
            enabled.id: makeMetrics(service: .claudeCode, weekly: 20)
        ]

        let snapshots = ProviderSnapshotBuilder.snapshots(makeInput(
            claudeAccounts: [disabled, enabled],
            claudeAccountMetrics: accountMetrics,
            enabledServices: [.claudeCode]
        ))

        XCTAssertEqual(snapshots.map(\.title), ["Enabled"])
        XCTAssertEqual(snapshots.first?.limits.first?.usageLimit.used, 20)
    }

    func testClaudeProviderHasNoSnapshotWhenAllAccountsAreDisabled() {
        let disabledDefault = ClaudeCodeAccount(
            id: ClaudeCodeAccount.defaultID,
            name: ClaudeCodeAccount.defaultName,
            configDirectory: nil,
            isEnabled: false
        )

        let snapshots = ProviderSnapshotBuilder.snapshots(makeInput(
            metrics: [.claudeCode: makeMetrics(service: .claudeCode, weekly: 90)],
            claudeAccounts: [disabledDefault],
            enabledServices: [.claudeCode]
        ))

        XCTAssertTrue(snapshots.isEmpty)
    }

    func testMultipleCodexAccountsUseIndependentMetricsAndAccountNames() {
        let work = CodexAccount(id: UUID(), name: "Work", homeDirectory: "/tmp/codex-work")
        let snapshots = ProviderSnapshotBuilder.snapshots(ProviderSnapshotBuilder.Input(
            metrics: [:],
            codexAccounts: [.defaultAccount, work],
            codexAccountMetrics: [
                CodexAccount.defaultID: makeMetrics(service: .codexCli, weekly: 25),
                work.id: makeMetrics(service: .codexCli, weekly: 75)
            ],
            claudeAccounts: [.defaultAccount],
            claudeAccountMetrics: [:],
            enabledServices: [.codexCli]
        ))

        XCTAssertEqual(snapshots.map(\.title), [CodexAccount.defaultName, "Work"])
        XCTAssertEqual(snapshots.map(\.accountID), [CodexAccount.defaultID, work.id])
        XCTAssertEqual(snapshots.map { $0.primaryLimit?.usedPercent }, [25, 75])
        XCTAssertEqual(Set(snapshots.map(\.id)).count, 2)
    }

    func testDisabledCodexAccountsAreExcludedEvenWithCachedMetrics() {
        let disabled = CodexAccount(
            id: UUID(),
            name: "Disabled",
            homeDirectory: "/tmp/codex-disabled",
            isEnabled: false
        )
        let enabled = CodexAccount(id: UUID(), name: "Enabled", homeDirectory: "/tmp/codex-enabled")
        let snapshots = ProviderSnapshotBuilder.snapshots(makeInput(
            codexAccounts: [disabled, enabled],
            codexAccountMetrics: [
                disabled.id: makeMetrics(service: .codexCli, weekly: 80),
                enabled.id: makeMetrics(service: .codexCli, weekly: 20)
            ],
            enabledServices: [.codexCli]
        ))

        XCTAssertEqual(snapshots.map(\.title), ["Enabled"])
        XCTAssertEqual(snapshots.first?.limits.first?.usageLimit.used, 20)
    }

    func testDefaultCodexAccountDoesNotBorrowAnotherEnabledAccountsMetrics() {
        let work = CodexAccount(id: UUID(), name: "Work", homeDirectory: "/tmp/codex-work")
        let workMetrics = makeMetrics(service: .codexCli, weekly: 75)
        let snapshots = ProviderSnapshotBuilder.snapshots(makeInput(
            metrics: [.codexCli: workMetrics],
            codexAccounts: [.defaultAccount, work],
            codexAccountMetrics: [work.id: workMetrics],
            enabledServices: [.codexCli]
        ))

        XCTAssertEqual(snapshots.map(\.title), [CodexAccount.defaultName, "Work"])
        XCTAssertFalse(snapshots[0].hasMetrics)
        XCTAssertEqual(snapshots[1].primaryLimit?.usedPercent, 75)
    }

    func testSoleDefaultCodexAccountDoesNotBorrowAggregateWhileAnotherAccountCacheExists() {
        let work = CodexAccount(id: UUID(), name: "Work", homeDirectory: "/tmp/codex-work")
        let workMetrics = makeMetrics(service: .codexCli, weekly: 75)
        let snapshots = ProviderSnapshotBuilder.snapshots(makeInput(
            metrics: [.codexCli: workMetrics],
            codexAccounts: [.defaultAccount],
            codexAccountMetrics: [work.id: workMetrics],
            enabledServices: [.codexCli]
        ))

        XCTAssertEqual(snapshots.map(\.title), ["Codex"])
        XCTAssertFalse(snapshots[0].hasMetrics)
    }

    func testCodexProviderHasNoSnapshotWhenAllAccountsAreDisabled() {
        let disabledDefault = CodexAccount(
            id: CodexAccount.defaultID,
            name: CodexAccount.defaultName,
            homeDirectory: nil,
            isEnabled: false
        )
        let snapshots = ProviderSnapshotBuilder.snapshots(makeInput(
            metrics: [.codexCli: makeMetrics(service: .codexCli, weekly: 90)],
            codexAccounts: [disabledDefault],
            enabledServices: [.codexCli]
        ))

        XCTAssertTrue(snapshots.isEmpty)
    }

    func testMultipleGrokAccountsUseIndependentMetricsAndAccountNames() {
        let work = GrokAccount(id: UUID(), name: "Work", homeDirectory: "/tmp/grok-work")
        let snapshots = ProviderSnapshotBuilder.snapshots(makeInput(
            grokAccounts: [.defaultAccount, work],
            grokAccountMetrics: [
                GrokAccount.defaultID: makeMetrics(service: .xai, weekly: 14),
                work.id: makeMetrics(service: .xai, weekly: 79)
            ],
            enabledServices: [.xai]
        ))

        XCTAssertEqual(snapshots.map(\.title), [GrokAccount.defaultName, "Work"])
        XCTAssertEqual(snapshots.map(\.accountID), [GrokAccount.defaultID, work.id])
        XCTAssertEqual(snapshots[0].primaryLimit?.usedPercent ?? 0, 14, accuracy: 0.001)
        XCTAssertEqual(snapshots[1].primaryLimit?.usedPercent ?? 0, 79, accuracy: 0.001)
        XCTAssertEqual(Set(snapshots.map(\.id)).count, 2)
    }

    func testStatusItemPinOptionsUseStableProviderAccountWindowKeys() {
        let work = CodexAccount(id: UUID(), name: "Work", homeDirectory: "/tmp/codex-work")
        let snapshots = ProviderSnapshotBuilder.snapshots(ProviderSnapshotBuilder.Input(
            metrics: [:],
            codexAccounts: [work],
            codexAccountMetrics: [
                work.id: makeMetrics(service: .codexCli, session: 25, weekly: 75)
            ],
            claudeAccounts: [.defaultAccount],
            claudeAccountMetrics: [:],
            enabledServices: [.codexCli]
        ))

        XCTAssertEqual(
            snapshots.statusItemPinOptions,
            [
                StatusItemPinOption(
                    id: StatusItemPinKey.make(service: .codexCli, accountID: work.id, windowID: "session"),
                    title: "Work · Session"
                ),
                StatusItemPinOption(
                    id: StatusItemPinKey.make(service: .codexCli, accountID: work.id, windowID: "weekly"),
                    title: "Work · Weekly"
                )
            ]
        )
    }
}
