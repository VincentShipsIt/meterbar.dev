import Foundation
import XCTest
@testable import MeterBar

/// Journal durability and recovery after a failed or interrupted switch.
final class AccountCredentialSwitcherRecoveryTests: AccountCredentialSwitcherTestCase {
    @MainActor
    func testCrashedProcessLockHolderReleasesOwnershipForDurableRecovery() async throws {
        let suite = "AccountCredentialSwitcherTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeterBarCrashedTransactionLockTests-\(UUID().uuidString)", isDirectory: true)
        let journalURL = directory.appendingPathComponent("transaction.json")
        let completedStateURL = directory.appendingPathComponent("completed-state.json")
        let lockURL = directory.appendingPathComponent("transaction.lock")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let accounts = CodexAccountStore(userDefaults: defaults)
        accounts.addAccount(name: "Fallback", homeDirectory: "/provider/fallback")
        let targetID = try XCTUnwrap(accounts.customAccounts.first?.id)
        let pendingEvent = event(provider: .codexCli, from: CodexAccount.defaultID, to: targetID)
        let record = CredentialFileExchangeRecord(
            event: pendingEvent,
            phase: .prepared,
            sourcePath: CodexHomeDirectory.authFilePath(),
            targetPath: "/provider/fallback/auth.json",
            sourceCredentialLocation: nil,
            targetCredentialLocation: "/provider/fallback",
            sourceIdentity: .a,
            targetIdentity: .b
        )
        let journal = DurableCredentialExchangeJournal(fileURL: journalURL)
        try journal.save(record)
        let fileOperator = TestCredentialFileOperator()
        fileOperator.seed(record.sourcePath, identity: .b)
        fileOperator.seed(record.targetPath, identity: .a)
        let switcher = LiveAccountCredentialSwitcher(
            claudeAccounts: ClaudeCodeAccountStore(userDefaults: defaults),
            codexAccounts: accounts,
            failoverSettings: AccountFailoverSettingsStore(userDefaults: defaults),
            fileOperator: fileOperator,
            journal: journal,
            completedStateStore: DurableCredentialCompletedStateStore(fileURL: completedStateURL),
            transactionLock: CredentialExchangeProcessLock(fileURL: lockURL)
        )
        let holder = try SpawnedCredentialExchangeLockHolder(lockURL: lockURL)
        defer { holder.terminate() }

        do {
            _ = try await switcher.recoverPendingTransactions()
            XCTFail("Expected recovery to contend with the independent process")
        } catch {
            XCTAssertEqual(error as? CredentialExchangeError, .transactionLockContended)
        }

