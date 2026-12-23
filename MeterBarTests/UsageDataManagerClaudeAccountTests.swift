import Combine
import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// Claude account fan-out, per-account refresh and cached account state.
@MainActor
final class UsageDataManagerClaudeAccountTests: UsageDataManagerTestCase {
    // MARK: - Demo mode

    func testRefreshAllRetriesEnabledClaudeWhenPublishedAccessIsFalse() async throws {
        let accountSuite = "UsageDataManagerTests-claude-accounts-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let accountStore = ClaudeCodeAccountStore(userDefaults: accountDefaults)
        let refreshed = MetricsFixtures.claudeCode(sessionUsedPercent: 7)
        let claude = StubClaudeProvider(hasAccess: false, result: .success(refreshed))
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, sharedStore) = makeManager(
            codex: codex,
            cursor: cursor,
            claude: claude,
            claudeCodeAccountStore: accountStore,
            hidden: [.codexCli, .xai, .openRouter, .xai]
        )

        await manager.refreshAll()

        XCTAssertEqual(claude.fetchCount, 1)
        XCTAssertEqual(manager.metrics[.claudeCode]?.sessionLimit?.used, 7)
        sharedStore.flushPendingWrites()
        XCTAssertEqual(sharedStore.loadMetrics()[.claudeCode]?.sessionLimit?.used, 7)
    }

    func testRefreshAllThreadsRefreshTriggerToEveryClaudeAccount() async throws {
        let accountSuite = "UsageDataManagerTests-claude-trigger-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let accountStore = ClaudeCodeAccountStore(userDefaults: accountDefaults)
        accountStore.addAccount(name: "Secondary", configDirectory: "/tmp/secondary-claude")
        let claude = StubClaudeProvider(
            hasAccess: true,
            result: .success(MetricsFixtures.claudeCode())
        )
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            claude: claude,
            claudeCodeAccountStore: accountStore,
            hidden: [.codexCli, .xai, .openRouter, .xai]
        )

        await manager.refreshAll(trigger: .background)
        await manager.refreshAll(trigger: .userInitiated)

        XCTAssertEqual(
            claude.refreshTriggers,
            [.background, .background, .userInitiated, .userInitiated]
        )
    }

    func testRefreshAllDefaultsToBackgroundClaudeAccess() async throws {
        let accountSuite = "UsageDataManagerTests-default-claude-trigger-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let accountStore = ClaudeCodeAccountStore(userDefaults: accountDefaults)
        let claude = StubClaudeProvider(
            hasAccess: true,
            result: .success(MetricsFixtures.claudeCode())
        )
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            claude: claude,
            claudeCodeAccountStore: accountStore,
            hidden: [.codexCli, .xai, .openRouter, .xai]
        )

        await manager.refreshAll()

        XCTAssertEqual(claude.refreshTriggers, [.background])
    }

    func testRefreshAllBridgesEveryEnabledClaudeAccountToWidgetData() async throws {
        let accountSuite = "UsageDataManagerTests-claude-widget-accounts-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let accountStore = ClaudeCodeAccountStore(userDefaults: accountDefaults)
        accountStore.addAccount(name: "Work", configDirectory: "/tmp/claude-work")
        let work = try XCTUnwrap(accountStore.customAccounts.first)
        let refreshed = MetricsFixtures.claudeCode(sessionUsedPercent: 17)
        let claude = StubClaudeProvider(hasAccess: true, result: .success(refreshed))
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, sharedStore) = makeManager(
            codex: codex,
            cursor: cursor,
            claude: claude,
            claudeCodeAccountStore: accountStore,
            hidden: [.codexCli, .xai, .openRouter, .xai]
        )

        await manager.refreshAll()

        XCTAssertEqual(Set(manager.claudeCodeAccountMetrics.keys), [ClaudeCodeAccount.defaultID, work.id])
        sharedStore.flushPendingWrites()
        XCTAssertEqual(
            sharedStore.loadAccountMetrics().map(\.id),
            [ClaudeCodeAccount.defaultID, work.id]
        )
        XCTAssertEqual(
            sharedStore.loadAccountMetrics().map(\.name),
            [ClaudeCodeAccount.defaultName, "Work"]
        )
    }

    func testRefreshAllRestoresClaudeAccountCacheAfterRelaunchAndTransientFailure() async throws {
        let accountSuite = "UsageDataManagerTests-claude-cache-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let accountStore = ClaudeCodeAccountStore(userDefaults: accountDefaults)
        let cached = MetricsFixtures.claudeCode(sessionUsedPercent: 23)
        let claude = StubClaudeProvider(hasAccess: true, result: .failure(StubError.fetchFailed))
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, sharedStore) = makeManager(
            codex: codex,
            cursor: cursor,
            claude: claude,
            claudeCodeAccountStore: accountStore,
            hidden: [.codexCli, .xai, .openRouter, .xai],
            preloadClaudeAccountMetrics: [ClaudeCodeAccount.defaultID: cached]
        )

        await manager.refreshAll()

        XCTAssertEqual(
            manager.claudeCodeAccountMetrics[ClaudeCodeAccount.defaultID]?.sessionLimit?.used,
            23
        )
        sharedStore.flushPendingWrites()
        XCTAssertEqual(
            sharedStore.loadAccountMetrics().first?.metrics.sessionLimit?.used,
            23
        )
    }

    /// #292 phase 2 acceptance: a logged-out secondary profile keeps its
    /// last-known numbers, but its state must say Login required — not the
    /// green band those cached numbers would otherwise produce — while the
    /// healthy default profile beside it is left alone.
    func testLoggedOutSecondaryAccountKeepsCachedNumbersButReportsNeedsLogin() async throws {
        let accountSuite = "UsageDataManagerTests-claude-auth-state-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let accountStore = ClaudeCodeAccountStore(userDefaults: accountDefaults)
        accountStore.addAccount(name: "Work", configDirectory: "/tmp/work-claude")
        let work = try XCTUnwrap(accountStore.enabledAccounts.first { !$0.isDefault })

        let claude = StubClaudeProvider(
            hasAccess: true,
            result: .success(MetricsFixtures.claudeCode(sessionUsedPercent: 41))
        )
        claude.resultsByAccount[work.id] = .failure(StubError.fetchFailed)
        // What the service observed while failing: no usable credential.
        claude.accountAuthStates = [
            ClaudeCodeAccount.defaultID: .connected(.oauth),
            work.id: .needsLogin
        ]
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            claude: claude,
            claudeCodeAccountStore: accountStore,
            hidden: [.codexCli, .xai, .openRouter, .xai],
            preloadClaudeAccountMetrics: [work.id: MetricsFixtures.claudeCode(sessionUsedPercent: 12)]
        )

        await manager.refreshAll()

        XCTAssertEqual(
            manager.claudeCodeAccountMetrics[work.id]?.sessionLimit?.used,
            12,
            "The cached reading must survive so the card can still show numbers"
        )
        XCTAssertEqual(manager.claudeCodeAccountStates[work.id], .needsLogin)
        XCTAssertEqual(manager.claudeCodeAccountStates[ClaudeCodeAccount.defaultID], .connected(.oauth))

        let snapshots = ProviderSnapshotBuilder.snapshots(ProviderSnapshotBuilder.Input(
            metrics: [:],
            claudeAccounts: accountStore.accounts,
            claudeAccountMetrics: manager.claudeCodeAccountMetrics,
            enabledServices: [.claudeCode],
            claudeAccountStates: manager.claudeCodeAccountStates
        ))
        let workCard = try XCTUnwrap(snapshots.first { $0.accountID == work.id })
        XCTAssertEqual(workCard.band, .healthy, "12% used is genuinely healthy — that is the trap")
        XCTAssertEqual(ProviderCardPresentation.statusText(for: workCard), "Login required")
    }

    func testSingleClaudeRefreshPublishesLoggedOutSecondaryAccountState() async throws {
        let accountSuite = "UsageDataManagerTests-single-claude-state-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let accountStore = ClaudeCodeAccountStore(userDefaults: accountDefaults)
        accountStore.addAccount(name: "Work", configDirectory: "/tmp/work-claude")
        let work = try XCTUnwrap(accountStore.enabledAccounts.first { !$0.isDefault })
        let claude = StubClaudeProvider(
            hasAccess: true,
            result: .success(MetricsFixtures.claudeCode(sessionUsedPercent: 41))
        )
        claude.resultsByAccount[work.id] = .failure(StubError.fetchFailed)
        claude.accountAuthStates = [
            ClaudeCodeAccount.defaultID: .connected(.oauth),
            work.id: .needsLogin
        ]
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            claude: claude,
            claudeCodeAccountStore: accountStore,
            hidden: [.codexCli, .xai, .openRouter, .xai],
            preloadClaudeAccountMetrics: [
                work.id: MetricsFixtures.claudeCode(sessionUsedPercent: 12)
            ]
        )

        await manager.refresh(service: .claudeCode)

        XCTAssertEqual(manager.claudeCodeAccountStates[work.id], .needsLogin)
        XCTAssertEqual(
            manager.claudeCodeAccountStates[ClaudeCodeAccount.defaultID],
            .connected(.oauth)
        )
        XCTAssertEqual(
            Set(claude.fetchedAccountIDs),
            [ClaudeCodeAccount.defaultID, work.id],
            "Provider-level refresh must update every enabled Claude account"
        )
    }

    func testAccountClaudeRefreshOnlyFetchesSelectedProfileAndPreservesPeers() async throws {
        let accountSuite = "UsageDataManagerTests-scoped-claude-refresh-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let accountStore = ClaudeCodeAccountStore(userDefaults: accountDefaults)
        accountStore.addAccount(name: "Work", configDirectory: "/tmp/work-claude")
        let work = try XCTUnwrap(accountStore.enabledAccounts.first { !$0.isDefault })
        let claude = StubClaudeProvider(
            hasAccess: true,
            result: .success(MetricsFixtures.claudeCode(sessionUsedPercent: 20))
        )
        claude.resultsByAccount[work.id] = .success(MetricsFixtures.claudeCode(sessionUsedPercent: 80))
        claude.accountAuthStates = [
            ClaudeCodeAccount.defaultID: .connected(.oauth),
            work.id: .connected(.oauth)
        ]
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            claude: claude,
            claudeCodeAccountStore: accountStore,
            hidden: [.codexCli, .xai, .openRouter, .xai]
        )

        await manager.refresh(service: .claudeCode)
        claude.resetFetchLog()
        claude.resultsByAccount[work.id] = .success(MetricsFixtures.claudeCode(sessionUsedPercent: 55))
        claude.accountAuthStates[work.id] = .connected(.cli)

        await manager.refreshClaudeCodeAccount(id: work.id)

        XCTAssertEqual(claude.fetchedAccountIDs, [work.id])
        XCTAssertEqual(claude.refreshTriggers, [.userInitiated])
        XCTAssertEqual(
            manager.claudeCodeAccountMetrics[ClaudeCodeAccount.defaultID]?.sessionLimit?.used,
            20,
            "Refreshing Work must not replace or discard the default profile"
        )
        XCTAssertEqual(manager.claudeCodeAccountMetrics[work.id]?.sessionLimit?.used, 55)
        XCTAssertEqual(manager.claudeCodeAccountStates[ClaudeCodeAccount.defaultID], .connected(.oauth))
        XCTAssertEqual(manager.claudeCodeAccountStates[work.id], .connected(.cli))
    }

    func testAccountClaudeRefreshPublishesSelectedLoginFailureWithoutChangingPeer() async throws {
        let accountSuite = "UsageDataManagerTests-scoped-claude-login-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let accountStore = ClaudeCodeAccountStore(userDefaults: accountDefaults)
        accountStore.addAccount(name: "Work", configDirectory: "/tmp/work-claude")
        let work = try XCTUnwrap(accountStore.enabledAccounts.first { !$0.isDefault })
        let claude = StubClaudeProvider(
            hasAccess: true,
            result: .success(MetricsFixtures.claudeCode(sessionUsedPercent: 20))
        )
        claude.resultsByAccount[work.id] = .success(MetricsFixtures.claudeCode(sessionUsedPercent: 80))
        claude.accountAuthStates = [
            ClaudeCodeAccount.defaultID: .connected(.oauth),
            work.id: .connected(.oauth)
        ]
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            claude: claude,
            claudeCodeAccountStore: accountStore,
            hidden: [.codexCli, .xai, .openRouter, .xai]
        )

        await manager.refresh(service: .claudeCode)
        claude.resetFetchLog()
        claude.resultsByAccount[work.id] = .failure(StubError.fetchFailed)
        claude.accountAuthStates[work.id] = .needsLogin

        await manager.refreshClaudeCodeAccount(id: work.id)

        XCTAssertEqual(claude.fetchedAccountIDs, [work.id])
        XCTAssertEqual(
            manager.claudeCodeAccountMetrics[ClaudeCodeAccount.defaultID]?.sessionLimit?.used,
            20
        )
        XCTAssertEqual(
            manager.claudeCodeAccountMetrics[work.id]?.sessionLimit?.used,
            80,
            "A login failure should retain that profile's last-known usage"
        )
        XCTAssertEqual(manager.claudeCodeAccountStates[ClaudeCodeAccount.defaultID], .connected(.oauth))
        XCTAssertEqual(manager.claudeCodeAccountStates[work.id], .needsLogin)
    }

    func testSingleClaudeRefreshClearsAccountStateWhenEveryAccountIsDisabled() async throws {
        let accountSuite = "UsageDataManagerTests-single-claude-disabled-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let accountStore = ClaudeCodeAccountStore(userDefaults: accountDefaults)
        let claude = StubClaudeProvider(
            hasAccess: true,
            result: .success(MetricsFixtures.claudeCode())
        )
        claude.accountAuthStates = [ClaudeCodeAccount.defaultID: .connected(.oauth)]
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            claude: claude,
            claudeCodeAccountStore: accountStore,
            hidden: [.codexCli, .xai, .openRouter, .xai]
        )
        await manager.refreshAll()
        XCTAssertFalse(manager.claudeCodeAccountStates.isEmpty)

        accountStore.setEnabled(false, for: ClaudeCodeAccount.defaultID)
        await manager.refresh(service: .claudeCode)

        XCTAssertTrue(manager.claudeCodeAccountMetrics.isEmpty)
        XCTAssertTrue(manager.claudeCodeAccountStates.isEmpty)
    }

    func testSingleDisabledClaudeProviderClearsAccountState() async throws {
        let visibilitySuite = "UsageDataManagerTests-single-claude-hidden-\(UUID().uuidString)"
        createdSuiteNames.append(visibilitySuite)
        let visibilityDefaults = try XCTUnwrap(UserDefaults(suiteName: visibilitySuite))
        let visibility = ProviderVisibilityStore(userDefaults: visibilityDefaults)
        let claude = StubClaudeProvider(
            hasAccess: true,
            result: .success(MetricsFixtures.claudeCode())
        )
        claude.accountAuthStates = [ClaudeCodeAccount.defaultID: .connected(.oauth)]
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            claude: claude,
            providerVisibilityStore: visibility,
            hidden: [.codexCli, .xai, .openRouter, .xai]
        )
        await manager.refreshAll()
        XCTAssertFalse(manager.claudeCodeAccountStates.isEmpty)

        visibility.set(.claudeCode, isEnabled: false)
        await manager.refresh(service: .claudeCode)

        XCTAssertTrue(manager.claudeCodeAccountMetrics.isEmpty)
        XCTAssertTrue(manager.claudeCodeAccountStates.isEmpty)
    }

    /// A transient failure with a cached reading is a different story: nothing
    /// is wrong with the login, the numbers are just old.
    func testTransientFailureOverACachedReadingReportsStaleNotNeedsLogin() async throws {
        let accountSuite = "UsageDataManagerTests-claude-stale-state-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let accountStore = ClaudeCodeAccountStore(userDefaults: accountDefaults)
        let cachedAt = MetricsFixtures.referenceDate
        let cached = MetricsFixtures.claudeCode(sessionUsedPercent: 23)
        let claude = StubClaudeProvider(hasAccess: true, result: .failure(StubError.fetchFailed))
        claude.accountAuthStates = [ClaudeCodeAccount.defaultID: .connected(.oauth)]
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            claude: claude,
            claudeCodeAccountStore: accountStore,
            hidden: [.codexCli, .xai, .openRouter, .xai],
            preloadClaudeAccountMetrics: [ClaudeCodeAccount.defaultID: cached]
        )

        await manager.refreshAll()

        guard case .stale(let since, let reason) = manager.claudeCodeAccountStates[ClaudeCodeAccount.defaultID] else {
            return XCTFail("Expected a stale state over the cached reading")
        }
        XCTAssertEqual(since, cachedAt)
        XCTAssertNotNil(reason, "A stale card must say why the refresh failed.")
    }

    func testRefreshAllPreservesSharedClaudeAccountSnapshotOnColdCLICacheFailure() async throws {
        let accountSuite = "UsageDataManagerTests-claude-shared-cache-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let accountStore = ClaudeCodeAccountStore(userDefaults: accountDefaults)
        let cached = MetricsFixtures.claudeCode(sessionUsedPercent: 31)
        let claude = StubClaudeProvider(hasAccess: true, result: .failure(StubError.fetchFailed))
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let snapshot = AccountUsageSnapshot(
            id: ClaudeCodeAccount.defaultID,
            name: ClaudeCodeAccount.defaultName,
            metrics: cached
        )
        let (manager, sharedStore) = makeManager(
            codex: codex,
            cursor: cursor,
            claude: claude,
            claudeCodeAccountStore: accountStore,
            hidden: [.codexCli, .xai, .openRouter, .xai],
            preloadSharedAccountMetrics: [snapshot]
        )

        await manager.refreshAll()

        XCTAssertEqual(
            manager.claudeCodeAccountMetrics[ClaudeCodeAccount.defaultID]?.sessionLimit?.used,
            31
        )
        sharedStore.flushPendingWrites()
        let persisted = try XCTUnwrap(sharedStore.loadAccountMetrics().first)
        XCTAssertEqual(persisted.id, ClaudeCodeAccount.defaultID)
        XCTAssertEqual(persisted.metrics.sessionLimit?.used, 31)
    }
}
