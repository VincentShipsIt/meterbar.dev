import Combine
import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// Reset-credit refreshes, including races with a concurrent full refresh.
@MainActor
final class UsageDataManagerResetCreditTests: UsageDataManagerTestCase {
    // MARK: - Concurrency

    func testResetRefreshCommitsHealthyQuotaAndStillRejectsMalformedBlockingWindows() {
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(codex: codex, cursor: cursor)
        for service in [ServiceType.codexCli, .xai] {
            for malformedBlocking in [false, true] {
                let refreshed = UsageMetrics(
                    service: service,
                    weeklyLimit: UsageLimit(used: malformedBlocking ? -1 : 20, total: 100, resetTime: nil),
                    codeReviewLimit: UsageLimit(used: -1, total: 100, resetTime: nil),
                    additionalLimits: [UsageLimit(used: .nan, total: 100, resetTime: nil)]
                )
                let id = service == .codexCli ? CodexAccount.defaultID : GrokAccount.defaultID
                let accepted = service == .codexCli
                    ? manager.applyCodexResetCreditRefresh(refreshed, accountID: id)
                    : manager.applyGrokResetCreditRefresh(refreshed, accountID: id)
                XCTAssertEqual(accepted, !malformedBlocking)
                let cached = service == .codexCli ? manager.codexAccountMetrics[id] : manager.grokAccountMetrics[id]
                XCTAssertEqual(cached?.weeklyLimit?.used, 20)
                let store = CodexResetCreditConsumptionStore()
                let profile = CodexResetCreditConsumptionStore.Profile(service: service, id: id)
                let notice = ProviderCardResetCreditOutcome.recordRedemption(
                    profile: profile, accepted: accepted, refreshError: nil, store: store
                )
                XCTAssertEqual(store.hasPendingConsumption(profile: profile, snapshotUpdatedAt: nil), malformedBlocking)
                if malformedBlocking {
                    XCTAssertEqual(notice?.title, ProviderCardResetCreditOutcome.partialSuccessTitle)
                    XCTAssertEqual(notice?.message?.contains("Do not retry"), true)
                } else {
                    XCTAssertNil(notice)
                }
            }
        }
    }

    func testResetRefreshClearsOnlyTheRedeemedAccountFailure() async throws {
        let (manager, _) = try makeAllPhasesFailingManager(
            claudeResult: .failure(TaggedError(tag: "claude")),
            codexResult: .failure(TaggedError(tag: "codex"))
        )
        await manager.refreshAll()
        manager.applyCodexResetCreditRefresh(MetricsFixtures.codexCli(), accountID: CodexAccount.defaultID)
        XCTAssertNil(manager.refreshFailures[ProviderAccount(
            service: .codexCli, scope: .account(AccountID(CodexAccount.defaultID))
        )])
        XCTAssertEqual(manager.refreshFailures.count, 2)
    }

    func testApplyResetCreditRefreshPublishesAccountAndSharedMetrics() {
        let codex = StubProvider(hasAccess: true, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, sharedStore) = makeManager(codex: codex, cursor: cursor)
        let refreshed = MetricsFixtures.codexCli(sessionUsedPercent: 0, resetCreditsAvailable: 0)

        manager.applyCodexResetCreditRefresh(refreshed, accountID: CodexAccount.defaultID)

        XCTAssertEqual(manager.codexAccountMetrics[CodexAccount.defaultID]?.resetCreditsAvailable, 0)
        XCTAssertEqual(manager.metrics[.codexCli]?.sessionLimit?.used, 0)
        sharedStore.flushPendingWrites()
        XCTAssertEqual(sharedStore.loadMetrics()[.codexCli]?.resetCreditsAvailable, 0)
    }

    /// Redemption is scoped to the card that acted: refreshing one Codex profile
    /// must leave every other profile's cached metrics exactly as they were.
    func testApplyResetCreditRefreshOnlyTouchesTheRedeemingAccount() async throws {
        let accountSuite = "UsageDataManagerTests-reset-credit-scope-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let accountStore = CodexAccountStore(userDefaults: accountDefaults)
        accountStore.addAccount(name: "Work", homeDirectory: "/tmp/codex-work")
        let work = try XCTUnwrap(accountStore.customAccounts.first)
        let provider = MultiAccountCodexProvider(metricsByAccount: [
            CodexAccount.defaultID: MetricsFixtures.codexCli(sessionUsedPercent: 20, resetCreditsAvailable: 2),
            work.id: MetricsFixtures.codexCli(sessionUsedPercent: 100, resetCreditsAvailable: 2)
        ])
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: provider,
            cursor: cursor,
            codexAccountStore: accountStore
        )