        holder.terminate()
        let recoveredEvent = try await switcher.recoverPendingTransactions()
        XCTAssertEqual(recoveredEvent, pendingEvent)
        let completedState = try XCTUnwrap(
            DurableCredentialCompletedStateStore(fileURL: completedStateURL).load()?.state(for: .codexCli)
        )
        XCTAssertEqual(completedState.generation, 1)
        XCTAssertEqual(
            completedState.accounts.first(where: { $0.accountID == targetID })?.credentialIdentity,
            .b
        )
        try switcher.completeNotification(eventID: pendingEvent.id)
        XCTAssertNil(try journal.load())
    }

    @MainActor
    func testSwitcherRejectsPreparedJournalWithoutRecoveringOrReplacingIt() async throws {
        let suite = "AccountCredentialSwitcherTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let accounts = CodexAccountStore(userDefaults: defaults)
        accounts.addAccount(name: "Fallback", homeDirectory: "/provider/fallback")
        let targetID = try XCTUnwrap(accounts.customAccounts.first?.id)
        let fileOperator = TestCredentialFileOperator()
        fileOperator.seed(CodexHomeDirectory.authFilePath(), identity: .a)
        fileOperator.seed("/provider/fallback/auth.json", identity: .b)
        let journal = TestCredentialExchangeJournal()
        let existingRecord = CredentialFileExchangeRecord(
            event: event(provider: .codexCli, from: CodexAccount.defaultID, to: targetID),
            phase: .prepared,
            sourcePath: CodexHomeDirectory.authFilePath(),
            targetPath: "/provider/fallback/auth.json",
            sourceCredentialLocation: nil,
            targetCredentialLocation: "/provider/fallback",
            sourceIdentity: .a,
            targetIdentity: .b
        )
        journal.record = existingRecord
        let switcher = LiveAccountCredentialSwitcher(
            claudeAccounts: ClaudeCodeAccountStore(userDefaults: defaults),
            codexAccounts: accounts,
            failoverSettings: AccountFailoverSettingsStore(userDefaults: defaults),
            fileOperator: fileOperator,
            journal: journal,
            completedStateStore: TestCredentialCompletedStateStore(),
            transactionLock: TestCredentialExchangeProcessLock()
        )

        do {
            try await switcher.switchCredentials(
                for: event(provider: .codexCli, from: CodexAccount.defaultID, to: targetID)
            )
            XCTFail("Expected a pending journal to reject the switch")
        } catch {
            XCTAssertEqual(error as? CredentialExchangeError, .journalAlreadyPending)
        }
        XCTAssertEqual(journal.record, existingRecord)
        XCTAssertEqual(fileOperator.exchangeCount, 0)
    }

    @MainActor
    func testSuccessfulSwitchRetainsCommittedNotificationOutboxUntilAcknowledged() async throws {
        let suite = "AccountCredentialSwitcherTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sourceDirectory = CodexHomeDirectory.path()
        let targetDirectory = "/provider/codex-target"
        let accounts = CodexAccountStore(userDefaults: defaults)
        accounts.addAccount(name: "Fallback", homeDirectory: targetDirectory)
        let targetID = try XCTUnwrap(accounts.customAccounts.first?.id)
        let settings = AccountFailoverSettingsStore(userDefaults: defaults)
        let fileOperator = TestCredentialFileOperator()
        fileOperator.seed("\(sourceDirectory)/auth.json", identity: .a)
        fileOperator.seed("\(targetDirectory)/auth.json", identity: .b)
        let journal = TestCredentialExchangeJournal()
        let switcher = LiveAccountCredentialSwitcher(
            claudeAccounts: ClaudeCodeAccountStore(userDefaults: defaults),
            codexAccounts: accounts,
            failoverSettings: settings,
            fileOperator: fileOperator,
            journal: journal,
            completedStateStore: TestCredentialCompletedStateStore(),
            transactionLock: TestCredentialExchangeProcessLock()
        )

        let switchEvent = event(provider: .codexCli, from: CodexAccount.defaultID, to: targetID)
        try await switcher.switchCredentials(for: switchEvent)

        XCTAssertEqual(settings.activeAccountIDs[.codexCli], targetID)
        XCTAssertEqual(
            accounts.accounts.first(where: { $0.id == CodexAccount.defaultID })?.homeDirectory,
            targetDirectory
        )
        XCTAssertNil(accounts.accounts.first(where: { $0.id == targetID })?.homeDirectory)
        XCTAssertEqual(Set(fileOperator.identities.values), [.a, .b])
        XCTAssertEqual(journal.record?.phase, .committed)
        XCTAssertEqual(journal.record?.event, switchEvent)

        try switcher.completeNotification(eventID: switchEvent.id)
        XCTAssertNil(journal.record)
    }

    @MainActor
    func testFreshCompletionReleasesItsLockWhenJournalClearFails() async throws {
        let suite = "AccountCredentialSwitcherTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let accounts = CodexAccountStore(userDefaults: defaults)
        accounts.addAccount(name: "Fallback", homeDirectory: "/provider/fallback")
        let targetID = try XCTUnwrap(accounts.customAccounts.first?.id)
        let fileOperator = TestCredentialFileOperator()
        fileOperator.seed(CodexHomeDirectory.authFilePath(), identity: .a)
        fileOperator.seed("/provider/fallback/auth.json", identity: .b)
        let journal = TestCredentialExchangeJournal(clearError: TestFailure.injected)
        let completedStateStore = TestCredentialCompletedStateStore()
        let settings = AccountFailoverSettingsStore(userDefaults: defaults)
        let first = LiveAccountCredentialSwitcher(
            claudeAccounts: ClaudeCodeAccountStore(userDefaults: defaults),
            codexAccounts: accounts,
            failoverSettings: settings,
            fileOperator: fileOperator,
            journal: journal,
            completedStateStore: completedStateStore,
            transactionLock: TestCredentialExchangeProcessLock()
        )
        let switchEvent = event(provider: .codexCli, from: CodexAccount.defaultID, to: targetID)
        try await first.switchCredentials(for: switchEvent)
        let completionLock = TestCredentialExchangeProcessLock()
        let completion = LiveAccountCredentialSwitcher(
            claudeAccounts: ClaudeCodeAccountStore(userDefaults: defaults),
            codexAccounts: CodexAccountStore(userDefaults: defaults),
            failoverSettings: AccountFailoverSettingsStore(userDefaults: defaults),
            fileOperator: fileOperator,
            journal: journal,
            completedStateStore: completedStateStore,
            transactionLock: completionLock
        )
        XCTAssertThrowsError(try completion.completeNotification(eventID: switchEvent.id))
        XCTAssertFalse(completionLock.isHeld)
        XCTAssertEqual(journal.record?.phase, .committed)
    }

    @MainActor
    func testFailedAuthoritativeStateAdvanceLeavesCommittedWALForRecovery() async throws {
        let suite = "AccountCredentialSwitcherTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let accounts = CodexAccountStore(userDefaults: defaults)
        accounts.addAccount(name: "Fallback", homeDirectory: "/provider/fallback")
        let targetID = try XCTUnwrap(accounts.customAccounts.first?.id)
        let fileOperator = TestCredentialFileOperator()
        fileOperator.seed(CodexHomeDirectory.authFilePath(), identity: .a)
        fileOperator.seed("/provider/fallback/auth.json", identity: .b)
        let journal = TestCredentialExchangeJournal()
        let completedStateStore = TestCredentialCompletedStateStore(failSaveAttempt: 2)
        let switcher = LiveAccountCredentialSwitcher(
            claudeAccounts: ClaudeCodeAccountStore(userDefaults: defaults),
            codexAccounts: accounts,
            failoverSettings: AccountFailoverSettingsStore(userDefaults: defaults),
            fileOperator: fileOperator,
            journal: journal,
            completedStateStore: completedStateStore,
            transactionLock: TestCredentialExchangeProcessLock()
        )
        let switchEvent = event(provider: .codexCli, from: CodexAccount.defaultID, to: targetID)

        do {
            try await switcher.switchCredentials(for: switchEvent)
            XCTFail("Expected the authoritative state advance to fail")
        } catch {
            XCTAssertTrue(error is TestFailure)
        }
        XCTAssertEqual(fileOperator.exchangeCount, 1)
        XCTAssertEqual(journal.record?.phase, .committed)
        XCTAssertEqual(completedStateStore.state?.state(for: .codexCli)?.generation, 0)

        completedStateStore.failSaveAttempt = nil
        let recoveredEvent = try await switcher.recoverPendingTransactions()
        XCTAssertEqual(recoveredEvent, switchEvent)
        XCTAssertEqual(completedStateStore.state?.state(for: .codexCli)?.generation, 1)
        XCTAssertEqual(fileOperator.exchangeCount, 1)
        try switcher.completeNotification(eventID: switchEvent.id)
        XCTAssertNil(journal.record)
    }

    func testCrashImmediatelyAfterAtomicExchangeLeavesBothCredentialsRecoverablySwapped() throws {
        let fileOperator = TestCredentialFileOperator(failure: .afterExchange)
        let journal = TestCredentialExchangeJournal()
        fileOperator.seed("/provider/a", identity: .a)
        fileOperator.seed("/provider/b", identity: .b)

        XCTAssertThrowsError(try exchange(fileOperator: fileOperator, journal: journal))

        let record = try XCTUnwrap(journal.record)
        XCTAssertEqual(try CredentialFileExchangeTransaction.state(of: record, fileOperator: fileOperator), .swapped)
        XCTAssertEqual(Set(fileOperator.identities.values), [.a, .b])
    }

    @MainActor
    func testStartupRecoveryCompletesLogicalMappingAfterCrashFollowingSwap() async throws {
        let suite = "AccountCredentialSwitcherTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sourceDirectory = CodexHomeDirectory.path()
        let targetDirectory = "/provider/codex-target"
        let accounts = CodexAccountStore(userDefaults: defaults)
        accounts.addAccount(name: "Fallback", homeDirectory: targetDirectory)
        let targetID = try XCTUnwrap(accounts.customAccounts.first?.id)
        let settings = AccountFailoverSettingsStore(userDefaults: defaults)
        let fileOperator = TestCredentialFileOperator()
        let journal = TestCredentialExchangeJournal()
        let pendingEvent = event(provider: .codexCli, from: CodexAccount.defaultID, to: targetID)
        let record = CredentialFileExchangeRecord(
            event: pendingEvent,
            phase: .prepared,
            sourcePath: "\(sourceDirectory)/auth.json",
            targetPath: "\(targetDirectory)/auth.json",
            sourceCredentialLocation: nil,
            targetCredentialLocation: targetDirectory,
            sourceIdentity: .a,
            targetIdentity: .b
        )
        journal.record = record
        fileOperator.seed(record.sourcePath, identity: .b)
        fileOperator.seed(record.targetPath, identity: .a)
        let switcher = LiveAccountCredentialSwitcher(
            claudeAccounts: ClaudeCodeAccountStore(userDefaults: defaults),
            codexAccounts: accounts,
            failoverSettings: settings,
            fileOperator: fileOperator,
            journal: journal,
            completedStateStore: TestCredentialCompletedStateStore(),
            transactionLock: TestCredentialExchangeProcessLock()
        )

        let recoveredEvent = try await switcher.recoverPendingTransactions()

        XCTAssertEqual(
            accounts.accounts.first(where: { $0.id == CodexAccount.defaultID })?.homeDirectory,
            targetDirectory
        )
        XCTAssertNil(accounts.accounts.first(where: { $0.id == targetID })?.homeDirectory)
        XCTAssertEqual(settings.activeAccountIDs[.codexCli], targetID)
        XCTAssertEqual(recoveredEvent, pendingEvent)
        XCTAssertEqual(journal.record?.phase, .committed)
        XCTAssertEqual(Set(fileOperator.identities.values), [.a, .b])
    }

    @MainActor
    func testStartupRecoveryAfterJournalButBeforeSwapLeavesLogicalMappingUntouched() async throws {
        let suite = "AccountCredentialSwitcherTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let accounts = CodexAccountStore(userDefaults: defaults)
        accounts.updateAccount(id: CodexAccount.defaultID, name: "Source", homeDirectory: "/provider/source")
        accounts.addAccount(name: "Target", homeDirectory: "/provider/target")
        let targetID = try XCTUnwrap(accounts.customAccounts.first?.id)
        let fileOperator = TestCredentialFileOperator()
        let journal = TestCredentialExchangeJournal()
        let record = CredentialFileExchangeRecord(
            event: event(provider: .codexCli, from: CodexAccount.defaultID, to: targetID),
            phase: .prepared,
            sourcePath: "/provider/source/auth.json",
            targetPath: "/provider/target/auth.json",
            sourceCredentialLocation: "/provider/source",
            targetCredentialLocation: "/provider/target",
            sourceIdentity: .a,
            targetIdentity: .b
        )
        journal.record = record
        fileOperator.seed(record.sourcePath, identity: .a)
        fileOperator.seed(record.targetPath, identity: .b)
        let switcher = LiveAccountCredentialSwitcher(
            claudeAccounts: ClaudeCodeAccountStore(userDefaults: defaults),
            codexAccounts: accounts,
            failoverSettings: AccountFailoverSettingsStore(userDefaults: defaults),
            fileOperator: fileOperator,
            journal: journal,
            completedStateStore: TestCredentialCompletedStateStore(),
            transactionLock: TestCredentialExchangeProcessLock()
        )

        let recoveredEvent = try await switcher.recoverPendingTransactions()

        XCTAssertEqual(
            accounts.accounts.first(where: { $0.id == CodexAccount.defaultID })?.homeDirectory,
            "/provider/source"
        )
        XCTAssertEqual(accounts.accounts.first(where: { $0.id == targetID })?.homeDirectory, "/provider/target")
        XCTAssertNil(recoveredEvent)
        XCTAssertNil(journal.record)
    }

    @MainActor
    func testFreshStoreRecoveryRepairsDefaultSidePersistedBeforeCustomSide() async throws {
        try await assertFreshStorePartialRecovery(defaultSidePersisted: true)
    }

    @MainActor
    func testFreshStoreRecoveryRepairsCustomSidePersistedBeforeDefaultSide() async throws {
        try await assertFreshStorePartialRecovery(defaultSidePersisted: false)
    }

    @MainActor
    func testSameStoreRecoveryRetriesPersistenceAfterInMemorySwapFailedReadback() async throws {
        let suite = "AccountCredentialSwitcherTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var persistenceAttempts = 0
        let targetDirectory = "/provider/target"
        let accounts = CodexAccountStore(
            userDefaults: defaults,
            credentialPersistenceBarrier: { persistedDefaults in
                persistenceAttempts += 1
                if persistenceAttempts == 1 {
                    persistedDefaults.removeObject(forKey: StorageKeys.codexCustomAccounts)
                    _ = persistedDefaults.synchronize()
                    return false
                }
                return persistedDefaults.synchronize()
            }
        )
        accounts.addAccount(name: "Target", homeDirectory: targetDirectory)
        let targetID = try XCTUnwrap(accounts.customAccounts.first?.id)
        let pendingEvent = event(provider: .codexCli, from: CodexAccount.defaultID, to: targetID)
        let record = CredentialFileExchangeRecord(
            event: pendingEvent,
            phase: .prepared,
            sourcePath: CodexHomeDirectory.authFilePath(),
            targetPath: "\(targetDirectory)/auth.json",
            sourceCredentialLocation: nil,
            targetCredentialLocation: targetDirectory,
            sourceIdentity: .a,
            targetIdentity: .b
        )
        let journal = TestCredentialExchangeJournal()
        journal.record = record
        let fileOperator = TestCredentialFileOperator()
        fileOperator.seed(record.sourcePath, identity: .b)
        fileOperator.seed(record.targetPath, identity: .a)
        let switcher = LiveAccountCredentialSwitcher(
            claudeAccounts: ClaudeCodeAccountStore(userDefaults: defaults),
            codexAccounts: accounts,
            failoverSettings: AccountFailoverSettingsStore(userDefaults: defaults),
            fileOperator: fileOperator,
            journal: journal,
            completedStateStore: TestCredentialCompletedStateStore(),
            transactionLock: TestCredentialExchangeProcessLock()
        )

        do {
            _ = try await switcher.recoverPendingTransactions()
            XCTFail("Expected the first persistence readback to fail")
        } catch {
            XCTAssertEqual(error as? CredentialExchangeError, .recoveryRequired)
        }
        XCTAssertEqual(persistenceAttempts, 1)
        XCTAssertEqual(journal.record?.phase, .prepared)

        let recoveredEvent = try await switcher.recoverPendingTransactions()
        XCTAssertEqual(recoveredEvent, pendingEvent)
        XCTAssertEqual(persistenceAttempts, 2)
        XCTAssertEqual(journal.record?.phase, .committed)
        let reloaded = CodexAccountStore(userDefaults: defaults)
        XCTAssertEqual(
            reloaded.accounts.first(where: { $0.id == CodexAccount.defaultID })?.homeDirectory,
            targetDirectory
        )
        XCTAssertNil(reloaded.accounts.first(where: { $0.id == targetID })?.homeDirectory)
    }

    func testDurableJournalRoundTripsAcrossFreshInstancesWithoutCredentialPayload() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeterBarFailoverJournalTests-\(UUID().uuidString)", isDirectory: true)
        let fileURL = directory.appendingPathComponent("transaction.json")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let stored = record(sourcePath: "/provider/a", targetPath: "/provider/b", phase: .committed)

        try DurableCredentialExchangeJournal(fileURL: fileURL).save(stored)

        XCTAssertEqual(try DurableCredentialExchangeJournal(fileURL: fileURL).load(), stored)
        let serialized = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertFalse(serialized.contains("source-credential"))
        XCTAssertFalse(serialized.contains("target-credential"))

        try DurableCredentialExchangeJournal(fileURL: fileURL).clear()
        XCTAssertNil(try DurableCredentialExchangeJournal(fileURL: fileURL).load())
    }

    func testDurableCompletedStateRoundTripsMetadataAcrossFreshInstances() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeterBarFailoverCompletedStateTests-\(UUID().uuidString)", isDirectory: true)
        let fileURL = directory.appendingPathComponent("completed-state.json")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let accountID = UUID()
        let stored = CredentialCompletedState(providers: [
            CredentialCompletedProviderState(
                provider: .codexCli,
                generation: 7,
                accounts: [
                    CredentialCompletedAccountState(
                        accountID: accountID,
                        credentialLocation: "/provider/a",
                        credentialPath: "/provider/a/auth.json",
                        credentialIdentity: .a
                    ),
                ]
            ),
        ])

        try DurableCredentialCompletedStateStore(fileURL: fileURL).save(stored)

        let freshStore = DurableCredentialCompletedStateStore(fileURL: fileURL)
        XCTAssertEqual(try freshStore.load(), stored)
        let serialized = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertTrue(serialized.contains(accountID.uuidString))
        XCTAssertTrue(serialized.contains("pathOwnership"))
        XCTAssertFalse(serialized.contains("bindingHistory"))
        XCTAssertFalse(serialized.contains("source-credential"))
        XCTAssertFalse(serialized.contains("target-credential"))
        XCTAssertFalse(serialized.contains("Work"))

        var legacyJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(serialized.utf8)) as? [String: Any]
        )
        var providers = try XCTUnwrap(legacyJSON["providers"] as? [[String: Any]])
        providers[0]["bindingHistory"] = providers[0]["accounts"]
        providers[0].removeValue(forKey: "pathOwnership")
        legacyJSON["providers"] = providers
        try JSONSerialization.data(withJSONObject: legacyJSON).write(to: fileURL, options: .atomic)
        let migrated = try XCTUnwrap(freshStore.load()?.state(for: .codexCli))
        XCTAssertEqual(
            Set(migrated.pathOwnership),
            Set(migrated.accounts.map(CredentialCompletedPathOwnership.init(account:)))
        )
    }

    @MainActor
    func testFreshProcessRecoversCommittedSwitchAndNotificationOutbox() async throws {
        let suite = "AccountCredentialSwitcherTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeterBarCommittedRecoveryTests-\(UUID().uuidString)", isDirectory: true)
        let fileURL = directory.appendingPathComponent("transaction.json")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let targetDirectory = "/provider/target"
        let originalStore = CodexAccountStore(userDefaults: defaults)
        originalStore.addAccount(name: "Target", homeDirectory: targetDirectory)
        let targetID = try XCTUnwrap(originalStore.customAccounts.first?.id)
        XCTAssertTrue(originalStore.exchangeCredentialLocations(
            from: CodexAccount.defaultID,
            to: targetID,
            expectedSource: nil,
            expectedTarget: targetDirectory
        ))
        let pendingEvent = event(provider: .codexCli, from: CodexAccount.defaultID, to: targetID)
        let committed = CredentialFileExchangeRecord(
            event: pendingEvent,
            phase: .committed,
            sourcePath: CodexHomeDirectory.authFilePath(),
            targetPath: "\(targetDirectory)/auth.json",
            sourceCredentialLocation: nil,
            targetCredentialLocation: targetDirectory,
            sourceIdentity: .a,
            targetIdentity: .b
        )
        try DurableCredentialExchangeJournal(fileURL: fileURL).save(committed)
        let fileOperator = TestCredentialFileOperator()
        fileOperator.seed(committed.sourcePath, identity: .b)
        fileOperator.seed(committed.targetPath, identity: .a)

        let freshSwitcher = LiveAccountCredentialSwitcher(
            claudeAccounts: ClaudeCodeAccountStore(userDefaults: defaults),
            codexAccounts: CodexAccountStore(userDefaults: defaults),
            failoverSettings: AccountFailoverSettingsStore(userDefaults: defaults),
            fileOperator: fileOperator,
            journal: DurableCredentialExchangeJournal(fileURL: fileURL),
            completedStateStore: TestCredentialCompletedStateStore(),
            transactionLock: TestCredentialExchangeProcessLock()
        )

        let recoveredEvent = try await freshSwitcher.recoverPendingTransactions()
        XCTAssertEqual(recoveredEvent, pendingEvent)
        XCTAssertEqual(try freshSwitcher.liveAccountID(for: .codexCli), targetID)
        try freshSwitcher.completeNotification(eventID: pendingEvent.id)
        XCTAssertNil(try DurableCredentialExchangeJournal(fileURL: fileURL).load())
        XCTAssertEqual(Set(fileOperator.identities.values), [.a, .b])
    }

    @MainActor
    private func assertFreshStorePartialRecovery(defaultSidePersisted: Bool) async throws {
        let suite = "AccountCredentialSwitcherTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let targetDirectory = "/provider/target"
        let initialStore = CodexAccountStore(userDefaults: defaults)
        initialStore.addAccount(name: "Target", homeDirectory: targetDirectory)
        let targetID = try XCTUnwrap(initialStore.customAccounts.first?.id)

        if defaultSidePersisted {
            defaults.set(targetDirectory, forKey: StorageKeys.codexDefaultHomeDirectory)
        } else {
            var partialCustomAccounts = initialStore.customAccounts
            partialCustomAccounts[0].homeDirectory = nil
            defaults.set(try JSONEncoder().encode(partialCustomAccounts), forKey: StorageKeys.codexCustomAccounts)
        }

        let freshStore = CodexAccountStore(userDefaults: defaults)
        let fileOperator = TestCredentialFileOperator()
        let journal = TestCredentialExchangeJournal()
        let pendingEvent = event(provider: .codexCli, from: CodexAccount.defaultID, to: targetID)
        journal.record = CredentialFileExchangeRecord(
            event: pendingEvent,
            phase: .prepared,
            sourcePath: CodexHomeDirectory.authFilePath(),
            targetPath: "\(targetDirectory)/auth.json",
            sourceCredentialLocation: nil,
            targetCredentialLocation: targetDirectory,
            sourceIdentity: .a,
            targetIdentity: .b
        )
        fileOperator.seed(CodexHomeDirectory.authFilePath(), identity: .b)
        fileOperator.seed("\(targetDirectory)/auth.json", identity: .a)
        let switcher = LiveAccountCredentialSwitcher(
            claudeAccounts: ClaudeCodeAccountStore(userDefaults: defaults),
            codexAccounts: freshStore,
            failoverSettings: AccountFailoverSettingsStore(userDefaults: defaults),
            fileOperator: fileOperator,
            journal: journal,
            completedStateStore: TestCredentialCompletedStateStore(),
            transactionLock: TestCredentialExchangeProcessLock()
        )

        let recoveredEvent = try await switcher.recoverPendingTransactions()
        XCTAssertEqual(recoveredEvent, pendingEvent)
        XCTAssertEqual(
            freshStore.accounts.first(where: { $0.id == CodexAccount.defaultID })?.homeDirectory,
            targetDirectory
        )
        XCTAssertNil(freshStore.accounts.first(where: { $0.id == targetID })?.homeDirectory)

        let reloaded = CodexAccountStore(userDefaults: defaults)
        XCTAssertEqual(
            reloaded.accounts.first(where: { $0.id == CodexAccount.defaultID })?.homeDirectory,
            targetDirectory
        )
        XCTAssertNil(reloaded.accounts.first(where: { $0.id == targetID })?.homeDirectory)
    }
}

