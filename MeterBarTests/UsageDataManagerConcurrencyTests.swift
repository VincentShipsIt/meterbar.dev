import Combine
import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// Providers and accounts are fetched concurrently with deterministic failure attribution.
@MainActor
final class UsageDataManagerConcurrencyTests: UsageDataManagerTestCase {
    // MARK: - Concurrency

    /// A refresh used to walk every account and provider strictly serially, so
    /// a cycle cost the sum of every round trip. `ConcurrencyProbe` fails these
    /// by observing `maxInFlight == 1`; it can never hang a serial build
    /// because its wait is a bounded yield loop.
    func testRefreshAllFetchesEveryEnabledClaudeAccountConcurrently() async throws {
        let accountSuite = "UsageDataManagerTests-claude-concurrency-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let accountStore = ClaudeCodeAccountStore(userDefaults: accountDefaults)
        accountStore.addAccount(name: "Work", configDirectory: "/tmp/claude-work")
        let probe = ConcurrencyProbe(expected: 2)
        let claude = StubClaudeProvider(hasAccess: true, result: .success(MetricsFixtures.claudeCode()))
        claude.probe = probe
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

        XCTAssertEqual(claude.fetchCount, 2)
        XCTAssertEqual(probe.maxInFlight, 2, "both Claude accounts must be in flight at once")
    }

    func testRefreshAllFetchesEveryEnabledCodexAccountConcurrently() async throws {
        let accountSuite = "UsageDataManagerTests-codex-concurrency-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let accountStore = CodexAccountStore(userDefaults: accountDefaults)
        accountStore.addAccount(name: "Work", homeDirectory: "/tmp/codex-work")
        let work = try XCTUnwrap(accountStore.customAccounts.first)
        let provider = MultiAccountCodexProvider(metricsByAccount: [
            CodexAccount.defaultID: MetricsFixtures.codexCli(sessionUsedPercent: 20),
            work.id: MetricsFixtures.codexCli(sessionUsedPercent: 80)
        ])
        let probe = ConcurrencyProbe(expected: 2)
        provider.probe = probe
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: provider,
            cursor: cursor,
            codexAccountStore: accountStore,
            hidden: [.xai, .openRouter, .xai]
        )

        await manager.refreshAll()

