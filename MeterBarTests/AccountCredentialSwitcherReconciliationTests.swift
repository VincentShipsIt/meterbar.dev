import Foundation
import XCTest
@testable import MeterBar

/// Reconciling the logical account mapping with accounts added, edited or removed.
final class AccountCredentialSwitcherReconciliationTests: AccountCredentialSwitcherTestCase {
    @MainActor
    func testAuthoritativeStateSafelyReconcilesFallbackAdditionAndRemoval() async throws {
        let suite = "AccountCredentialSwitcherTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let accounts = CodexAccountStore(userDefaults: defaults)
        accounts.addAccount(name: "Fallback", homeDirectory: "/provider/fallback")
        let fallbackID = try XCTUnwrap(accounts.customAccounts.first?.id)
        let fileOperator = TestCredentialFileOperator()
        fileOperator.seed(CodexHomeDirectory.authFilePath(), identity: .a)
        fileOperator.seed("/provider/fallback/auth.json", identity: .b)
        let completedStateStore = TestCredentialCompletedStateStore()
        let switcher = LiveAccountCredentialSwitcher(
            claudeAccounts: ClaudeCodeAccountStore(userDefaults: defaults),
            codexAccounts: accounts,
            failoverSettings: AccountFailoverSettingsStore(userDefaults: defaults),
            fileOperator: fileOperator,
            journal: TestCredentialExchangeJournal(),
            completedStateStore: completedStateStore,
            transactionLock: TestCredentialExchangeProcessLock()
        )
        let switchEvent = event(provider: .codexCli, from: CodexAccount.defaultID, to: fallbackID)
        try await switcher.switchCredentials(for: switchEvent)
        try switcher.completeNotification(eventID: switchEvent.id)

        accounts.addAccount(name: "New fallback", homeDirectory: "/provider/new")
        let addedID = try XCTUnwrap(accounts.customAccounts.first(where: { $0.id != fallbackID })?.id)
        fileOperator.seed("/provider/new/auth.json", identity: .c)
        XCTAssertTrue(switcher.eligibility(for: .codexCli).isEligible)
        let addedState = try XCTUnwrap(completedStateStore.state?.state(for: .codexCli))
        XCTAssertEqual(addedState.generation, 2)
        XCTAssertEqual(Set(addedState.accounts.map(\.accountID)), Set(accounts.enabledAccounts.map(\.id)))

        XCTAssertEqual(accounts.removeAccount(id: addedID), .updated)
        XCTAssertTrue(switcher.eligibility(for: .codexCli).isEligible)
        let removedState = try XCTUnwrap(completedStateStore.state?.state(for: .codexCli))
        XCTAssertEqual(removedState.generation, 3)
        XCTAssertEqual(Set(removedState.accounts.map(\.accountID)), Set(accounts.enabledAccounts.map(\.id)))
        XCTAssertTrue(removedState.pathOwnership.contains { $0.accountID == addedID })
        XCTAssertEqual(fileOperator.exchangeCount, 1)
    }

    @MainActor
    func testSameAccountPathCredentialRewriteRemainsEligibleAndCanSwitch() async throws {
        let suite = "AccountCredentialSwitcherTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let accounts = CodexAccountStore(userDefaults: defaults)
        accounts.addAccount(name: "Fallback", homeDirectory: "/provider/fallback")
        let fallbackID = try XCTUnwrap(accounts.customAccounts.first?.id)
        let fileOperator = TestCredentialFileOperator()
        fileOperator.seed(CodexHomeDirectory.authFilePath(), identity: .a)
        fileOperator.seed("/provider/fallback/auth.json", identity: .b)
        let completedStateStore = TestCredentialCompletedStateStore()
        let switcher = LiveAccountCredentialSwitcher(
            claudeAccounts: ClaudeCodeAccountStore(userDefaults: defaults),
            codexAccounts: accounts,
            failoverSettings: AccountFailoverSettingsStore(userDefaults: defaults),
            fileOperator: fileOperator,
            journal: TestCredentialExchangeJournal(),
            completedStateStore: completedStateStore,
            transactionLock: TestCredentialExchangeProcessLock()
        )
        let fallbackEvent = event(provider: .codexCli, from: CodexAccount.defaultID, to: fallbackID)
        try await switcher.switchCredentials(for: fallbackEvent)
        try switcher.completeNotification(eventID: fallbackEvent.id)

        fileOperator.seed(CodexHomeDirectory.authFilePath(), identity: .c)
        XCTAssertTrue(switcher.eligibility(for: .codexCli).isEligible)
        XCTAssertEqual(completedStateStore.state?.state(for: .codexCli)?.generation, 2)

        let switchBackEvent = event(provider: .codexCli, from: fallbackID, to: CodexAccount.defaultID)
        try await switcher.switchCredentials(for: switchBackEvent)
        try switcher.completeNotification(eventID: switchBackEvent.id)
        XCTAssertEqual(fileOperator.exchangeCount, 2)
    }

