import Foundation
import XCTest
@testable import MeterBar

final class AccountCredentialSwitcherTests: AccountCredentialSwitcherTestCase {
    func testCoordinatorUsesInjectedCredentialSwitcherAndNeverNeedsKeychainInTests() async throws {
        let preferred = UUID()
        let fallback = UUID()
        let switcher = RecordingCredentialSwitcher()

        try await switcher.switchCredentials(for: event(provider: .claudeCode, from: preferred, to: fallback))

        XCTAssertEqual(
            switcher.calls,
            [AccountCredentialSwitch(provider: .claudeCode, fromAccountID: preferred, toAccountID: fallback)]
        )
    }

    func testAtomicExchangeSwapsIdentitiesAndNeverReadsCredentialPayloads() throws {
        let fileOperator = TestCredentialFileOperator()
        let journal = TestCredentialExchangeJournal()
        fileOperator.seed("/provider/a", identity: .a)
        fileOperator.seed("/provider/b", identity: .b)

        let record = try CredentialFileExchangeTransaction.prepareAndExchange(
            request(sourcePath: "/provider/a", targetPath: "/provider/b"),
            fileOperator: fileOperator,
            journal: journal
        )

        XCTAssertEqual(try CredentialFileExchangeTransaction.state(of: record, fileOperator: fileOperator), .swapped)
        XCTAssertEqual(Set(fileOperator.identities.values), [.a, .b])
        XCTAssertEqual(journal.record, record)
    }

    func testDarwinRenameSwapExchangesProviderFilesAtomically() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeterBarAtomicCredentialTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source-auth.json")
        let target = directory.appendingPathComponent("target-auth.json")
        try Data("source-credential".utf8).write(to: source)
        try Data("target-credential".utf8).write(to: target)
        let journal = TestCredentialExchangeJournal()

        _ = try CredentialFileExchangeTransaction.prepareAndExchange(
            request(
                sourcePath: source.path,
                targetPath: target.path,
                sourceLocation: directory.path,
                targetLocation: directory.path
            ),
            fileOperator: DarwinCredentialFileOperator(),
            journal: journal
        )

