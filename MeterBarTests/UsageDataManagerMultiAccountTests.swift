import Combine
import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// Codex and Grok account fan-out, isolation and per-account caches.
@MainActor
final class UsageDataManagerMultiAccountTests: UsageDataManagerTestCase {
    // MARK: - Demo mode

    func testRefreshAllPreservesFailedCodexAccountFromSharedSnapshotOnColdCLICache() async throws {
        let accountSuite = "UsageDataManagerTests-codex-shared-cache-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let accountStore = CodexAccountStore(userDefaults: accountDefaults)
        accountStore.addAccount(name: "Work", homeDirectory: "/tmp/codex-work")
        let work = try XCTUnwrap(accountStore.customAccounts.first)
        let provider = MultiAccountCodexProvider(metricsByAccount: [
            CodexAccount.defaultID: MetricsFixtures.codexCli(sessionUsedPercent: 20),
            work.id: MetricsFixtures.codexCli(sessionUsedPercent: 80),
        ])
        provider.failingAccountIDs = [work.id]
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let sharedSnapshots = [
            AccountUsageSnapshot(
                id: CodexAccount.defaultID,
                name: CodexAccount.defaultName,
                metrics: MetricsFixtures.codexCli(sessionUsedPercent: 15)
            ),
            AccountUsageSnapshot(
                id: work.id,
                name: "Work",
                metrics: MetricsFixtures.codexCli(sessionUsedPercent: 75)
            ),
        ]
        let (manager, sharedStore) = makeManager(
            codex: provider,
            cursor: cursor,
            codexAccountStore: accountStore,
            preloadSharedAccountMetrics: sharedSnapshots
        )

        await manager.refreshAll()

        XCTAssertEqual(manager.codexAccountMetrics[CodexAccount.defaultID]?.sessionLimit?.used, 20)
        XCTAssertEqual(manager.codexAccountMetrics[work.id]?.sessionLimit?.used, 75)
        sharedStore.flushPendingWrites()
        let persisted = Dictionary(
            uniqueKeysWithValues: sharedStore.loadAccountMetrics().map { ($0.id, $0.metrics) }
        )
        XCTAssertEqual(persisted[CodexAccount.defaultID]?.sessionLimit?.used, 20)
        XCTAssertEqual(persisted[work.id]?.sessionLimit?.used, 75)
    }

    // MARK: - Refresh generation

    func testRefreshAllFetchesIndependentCodexAccountsAndBridgesLabels() async throws {
        let accountSuite = "UsageDataManagerTests-accounts-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let accountStore = CodexAccountStore(userDefaults: accountDefaults)
        accountStore.addAccount(name: "Work", homeDirectory: "/tmp/codex-work")
        let work = try XCTUnwrap(accountStore.customAccounts.first)
        let provider = MultiAccountCodexProvider(metricsByAccount: [
            CodexAccount.defaultID: MetricsFixtures.codexCli(sessionUsedPercent: 20),
            work.id: MetricsFixtures.codexCli(sessionUsedPercent: 80)
        ])
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, sharedStore) = makeManager(
            codex: provider,
            cursor: cursor,
            codexAccountStore: accountStore
        )

        await manager.refreshAll()