        XCTAssertEqual(probe.maxInFlight, 2, "both Codex accounts must be in flight at once")
    }

    func testRefreshAllFetchesEveryEnabledGrokAccountConcurrently() async throws {
        let accountSuite = "UsageDataManagerTests-grok-concurrency-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let accountStore = GrokAccountStore(userDefaults: accountDefaults)
        accountStore.addAccount(name: "Work", homeDirectory: "/tmp/grok-work")
        let work = try XCTUnwrap(accountStore.customAccounts.first)
        let provider = MultiAccountGrokProvider(metricsByAccount: [
            GrokAccount.defaultID: MetricsFixtures.grok(weeklyUsedPercent: 12),
            work.id: MetricsFixtures.grok(weeklyUsedPercent: 34)
        ])
        let probe = ConcurrencyProbe(expected: 2)
        provider.probe = probe
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            grok: provider,
            grokAccountStore: accountStore,
            hidden: [.codexCli, .openRouter]
        )

        await manager.refreshAll()

        XCTAssertEqual(probe.maxInFlight, 2, "both Grok homes must be in flight at once")
    }

    /// The three phases of `refreshAll` — Claude accounts, Codex accounts, the
    /// single-account providers — must overlap with each other too, not just
    /// internally, or the cycle still costs three serial round trips.
    func testRefreshAllOverlapsClaudeCodexAndSimpleProviderFetches() async throws {
        let codexSuite = "UsageDataManagerTests-overlap-codex-\(UUID().uuidString)"
        createdSuiteNames.append(codexSuite)
        let codexDefaults = try XCTUnwrap(UserDefaults(suiteName: codexSuite))
        let codexStore = CodexAccountStore(userDefaults: codexDefaults)
        let probe = ConcurrencyProbe(expected: 3)
        let claude = StubClaudeProvider(hasAccess: true, result: .success(MetricsFixtures.claudeCode()))
        claude.probe = probe
        let codex = MultiAccountCodexProvider(metricsByAccount: [
            CodexAccount.defaultID: MetricsFixtures.codexCli()
        ])
        codex.probe = probe
        let cursor = StubProvider(hasAccess: true, result: .success(MetricsFixtures.cursor()))
        cursor.probe = probe
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            claude: claude,
            codexAccountStore: codexStore,
            hidden: [.openRouter]
        )

        await manager.refreshAll()

        XCTAssertEqual(probe.maxInFlight, 3, "Claude, Codex and simple-provider fetches must overlap")
    }

    /// Concurrency must not scramble attribution: the reported failure is still
    /// the *first enabled account's*, not whichever leg happened to finish
    /// first, so the surfaced reason is stable across runs.
    func testRefreshAllAttributesClaudeFailuresInAccountOrderDespiteConcurrency() async throws {
        XCTAssertNotEqual(
            ServiceSupport.safeErrorMessage(for: ServiceError.parsingError(nil)),
            ServiceSupport.safeErrorMessage(for: StubError.fetchFailed),
            "fixture guard: the two failures must be distinguishable"
        )
        let accountSuite = "UsageDataManagerTests-claude-failure-order-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let accountStore = ClaudeCodeAccountStore(userDefaults: accountDefaults)
        accountStore.addAccount(name: "Work", configDirectory: "/tmp/claude-work")
        let work = try XCTUnwrap(accountStore.customAccounts.first)
        let claude = StubClaudeProvider(hasAccess: true, result: .failure(StubError.fetchFailed))
        claude.resultsByAccount = [
            ClaudeCodeAccount.defaultID: .failure(ServiceError.parsingError(nil)),
            work.id: .failure(StubError.fetchFailed)
        ]
        claude.probe = ConcurrencyProbe(expected: 2)
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            claude: claude,
            claudeCodeAccountStore: accountStore,
            hidden: [.codexCli, .xai, .openRouter, .xai]
        )

        let report = await manager.refreshAll()

        XCTAssertEqual(report.outcome(for: .claudeCode)?.state, .failed)
        XCTAssertEqual(
            report.outcome(for: .claudeCode)?.reason,
            ServiceSupport.safeErrorMessage(for: ServiceError.parsingError(nil)),
            "the first enabled account's failure must win regardless of completion order"
        )
    }

    func testRefreshAllRetainsEveryConcurrentPhaseFailureUnderItsOwnScope() async throws {
        let (manager, _) = try makeAllPhasesFailingManager(
            claudeResult: .failure(TaggedError(tag: "claude")),
            codexResult: .failure(TaggedError(tag: "codex"))
        )
        await manager.refreshAll()
        XCTAssertEqual(manager.refreshFailures.count, 3)
        XCTAssertEqual((manager.refreshFailures[ProviderAccount(
            service: .claudeCode, scope: .account(AccountID(ClaudeCodeAccount.defaultID))
        )] as? TaggedError)?.tag, "claude")
        XCTAssertEqual((manager.refreshFailures[ProviderAccount(
            service: .codexCli, scope: .account(AccountID(CodexAccount.defaultID))
        )] as? TaggedError)?.tag, "codex")
        XCTAssertEqual((manager.refreshFailures[ProviderAccount(
            service: .xai, scope: .providerWide
        )] as? TaggedError)?.tag, "simple")
    }

    func testHealthyAccountDoesNotHideOtherProviderFailures() async throws {
        let (manager, _) = try makeAllPhasesFailingManager(
            claudeResult: .success(MetricsFixtures.claudeCode()),
            codexResult: .failure(TaggedError(tag: "codex"))
        )
        await manager.refreshAll()
        XCTAssertEqual(manager.refreshFailures.count, 2)
        XCTAssertNil(manager.refreshFailures[ProviderAccount(
            service: .claudeCode, scope: .account(AccountID(ClaudeCodeAccount.defaultID))
        )])
        XCTAssertEqual((manager.refreshFailures[ProviderAccount(
            service: .codexCli, scope: .account(AccountID(CodexAccount.defaultID))
        )] as? TaggedError)?.tag, "codex")
    }
}