    @MainActor
    func testRewrittenThenRemovedFallbackPathCannotBeReassignedToNewAccountID() async throws {
        let suite = "AccountCredentialSwitcherTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let accounts = CodexAccountStore(userDefaults: defaults)
        accounts.addAccount(name: "Live fallback", homeDirectory: "/provider/live")
        accounts.addAccount(name: "Removable fallback", homeDirectory: "/provider/removable")
        let liveID = try XCTUnwrap(
            accounts.customAccounts.first(where: { $0.homeDirectory == "/provider/live" })?.id
        )
        let removedID = try XCTUnwrap(
            accounts.customAccounts.first(where: { $0.homeDirectory == "/provider/removable" })?.id
        )
        let fileOperator = TestCredentialFileOperator()
        fileOperator.seed(CodexHomeDirectory.authFilePath(), identity: .a)
        fileOperator.seed("/provider/live/auth.json", identity: .b)
        fileOperator.seed("/provider/removable/auth.json", identity: .c)
        let completedStateStore = TestCredentialCompletedStateStore()
        let switcher = LiveAccountCredentialSwitcher(
            claudeAccounts: ClaudeCodeAccountStore(userDefaults: defaults),
            codexAccounts: accounts,
            failoverSettings: AccountFailoverSettingsStore(userDefaults: defaults),
            fileOperator: fileOperator,
            journal: TestCredentialExchangeJournal(),
            completedStateStore: completedStateStore,
            transactionLock: TestCredentialExchangeProcessLock()
        )
        let firstEvent = event(provider: .codexCli, from: CodexAccount.defaultID, to: liveID)
        try await switcher.switchCredentials(for: firstEvent)
        try switcher.completeNotification(eventID: firstEvent.id)

        fileOperator.seed("/provider/removable/auth.json", identity: .d)
        XCTAssertTrue(switcher.eligibility(for: .codexCli).isEligible)
        XCTAssertEqual(accounts.removeAccount(id: removedID), .updated)
        XCTAssertTrue(switcher.eligibility(for: .codexCli).isEligible)
        XCTAssertEqual(
            completedStateStore.state?.state(for: .codexCli)?.pathOwnership.contains {
                $0.accountID == removedID
            },
            true
        )
        accounts.addAccount(name: "Replacement UUID", homeDirectory: "/provider/removable")
        let replacementID = try XCTUnwrap(
            accounts.customAccounts.first(where: { $0.homeDirectory == "/provider/removable" })?.id
        )
        XCTAssertNotEqual(replacementID, removedID)

        XCTAssertFalse(switcher.eligibility(for: .codexCli).isEligible)
        do {
            try await switcher.switchCredentials(
                for: event(provider: .codexCli, from: liveID, to: replacementID)
            )
            XCTFail("Expected the removed provider-file binding to remain owned by its original account ID")
        } catch {
            XCTAssertEqual(error as? CredentialExchangeError, .authoritativeStateMismatch)
        }
        XCTAssertEqual(fileOperator.exchangeCount, 1)
    }