nonisolated private final class SpawnedCredentialExchangeLockHolder {
    private let process: Process
    private var hasTerminated = false

    init(lockURL: URL) throws {
        try FileManager.default.createDirectory(
            at: lockURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let process = Process()
        let output = Pipe()
        let error = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [
            "-c",
            """
            import fcntl, sys, time
            with open(sys.argv[1], "a") as lock_file:
                fcntl.flock(lock_file, fcntl.LOCK_EX)
                sys.stdout.buffer.write(bytes([1]))
                sys.stdout.buffer.flush()
                while True:
                    time.sleep(60)
            """,
            lockURL.path,
        ]
        process.standardOutput = output
        process.standardError = error
        try process.run()
        let ready = output.fileHandleForReading.readData(ofLength: 1)
        guard ready == Data([1]) else {
            process.waitUntilExit()
            let stderr = error.fileHandleForReading.readDataToEndOfFile()
            throw SpawnedCredentialExchangeLockHolderError.failed(
                status: process.terminationStatus,
                stderr: String(data: stderr, encoding: .utf8) ?? "unreadable stderr"
            )
        }
        self.process = process
    }

    func terminate() {
        guard !hasTerminated else { return }
        hasTerminated = true
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }

    deinit { terminate() }
}

nonisolated private enum SpawnedCredentialExchangeLockHolderError: LocalizedError {
    case failed(status: Int32, stderr: String)

    var errorDescription: String? {
        switch self {
        case let .failed(status, stderr):
            "spawned credential-lock holder exited with status \(status): \(stderr)"
        }
    }
}