        XCTAssertEqual(manager.codexAccountMetrics[CodexAccount.defaultID]?.sessionLimit?.used, 20)
        XCTAssertEqual(manager.codexAccountMetrics[work.id]?.sessionLimit?.used, 80)
        XCTAssertEqual(manager.metrics[.codexCli]?.sessionLimit?.used, 20)
        sharedStore.flushPendingWrites()
        XCTAssertEqual(sharedStore.loadAccountMetrics().map(\.name), [CodexAccount.defaultName, "Work"])
    }

    func testRefreshAllFansOutGrokAccountsAndIsolatesOneProfileFailure() async throws {
        let accountSuite = "UsageDataManagerTests-grok-accounts-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let accountStore = GrokAccountStore(userDefaults: accountDefaults)
        accountStore.addAccount(name: "Work", homeDirectory: "/tmp/grok-work")
        let work = try XCTUnwrap(accountStore.customAccounts.first)
        let provider = MultiAccountGrokProvider(metricsByAccount: [
            GrokAccount.defaultID: MetricsFixtures.grok(weeklyUsedPercent: 18),
            work.id: MetricsFixtures.grok(weeklyUsedPercent: 88)
        ])
        provider.failingAccountIDs = [work.id]
        let cachedWork = MetricsFixtures.grok(weeklyUsedPercent: 67)
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, sharedStore) = makeManager(
            codex: codex,
            cursor: cursor,
            grok: provider,
            grokAccountStore: accountStore,
            hidden: [.codexCli, .openRouter],
            preloadGrokAccountMetrics: [work.id: cachedWork]
        )

        let report = await manager.refreshAll()

        XCTAssertEqual(manager.grokAccountMetrics[GrokAccount.defaultID]?.weeklyLimit?.used, 18)
        XCTAssertEqual(manager.grokAccountMetrics[work.id]?.weeklyLimit?.used, 67)
        XCTAssertEqual(manager.metrics[.xai]?.weeklyLimit?.used, 18)
        XCTAssertEqual(report.outcome(for: .xai)?.state, .refreshed)
        sharedStore.flushPendingWrites()
        let grokSnapshots = sharedStore.loadAccountMetrics().filter { $0.metrics.service == .xai }
        XCTAssertEqual(grokSnapshots.map(\.name), [GrokAccount.defaultName, "Work"])
    }

    // MARK: - Concurrency

    func testRefreshAllExcludesDisabledCodexAccountsFromMetricsAndWidgetData() async throws {
        let accountSuite = "UsageDataManagerTests-disabled-accounts-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let accountStore = CodexAccountStore(userDefaults: accountDefaults)
        accountStore.addAccount(name: "Work", homeDirectory: "/tmp/codex-work")
        let work = try XCTUnwrap(accountStore.customAccounts.first)
        accountStore.setEnabled(false, for: work.id)
        let provider = MultiAccountCodexProvider(metricsByAccount: [
            CodexAccount.defaultID: MetricsFixtures.codexCli(sessionUsedPercent: 20),
            work.id: MetricsFixtures.codexCli(sessionUsedPercent: 80)
        ])
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, sharedStore) = makeManager(
            codex: provider,
            cursor: cursor,
            codexAccountStore: accountStore
        )

        await manager.refreshAll()

        XCTAssertEqual(Set(manager.codexAccountMetrics.keys), [CodexAccount.defaultID])
        XCTAssertEqual(manager.metrics[.codexCli]?.sessionLimit?.used, 20)
        sharedStore.flushPendingWrites()
        XCTAssertEqual(sharedStore.loadAccountMetrics().map(\.id), [CodexAccount.defaultID])
    }

    func testRefreshAllRetainsAndRefreshesTheOnlyEnabledCodexAccount() async throws {
        let accountSuite = "UsageDataManagerTests-last-enabled-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let accountStore = CodexAccountStore(userDefaults: accountDefaults)
        let staleMetrics = MetricsFixtures.codexCli(sessionUsedPercent: 80)
        let freshMetrics = MetricsFixtures.codexCli(sessionUsedPercent: 20)
        let provider = MultiAccountCodexProvider(metricsByAccount: [CodexAccount.defaultID: freshMetrics])
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, sharedStore) = makeManager(
            codex: provider,
            cursor: cursor,
            codexAccountStore: accountStore,
            preload: [.codexCli: staleMetrics]
        )

        XCTAssertEqual(
            accountStore.setEnabled(false, for: CodexAccount.defaultID),
            .rejectedLastEnabledAccount
        )
        await manager.refreshAll()

        XCTAssertEqual(manager.metrics[.codexCli]?.sessionLimit?.used, 20)
        XCTAssertEqual(manager.codexAccountMetrics[CodexAccount.defaultID]?.sessionLimit?.used, 20)
        sharedStore.flushPendingWrites()
        XCTAssertEqual(sharedStore.loadMetrics()[.codexCli]?.sessionLimit?.used, 20)
        XCTAssertEqual(sharedStore.loadAccountMetrics().map(\.id), [CodexAccount.defaultID])
    }

    func testRefreshAllDoesNotMoveAggregateMetricsBetweenCodexProfiles() async throws {
        let accountSuite = "UsageDataManagerTests-profile-switch-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let accountStore = CodexAccountStore(userDefaults: accountDefaults)
        accountStore.addAccount(name: "Work", homeDirectory: "/tmp/codex-work")
        let work = try XCTUnwrap(accountStore.customAccounts.first)
        accountStore.setEnabled(false, for: CodexAccount.defaultID)
        let workMetrics = MetricsFixtures.codexCli(sessionUsedPercent: 80)
        let provider = MultiAccountCodexProvider(metricsByAccount: [work.id: workMetrics])
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, sharedStore) = makeManager(
            codex: provider,
            cursor: cursor,
            codexAccountStore: accountStore
        )

        await manager.refreshAll()
        XCTAssertEqual(manager.metrics[.codexCli]?.sessionLimit?.used, 80)

        accountStore.setEnabled(true, for: CodexAccount.defaultID)
        accountStore.setEnabled(false, for: work.id)
        await manager.refreshAll()

        XCTAssertNil(manager.metrics[.codexCli])
        XCTAssertTrue(manager.codexAccountMetrics.isEmpty)
        sharedStore.flushPendingWrites()
        XCTAssertNil(sharedStore.loadMetrics()[.codexCli])
        XCTAssertTrue(sharedStore.loadAccountMetrics().isEmpty)
    }

    func testRefreshAllClearsCachedCodexMetricsWhenAccountLosesAccess() async {
        let initialMetrics = MetricsFixtures.codexCli(sessionUsedPercent: 80)
        let provider = MultiAccountCodexProvider(metricsByAccount: [CodexAccount.defaultID: initialMetrics])
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, sharedStore) = makeManager(codex: provider, cursor: cursor)

        await manager.refreshAll()
        XCTAssertEqual(manager.codexAccountMetrics[CodexAccount.defaultID]?.sessionLimit?.used, 80)

        provider.metricsByAccount = [:]
        await manager.refreshAll()

        XCTAssertNil(manager.metrics[.codexCli])
        XCTAssertTrue(manager.codexAccountMetrics.isEmpty)
        sharedStore.flushPendingWrites()
        XCTAssertNil(sharedStore.loadMetrics()[.codexCli])
        XCTAssertTrue(sharedStore.loadAccountMetrics().isEmpty)
    }

    func testRefreshAllKeepsTransientCodexFailureCacheScopedToItsAccount() async throws {
        let accountSuite = "UsageDataManagerTests-transient-failure-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let accountStore = CodexAccountStore(userDefaults: accountDefaults)
        accountStore.addAccount(name: "Work", homeDirectory: "/tmp/codex-work")
        let work = try XCTUnwrap(accountStore.customAccounts.first)
        let provider = MultiAccountCodexProvider(metricsByAccount: [
            CodexAccount.defaultID: MetricsFixtures.codexCli(sessionUsedPercent: 20),
            work.id: MetricsFixtures.codexCli(sessionUsedPercent: 80)
        ])
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: provider,
            cursor: cursor,
            codexAccountStore: accountStore
        )

        await manager.refreshAll()
        provider.failingAccountIDs = [CodexAccount.defaultID]
        provider.metricsByAccount[work.id] = MetricsFixtures.codexCli(sessionUsedPercent: 90)
        await manager.refreshAll()

        XCTAssertEqual(manager.codexAccountMetrics[CodexAccount.defaultID]?.sessionLimit?.used, 20)
        XCTAssertEqual(manager.codexAccountMetrics[work.id]?.sessionLimit?.used, 90)
        XCTAssertEqual(manager.metrics[.codexCli]?.sessionLimit?.used, 20)
    }
}