    @MainActor
    func testPendingNotificationDefersSafeAccountSetReconciliationUntilAck() async throws {
        let suite = "AccountCredentialSwitcherTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let accounts = CodexAccountStore(userDefaults: defaults)
        accounts.addAccount(name: "Fallback", homeDirectory: "/provider/fallback")
        let fallbackID = try XCTUnwrap(accounts.customAccounts.first?.id)
        let fileOperator = TestCredentialFileOperator()
        fileOperator.seed(CodexHomeDirectory.authFilePath(), identity: .a)
        fileOperator.seed("/provider/fallback/auth.json", identity: .b)
        let journal = TestCredentialExchangeJournal()
        let completedStateStore = TestCredentialCompletedStateStore()
        let switcher = LiveAccountCredentialSwitcher(
            claudeAccounts: ClaudeCodeAccountStore(userDefaults: defaults),
            codexAccounts: accounts,
            failoverSettings: AccountFailoverSettingsStore(userDefaults: defaults),
            fileOperator: fileOperator,
            journal: journal,
            completedStateStore: completedStateStore,
            transactionLock: TestCredentialExchangeProcessLock()
        )
        let switchEvent = event(provider: .codexCli, from: CodexAccount.defaultID, to: fallbackID)
        try await switcher.switchCredentials(for: switchEvent)

        accounts.addAccount(name: "New fallback", homeDirectory: "/provider/new")
        fileOperator.seed("/provider/new/auth.json", identity: .c)
        XCTAssertFalse(switcher.eligibility(for: .codexCli).isEligible)
        XCTAssertEqual(completedStateStore.state?.state(for: .codexCli)?.generation, 1)

        try switcher.completeNotification(eventID: switchEvent.id)
        let completed = try XCTUnwrap(completedStateStore.state?.state(for: .codexCli))
        XCTAssertEqual(completed.generation, 2)
        XCTAssertEqual(Set(completed.accounts.map(\.accountID)), Set(accounts.enabledAccounts.map(\.id)))
        XCTAssertNil(journal.record)
        XCTAssertEqual(fileOperator.exchangeCount, 1)
    }

    @MainActor
    func testRemovingLiveTargetBeforeNotificationAckRetainsRecoverableWAL() async throws {
        let suite = "AccountCredentialSwitcherTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let accounts = CodexAccountStore(userDefaults: defaults)
        accounts.addAccount(name: "Fallback", homeDirectory: "/provider/fallback")
        let fallbackID = try XCTUnwrap(accounts.customAccounts.first?.id)
        let fileOperator = TestCredentialFileOperator()
        fileOperator.seed(CodexHomeDirectory.authFilePath(), identity: .a)
        fileOperator.seed("/provider/fallback/auth.json", identity: .b)
        let journal = TestCredentialExchangeJournal()
        let completedStateStore = TestCredentialCompletedStateStore()
        let switcher = LiveAccountCredentialSwitcher(
            claudeAccounts: ClaudeCodeAccountStore(userDefaults: defaults),
            codexAccounts: accounts,
            failoverSettings: AccountFailoverSettingsStore(userDefaults: defaults),
            fileOperator: fileOperator,
            journal: journal,
            completedStateStore: completedStateStore,
            transactionLock: TestCredentialExchangeProcessLock()
        )
        let switchEvent = event(provider: .codexCli, from: CodexAccount.defaultID, to: fallbackID)
        try await switcher.switchCredentials(for: switchEvent)
        XCTAssertEqual(accounts.setEnabled(false, for: fallbackID), .updated)

        XCTAssertThrowsError(try switcher.completeNotification(eventID: switchEvent.id)) { error in
            XCTAssertEqual(error as? CredentialExchangeError, .authoritativeStateMismatch)
        }
        XCTAssertEqual(journal.record?.phase, .committed)
        XCTAssertEqual(fileOperator.exchangeCount, 1)

        XCTAssertEqual(accounts.setEnabled(true, for: fallbackID), .updated)
        let recoveredEvent = try await switcher.recoverPendingTransactions()
        XCTAssertEqual(recoveredEvent, switchEvent)
        try switcher.completeNotification(eventID: switchEvent.id)
        XCTAssertNil(journal.record)
        XCTAssertEqual(fileOperator.exchangeCount, 1)
    }

    @MainActor
    func testCanonicalLiveAccountDoesNotChangeWhenFallbackOrderChanges() throws {
        let suite = "AccountCredentialSwitcherTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let accounts = CodexAccountStore(userDefaults: defaults)
        accounts.addAccount(name: "Fallback", homeDirectory: "/provider/fallback")
        let fileOperator = TestCredentialFileOperator()
        fileOperator.seed(CodexHomeDirectory.authFilePath(), identity: .a)
        fileOperator.seed("/provider/fallback/auth.json", identity: .b)
        let switcher = LiveAccountCredentialSwitcher(
            claudeAccounts: ClaudeCodeAccountStore(userDefaults: defaults),
            codexAccounts: accounts,
            failoverSettings: AccountFailoverSettingsStore(userDefaults: defaults),
            fileOperator: fileOperator,
            journal: TestCredentialExchangeJournal(),
            completedStateStore: TestCredentialCompletedStateStore(),
            transactionLock: TestCredentialExchangeProcessLock()
        )

        XCTAssertEqual(try switcher.liveAccountID(for: .codexCli), CodexAccount.defaultID)
        accounts.moveAccounts(fromOffsets: IndexSet(integer: 1), toOffset: 0)
        XCTAssertEqual(try switcher.liveAccountID(for: .codexCli), CodexAccount.defaultID)
    }