        XCTAssertEqual(try Data(contentsOf: source), Data("target-credential".utf8))
        XCTAssertEqual(try Data(contentsOf: target), Data("source-credential".utf8))
    }

    func testCrossVolumeLayoutIsRejectedBeforeJournalOrMutation() {
        let fileOperator = TestCredentialFileOperator()
        let journal = TestCredentialExchangeJournal()
        fileOperator.seed("/provider/a", identity: .a)
        fileOperator.seed("/provider/b", identity: CredentialFileIdentity(device: 2, inode: 20))

        XCTAssertThrowsError(try exchange(fileOperator: fileOperator, journal: journal)) { error in
            XCTAssertEqual(error as? CredentialExchangeError, .crossVolume)
        }
        XCTAssertNil(journal.record)
        XCTAssertEqual(fileOperator.exchangeCount, 0)
    }

    func testDuplicateInodeIdentityIsRejectedBeforeJournalOrMutation() {
        let fileOperator = TestCredentialFileOperator()
        let journal = TestCredentialExchangeJournal()
        fileOperator.seed("/provider/a", identity: .a)
        fileOperator.seed("/provider/b", identity: .a)

        XCTAssertThrowsError(try exchange(fileOperator: fileOperator, journal: journal)) { error in
            XCTAssertEqual(error as? CredentialExchangeError, .duplicateCredentialIdentity)
        }
        XCTAssertNil(journal.record)
        XCTAssertEqual(fileOperator.exchangeCount, 0)
    }

    func testExistingJournalIsRejectedBeforeAnyNewMutation() {
        let fileOperator = TestCredentialFileOperator()
        let journal = TestCredentialExchangeJournal()
        fileOperator.seed("/provider/a", identity: .a)
        fileOperator.seed("/provider/b", identity: .b)
        journal.record = record(
            sourcePath: "/provider/a",
            targetPath: "/provider/b",
            phase: .prepared
        )

        XCTAssertThrowsError(try exchange(fileOperator: fileOperator, journal: journal)) { error in
            XCTAssertEqual(error as? CredentialExchangeError, .journalAlreadyPending)
        }
        XCTAssertEqual(fileOperator.exchangeCount, 0)
    }

    @MainActor
    func testIndependentSwitcherCannotDoubleSwapAcrossTransactionLock() async throws {
        let firstSuite = "AccountCredentialSwitcherTests.first.\(UUID().uuidString)"
        let secondSuite = "AccountCredentialSwitcherTests.second.\(UUID().uuidString)"
        let firstDefaults = try XCTUnwrap(UserDefaults(suiteName: firstSuite))
        let secondDefaults = try XCTUnwrap(UserDefaults(suiteName: secondSuite))
        defer {
            firstDefaults.removePersistentDomain(forName: firstSuite)
            secondDefaults.removePersistentDomain(forName: secondSuite)
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeterBarTransactionLockTests-\(UUID().uuidString)", isDirectory: true)
        let journalURL = directory.appendingPathComponent("transaction.json")
        let completedStateURL = directory.appendingPathComponent("completed-state.json")
        let lockURL = directory.appendingPathComponent("transaction.lock")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let targetID = UUID()
        let fallback = CodexAccount(id: targetID, name: "Fallback", homeDirectory: "/provider/fallback")
        let persistedFallback = try JSONEncoder().encode([fallback])
        firstDefaults.set(persistedFallback, forKey: StorageKeys.codexCustomAccounts)
        secondDefaults.set(persistedFallback, forKey: StorageKeys.codexCustomAccounts)
        let firstAccounts = CodexAccountStore(userDefaults: firstDefaults)
        let secondAccounts = CodexAccountStore(userDefaults: secondDefaults)
        let fileOperator = TestCredentialFileOperator()
        fileOperator.seed(CodexHomeDirectory.authFilePath(), identity: .a)
        fileOperator.seed("/provider/fallback/auth.json", identity: .b)
        let first = LiveAccountCredentialSwitcher(
            claudeAccounts: ClaudeCodeAccountStore(userDefaults: firstDefaults),
            codexAccounts: firstAccounts,
            failoverSettings: AccountFailoverSettingsStore(userDefaults: firstDefaults),
            fileOperator: fileOperator,
            journal: DurableCredentialExchangeJournal(fileURL: journalURL),
            completedStateStore: DurableCredentialCompletedStateStore(fileURL: completedStateURL),
            transactionLock: CredentialExchangeProcessLock(fileURL: lockURL)
        )
        let second = LiveAccountCredentialSwitcher(
            claudeAccounts: ClaudeCodeAccountStore(userDefaults: secondDefaults),
            codexAccounts: secondAccounts,
            failoverSettings: AccountFailoverSettingsStore(userDefaults: secondDefaults),
            fileOperator: fileOperator,
            journal: DurableCredentialExchangeJournal(fileURL: journalURL),
            completedStateStore: DurableCredentialCompletedStateStore(fileURL: completedStateURL),
            transactionLock: CredentialExchangeProcessLock(fileURL: lockURL)
        )
        let switchEvent = event(provider: .codexCli, from: CodexAccount.defaultID, to: targetID)

        try await first.switchCredentials(for: switchEvent)
        do {
            try await second.switchCredentials(for: switchEvent)
            XCTFail("Expected the independent switcher to contend")
        } catch {
            XCTAssertEqual(error as? CredentialExchangeError, .transactionLockContended)
        }
        XCTAssertEqual(fileOperator.exchangeCount, 1)

        try first.completeNotification(eventID: switchEvent.id)
        let completedState = try XCTUnwrap(
            DurableCredentialCompletedStateStore(fileURL: completedStateURL).load()?.state(for: .codexCli)
        )
        XCTAssertEqual(completedState.generation, 1)
        XCTAssertEqual(
            completedState.accounts.first(where: { $0.accountID == targetID })?.credentialPath,
            CodexHomeDirectory.authFilePath()
        )
        do {
            try await second.switchCredentials(for: switchEvent)
            XCTFail("Expected stale account metadata to fail closed after lock release")
        } catch {
            XCTAssertEqual(error as? CredentialExchangeError, .authoritativeStateMismatch)
        }
        XCTAssertEqual(fileOperator.exchangeCount, 1)
    }

    @MainActor
    func testClaudeKeychainLayoutIsExplicitlyIneligibleWithoutTouchingKeychain() throws {
        let suite = "AccountCredentialSwitcherTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let accounts = ClaudeCodeAccountStore(userDefaults: defaults)
        accounts.updateAccount(
            id: ClaudeCodeAccount.defaultID,
            name: ClaudeCodeAccount.defaultName,
            configDirectory: "/provider/claude-source"
        )
        accounts.addAccount(name: "Fallback", configDirectory: "/provider/claude-target")
        let switcher = LiveAccountCredentialSwitcher(
            claudeAccounts: accounts,
            codexAccounts: CodexAccountStore(userDefaults: defaults),
            failoverSettings: AccountFailoverSettingsStore(userDefaults: defaults),
            fileOperator: TestCredentialFileOperator(),
            journal: TestCredentialExchangeJournal(),
            completedStateStore: TestCredentialCompletedStateStore(),
            transactionLock: TestCredentialExchangeProcessLock(),
            keychainItemProbe: { _ in true }
        )

        let eligibility = switcher.eligibility(for: .claudeCode)

        XCTAssertFalse(eligibility.isEligible)
        XCTAssertEqual(eligibility.reason?.contains("no atomic multi-item transaction"), true)
    }

    func testJournalFailureHappensBeforeAnyCredentialMutation() {
        let fileOperator = TestCredentialFileOperator()
        let journal = TestCredentialExchangeJournal(saveError: TestFailure.injected)
        fileOperator.seed("/provider/a", identity: .a)
        fileOperator.seed("/provider/b", identity: .b)

        XCTAssertThrowsError(try exchange(fileOperator: fileOperator, journal: journal))
        XCTAssertEqual(fileOperator.identities["/provider/a"], .a)
        XCTAssertEqual(fileOperator.identities["/provider/b"], .b)
        XCTAssertEqual(fileOperator.exchangeCount, 0)
    }

    func testAtomicExchangeFailurePreservesBothCredentialsAndOriginalMapping() {
        let fileOperator = TestCredentialFileOperator(failure: .beforeExchange)
        let journal = TestCredentialExchangeJournal()
        fileOperator.seed("/provider/a", identity: .a)
        fileOperator.seed("/provider/b", identity: .b)

        XCTAssertThrowsError(try exchange(fileOperator: fileOperator, journal: journal))
        XCTAssertEqual(fileOperator.identities["/provider/a"], .a)
        XCTAssertEqual(fileOperator.identities["/provider/b"], .b)
        XCTAssertNotNil(journal.record)
    }
}

private final class RecordingCredentialSwitcher: AccountCredentialSwitching {
    private(set) var calls: [AccountCredentialSwitch] = []

    func switchCredentials(for event: AccountFailoverEvent) async throws {
        calls.append(AccountCredentialSwitch(
            provider: event.provider,
            fromAccountID: event.fromAccountID,
            toAccountID: event.toAccountID
        ))
    }
}