        await manager.refreshAll()
        manager.applyCodexResetCreditRefresh(
            MetricsFixtures.codexCli(sessionUsedPercent: 0, resetCreditsAvailable: 1),
            accountID: work.id
        )

        XCTAssertEqual(manager.codexAccountMetrics[work.id]?.sessionLimit?.used, 0)
        XCTAssertEqual(manager.codexAccountMetrics[work.id]?.resetCreditsAvailable, 1)
        XCTAssertEqual(manager.codexAccountMetrics[CodexAccount.defaultID]?.sessionLimit?.used, 20)
        XCTAssertEqual(manager.codexAccountMetrics[CodexAccount.defaultID]?.resetCreditsAvailable, 2)
    }

    // MARK: - Reset-credit vs. concurrent full-refresh race (#546)

    func testRedirectDuringFetchDiscardsPreviousCodexAndGrokCredentials() async throws {
        let suite = "UsageDataManagerTests-redirect-\(UUID().uuidString)"
        createdSuiteNames.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let codexAccounts = CodexAccountStore(userDefaults: defaults)
        let grokAccounts = GrokAccountStore(userDefaults: defaults)
        let codexID = CodexAccount.defaultID
        grokAccounts.addAccount(name: "Work", homeDirectory: "/a")
        let grokID = try XCTUnwrap(grokAccounts.customAccounts.first?.id)
        codexAccounts.updateAccount(id: codexID, name: "Work", homeDirectory: "/a")
        codexAccounts.updateAccount(id: codexID, name: "Work", homeDirectory: "/b")
        grokAccounts.updateAccount(id: grokID, name: "Work", homeDirectory: "/b")

        let codex = StubProvider(hasAccess: true, result: .success(MetricsFixtures.codexCli(resetCreditsAvailable: 1)))
        let grok = MultiAccountGrokProvider(metricsByAccount: [grokID: MetricsFixtures.grok()])
        let (manager, _) = makeManager(
            codex: codex,
            cursor: StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor())),
            grok: grok,
            codexAccountStore: codexAccounts,
            grokAccountStore: grokAccounts
        )
        let codexStarted = fetchStartSignal("Codex fetching B")
        let grokStarted = fetchStartSignal("Grok fetching B")
        codex.fetchStarted = codexStarted
        grok.fetchStarted = grokStarted
        codex.suspendsFetch = true
        grok.suspendsFetch = true
        let refresh = Task { await manager.refreshAll() }
        await fulfillment(of: [codexStarted, grokStarted], timeout: 10)
        codexAccounts.updateAccount(id: codexID, name: "Work", homeDirectory: "/a")
        grokAccounts.updateAccount(id: grokID, name: "Work", homeDirectory: "/a")
        codex.resumeFetch()
        grok.resumeFetch()
        _ = await refresh.value

        XCTAssertNil(manager.codexAccountMetrics[codexID])
        XCTAssertNil(manager.grokAccountMetrics[grokID])
        XCTAssertNil(manager.metrics[.codexCli])
        XCTAssertNil(manager.metrics[.xai])

        _ = await manager.refreshAll()
        XCTAssertEqual(manager.codexAccountMetrics[codexID]?.resetCreditsAvailable, 1)
        XCTAssertEqual(manager.grokAccountMetrics[grokID]?.resetCreditsAvailable, 1)
    }

    /// A full refresh that started *before* a reset-credit redemption but
    /// commits *after* it used to win: `codexAccountMetrics = result.metrics`
    /// was a whole-dictionary replace, so the refresh's pre-redemption
    /// snapshot silently overwrote the correct post-redemption numbers the
    /// instant it landed — resurrecting a spent credit and reverting the
    /// usage the redemption had just cleared. `cursor.suspendsFetch` is the
    /// harness that already exists for exactly this shape of race
    /// (`testRefreshAllSkipsOverlappingCycle`); it was simply never pointed
    /// at the Codex account phase, which is why this went uncaught.
    func testApplyCodexResetCreditRefreshSurvivesAConcurrentFullRefreshThatCommitsAfterIt() async {
        let staleMetrics = MetricsFixtures.codexCli(sessionUsedPercent: 80, resetCreditsAvailable: 1)
        let codex = StubProvider(hasAccess: true, result: .success(staleMetrics))
        codex.suspendsFetch = true
        let codexFetchStarted = fetchStartSignal("codex fetch reached")
        codex.fetchStarted = codexFetchStarted
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, sharedStore) = makeManager(codex: codex, cursor: cursor)

        // Start a refresh and let it suspend inside the Codex fetch, exactly
        // as if the timer's poll began before the user redeemed a credit.
        let refreshTask = Task { await manager.refreshAll() }
        await waitForFetchStart(codexFetchStarted)
        guard codex.fetchCount == 1, manager.isLoading else {
            codex.resumeFetch()
            _ = await refreshTask.value
            return XCTFail("the refresh should be suspended inside the Codex fetch")
        }

        // While that refresh is still in flight, the user's redemption
        // finishes and applies the authoritative post-redemption numbers.
        let redeemed = MetricsFixtures.codexCli(sessionUsedPercent: 0, resetCreditsAvailable: 0)
        manager.applyCodexResetCreditRefresh(redeemed, accountID: CodexAccount.defaultID)
        XCTAssertEqual(manager.codexAccountMetrics[CodexAccount.defaultID]?.resetCreditsAvailable, 0)

        // The suspended refresh now completes and commits its stale,
        // pre-redemption snapshot. It must not resurrect the spent credit.
        codex.resumeFetch()
        _ = await refreshTask.value

        XCTAssertEqual(manager.codexAccountMetrics[CodexAccount.defaultID]?.resetCreditsAvailable, 0)
        XCTAssertEqual(manager.codexAccountMetrics[CodexAccount.defaultID]?.sessionLimit?.used, 0)
        XCTAssertEqual(manager.metrics[.codexCli]?.resetCreditsAvailable, 0)
        XCTAssertEqual(manager.metrics[.codexCli]?.sessionLimit?.used, 0)

        // The widget/CLI cache must agree, since a stale commit there would
        // re-offer the credit just as badly as a stale in-memory value would.
        sharedStore.flushPendingWrites()
        XCTAssertEqual(sharedStore.loadMetrics()[.codexCli]?.resetCreditsAvailable, 0)
    }

    func testStatusItemRefreshStreamObservesProviderAndEveryAccountProjection() {
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(codex: codex, cursor: cursor)
        var events = 0
        let subscription = StatusItemRefreshTrigger.publisher(dataManager: manager).sink { events += 1 }
        defer { subscription.cancel() }
        let id = UUID()
        let updates: [() -> Void] = [
            { manager.metrics[.codexCli] = MetricsFixtures.codexCli() },
            { manager.claudeCodeAccountMetrics[id] = MetricsFixtures.claudeCode() },
            { manager.codexAccountMetrics[id] = MetricsFixtures.codexCli() },
            { manager.grokAccountMetrics[id] = MetricsFixtures.grok() },
            { manager.openRouterAccountMetrics[id] = UsageMetrics(service: .openRouter) },
        ]
        for update in updates {
            let previous = events
            update()
            XCTAssertGreaterThan(events, previous, "Every changed cache scope must refresh the menu bar")
        }
    }

    func testPendingRefreshKeepsThePreviousAccountFailureUntilItCompletes() async {
        let codex = StubProvider(hasAccess: true, result: .failure(StubError.fetchFailed))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(codex: codex, cursor: cursor)
        await manager.refreshAll()
        let account = ProviderAccount(service: .codexCli, scope: .account(AccountID(CodexAccount.defaultID)))
        XCTAssertNotNil(manager.refreshFailures[account])
        codex.result = .success(MetricsFixtures.codexCli())
        codex.suspendsFetch = true
        let started = fetchStartSignal("second Codex fetch reached")
        codex.fetchStarted = started
        let task = Task { await manager.refreshAll() }
        await waitForFetchStart(started)
        guard codex.fetchCount == 2, manager.isLoading else {
            codex.resumeFetch()
            _ = await task.value
            return XCTFail("The second fetch must be suspended before checking its pending failure")
        }
        XCTAssertNotNil(manager.refreshFailures[account], "Pending is not a successful refresh")
        codex.resumeFetch()
        _ = await task.value
        XCTAssertNil(manager.refreshFailures[account])
    }

    func testDelayedFailureCannotResurrectTheRedeemedAccountsError() async {
        let codex = StubProvider(hasAccess: true, result: .failure(StubError.fetchFailed))
        codex.suspendsFetch = true
        let started = fetchStartSignal("failing Codex fetch reached")
        codex.fetchStarted = started
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(codex: codex, cursor: cursor)
        let task = Task { await manager.refreshAll() }
        await waitForFetchStart(started)
        guard codex.fetchCount == 1, manager.isLoading else {
            codex.resumeFetch()
            _ = await task.value
            return XCTFail("The failing fetch must be suspended before applying the reset")
        }
        manager.applyCodexResetCreditRefresh(
            MetricsFixtures.codexCli(sessionUsedPercent: 0, resetCreditsAvailable: 0),
            accountID: CodexAccount.defaultID
        )
        codex.resumeFetch()
        _ = await task.value
        XCTAssertEqual(manager.codexAccountMetrics[CodexAccount.defaultID]?.resetCreditsAvailable, 0)
        XCTAssertNil(manager.refreshFailures[ProviderAccount(
            service: .codexCli, scope: .account(AccountID(CodexAccount.defaultID))
        )])
        XCTAssertTrue(manager.accountFailures(for: .codexCli).isEmpty)
    }

    func testWrongProviderResponseCannotEnterAnAccountsCache() async {
        let codex = StubProvider(hasAccess: true, result: .success(MetricsFixtures.claudeCode()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(codex: codex, cursor: cursor)
        let report = await manager.refreshAll()
        XCTAssertEqual(report.outcome(for: .codexCli)?.state, .failed)
        XCTAssertTrue(manager.codexAccountMetrics.isEmpty)
        XCTAssertNotNil(manager.refreshFailures[ProviderAccount(
            service: .codexCli, scope: .account(AccountID(CodexAccount.defaultID))
        )])
    }

    /// Same race, on the Grok path: `applyGrokResetCreditRefresh` and the
    /// Grok phase's whole-dictionary replace share the identical bug.
    func testApplyGrokResetCreditRefreshSurvivesAConcurrentFullRefreshThatCommitsAfterIt() async throws {
        let accountSuite = "UsageDataManagerTests-grok-reset-credit-race-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let accountStore = GrokAccountStore(userDefaults: accountDefaults)
        let staleMetrics = MetricsFixtures.grok(weeklyUsedPercent: 80)
        let grok = MultiAccountGrokProvider(metricsByAccount: [GrokAccount.defaultID: staleMetrics])
        grok.suspendsFetch = true
        let grokFetchStarted = fetchStartSignal("grok fetch reached")
        grok.fetchStarted = grokFetchStarted
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, sharedStore) = makeManager(
            codex: codex,
            cursor: cursor,
            grok: grok,
            grokAccountStore: accountStore
        )

        let refreshTask = Task { await manager.refreshAll() }
        await waitForFetchStart(grokFetchStarted)
        guard grok.fetchCount == 1, manager.isLoading else {
            grok.resumeFetch()
            _ = await refreshTask.value
            return XCTFail("the refresh should be suspended inside the Grok fetch")
        }

        // `MetricsFixtures.grok` hardcodes `resetCreditsAvailable: 1`, so the
        // post-redemption fixture is built by hand here to show the spent
        // credit going to zero, matching what a real redemption reports.
        let redeemed = UsageMetrics(
            service: .xai,
            weeklyLimit: UsageLimit(
                used: 0,
                total: 100,
                resetTime: MetricsFixtures.referenceDate.addingTimeInterval(7 * 24 * 3_600),
                windowSeconds: 7 * 24 * 3_600
            ),
            extraUsage: ExtraUsageStatus(state: .on, detail: "$10.00 credits"),
            resetCreditsAvailable: 0,
            lastUpdated: MetricsFixtures.referenceDate
        )
        manager.applyGrokResetCreditRefresh(redeemed, accountID: GrokAccount.defaultID)
        XCTAssertEqual(manager.grokAccountMetrics[GrokAccount.defaultID]?.resetCreditsAvailable, 0)

        grok.resumeFetch()
        _ = await refreshTask.value

        XCTAssertEqual(manager.grokAccountMetrics[GrokAccount.defaultID]?.resetCreditsAvailable, 0)
        XCTAssertEqual(manager.grokAccountMetrics[GrokAccount.defaultID]?.weeklyLimit?.used, 0)
        XCTAssertEqual(manager.metrics[.xai]?.resetCreditsAvailable, 0)
        sharedStore.flushPendingWrites()
        XCTAssertEqual(sharedStore.loadMetrics()[.xai]?.resetCreditsAvailable, 0)
    }
}