    @MainActor
    func testAmbiguousCanonicalLiveMappingIsIneligible() throws {
        let suite = "AccountCredentialSwitcherTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let accounts = CodexAccountStore(userDefaults: defaults)
        accounts.addAccount(name: "Duplicate", homeDirectory: CodexHomeDirectory.path())
        let fileOperator = TestCredentialFileOperator()
        fileOperator.seed(CodexHomeDirectory.authFilePath(), identity: .a)
        let switcher = LiveAccountCredentialSwitcher(
            claudeAccounts: ClaudeCodeAccountStore(userDefaults: defaults),
            codexAccounts: accounts,
            failoverSettings: AccountFailoverSettingsStore(userDefaults: defaults),
            fileOperator: fileOperator,
            journal: TestCredentialExchangeJournal(),
            completedStateStore: TestCredentialCompletedStateStore(),
            transactionLock: TestCredentialExchangeProcessLock()
        )

        let eligibility = switcher.eligibility(for: .codexCli)

        XCTAssertFalse(eligibility.isEligible)
        XCTAssertEqual(eligibility.reason?.contains("Exactly one enabled account"), true)
        XCTAssertThrowsError(try switcher.liveAccountID(for: .codexCli))
    }

    @MainActor
    func testDisableEditAndRemovalNeverRetargetLiveMetadataByAccountOrder() throws {
        let suite = "AccountCredentialSwitcherTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let accounts = CodexAccountStore(userDefaults: defaults)
        accounts.addAccount(name: "Fallback", homeDirectory: "/provider/fallback")
        let fallbackID = try XCTUnwrap(accounts.customAccounts.first?.id)
        let settings = AccountFailoverSettingsStore(userDefaults: defaults)
        settings.setActiveAccountID(CodexAccount.defaultID, for: .codexCli)
        let fileOperator = TestCredentialFileOperator()
        fileOperator.seed(CodexHomeDirectory.authFilePath(), identity: .a)
        fileOperator.seed("/provider/fallback/auth.json", identity: .b)
        fileOperator.seed("/provider/edited/auth.json", identity: .c)
        let switcher = LiveAccountCredentialSwitcher(
            claudeAccounts: ClaudeCodeAccountStore(userDefaults: defaults),
            codexAccounts: accounts,
            failoverSettings: settings,
            fileOperator: fileOperator,
            journal: TestCredentialExchangeJournal(),
            completedStateStore: TestCredentialCompletedStateStore(),
            transactionLock: TestCredentialExchangeProcessLock()
        )

        XCTAssertEqual(accounts.setEnabled(false, for: CodexAccount.defaultID), .updated)
        XCTAssertThrowsError(try switcher.liveAccountID(for: .codexCli))
        XCTAssertEqual(settings.activeAccountIDs[.codexCli], CodexAccount.defaultID)

        XCTAssertEqual(accounts.setEnabled(true, for: CodexAccount.defaultID), .updated)
        accounts.updateAccount(id: CodexAccount.defaultID, name: "Edited", homeDirectory: "/provider/edited")
        XCTAssertThrowsError(try switcher.liveAccountID(for: .codexCli))
        XCTAssertEqual(settings.activeAccountIDs[.codexCli], CodexAccount.defaultID)

        accounts.updateAccount(id: CodexAccount.defaultID, name: "Default", homeDirectory: "")
        XCTAssertEqual(accounts.removeAccount(id: fallbackID), .updated)
        XCTAssertEqual(try switcher.liveAccountID(for: .codexCli), CodexAccount.defaultID)
        XCTAssertEqual(settings.activeAccountIDs[.codexCli], CodexAccount.defaultID)
    }
}
