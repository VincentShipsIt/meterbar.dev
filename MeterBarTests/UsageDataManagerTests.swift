import Combine
import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// Orchestration coverage for `UsageDataManager.refreshAll` / `refresh(service:)`
/// — merge, graceful degradation on fetch failure, disabled-provider handling —
/// driven through the provider seam so no network or local credentials are
/// touched. Most scenarios hide Claude Code; focused coverage injects its
/// account-aware provider seam directly.
@MainActor
final class UsageDataManagerTests: UsageDataManagerTestCase {
    private func refreshRecordingUsage(in store: ProviderUsageLedgerStore) async -> StubProvider {
        let cursor = StubProvider(hasAccess: true, result: .success(MetricsFixtures.cursor()))
        cursor.latestUsageObservation = ProviderUsageObservation(
            provider: .xai,
            unit: .usd,
            runningTotal: 10,
            startsNewSeries: true,
            observedAt: Date()
        )
        let (manager, _) = makeManager(
            codex: StubProvider(hasAccess: false, result: .failure(StubError.fetchFailed)),
            cursor: cursor,
            enabling: [.xai],
            usageLedgerStore: store
        )
        _ = await manager.refreshAll()
        return cursor
    }

    // MARK: - Usage ledger

    func testProviderIsToldWhenItsObservationIsPersisted() async {
        let store = ProviderUsageLedgerStore(directory: tempDirectory.appendingPathComponent("ledger"))

        let cursor = await refreshRecordingUsage(in: store)

        XCTAssertEqual(store.load().entries.map(\.lastObservedTotal), [10])
        XCTAssertEqual(cursor.persistedObservations, [cursor.latestUsageObservation])
    }

    func testProviderIsNotToldWhenTheLedgerCannotBeSaved() async throws {
        let blocker = tempDirectory.appendingPathComponent("not-a-directory")
        try Data().write(to: blocker)

        let cursor = await refreshRecordingUsage(in: ProviderUsageLedgerStore(directory: blocker))

        XCTAssertEqual(cursor.fetchCount, 1)
        XCTAssertEqual(cursor.persistedObservations, [])
    }

    // MARK: - Demo mode

    func testDemoModePublishesSyntheticMetricsAndNeverWritesTheSharedStore() async {
        let codex = StubProvider(hasAccess: true, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .success(MetricsFixtures.cursor()))
        let (manager, sharedStore) = makeManager(codex: codex, cursor: cursor, demoMode: true)

        // Publishes the synthetic fixture rather than any real/cached account data.
        let expected = DemoData.metrics()
        XCTAssertEqual(Set(manager.metrics.keys), Set(expected.keys))
        XCTAssertEqual(manager.metrics[.codexCli]?.weeklyLimit?.used, 82)
        XCTAssertEqual(manager.metrics[.claudeCode]?.modelLimitLabel, "Fable")

        // The widget/CLI cache lives in a separate process; demo mode must never
        // clobber the real user's on-disk metrics.
        sharedStore.flushPendingWrites()
        XCTAssertTrue(sharedStore.loadMetrics().isEmpty)

        // Refreshing is a no-op that reports every provider as skipped-for-demo,
        // and still leaves the shared cache untouched.
        let report = await manager.refreshAll()
        XCTAssertEqual(report.outcome(for: .codexCli)?.state, .skipped)
        XCTAssertEqual(report.outcome(for: .xai)?.state, .skipped)
        sharedStore.flushPendingWrites()
        XCTAssertTrue(sharedStore.loadMetrics().isEmpty)
    }

    func testRefreshRecordsSuccessAndFailureHealth() async {
        let healthSuite = "UsageDataManagerHealthTests-\(UUID().uuidString)"
        createdSuiteNames.append(healthSuite)
        guard let healthDefaults = UserDefaults(suiteName: healthSuite) else {
            return XCTFail("Unable to create isolated health defaults")
        }
        let health = ProviderParseHealthStore(userDefaults: healthDefaults)
        let codex = StubProvider(hasAccess: true, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .failure(ServiceError.parsingError(nil)))
        let (manager, _) = makeManager(codex: codex, cursor: cursor, parseHealthStore: health)

        let report = await manager.refreshAll()

        XCTAssertEqual(health.records[.codexCli]?.consecutiveFailures, 0)
        XCTAssertEqual(health.records[.xai]?.consecutiveFailures, 1)
        XCTAssertTrue(health.records[.xai]?.lastFailureWasShapeMismatch ?? false)
        XCTAssertEqual(report.outcome(for: .codexCli)?.state, .refreshed)
        XCTAssertEqual(report.outcome(for: .xai)?.state, .failed)
    }

    func testRefreshAllMergesBothEnabledProviders() async {
        let codex = StubProvider(hasAccess: true, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .success(MetricsFixtures.cursor()))
        let (manager, sharedStore) = makeManager(codex: codex, cursor: cursor)

        await manager.refreshAll()

        XCTAssertEqual(Set(manager.metrics.keys), [.codexCli, .xai])
        XCTAssertEqual(manager.metrics[.codexCli]?.resetCreditsAvailable, 2)
        XCTAssertFalse(manager.isLoading)

        // The merged snapshot is mirrored to the App Group file for the widget.
        sharedStore.flushPendingWrites()
        XCTAssertEqual(Set(sharedStore.loadMetrics().keys), [.codexCli, .xai])
    }

    func testKimiCodeIsOffUntilEnabledAndThenRefreshesLikeAnyProvider() async {
        let codex = StubProvider(hasAccess: true, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .success(MetricsFixtures.cursor()))
        let kimi = StubProvider(hasAccess: true, result: .success(MetricsFixtures.kimiCode()))
        let (manager, _) = makeManager(codex: codex, cursor: cursor, kimi: kimi)

        let offReport = await manager.refreshAll()
        XCTAssertNil(manager.metrics[.kimiCode], "opt-in providers stay off until the user enables them")
        XCTAssertEqual(kimi.fetchCount, 0)
        XCTAssertEqual(offReport.outcome(for: .kimiCode)?.state, .skipped)
    }

    func testEnabledKimiCodeIsFetchedMirroredAndSurvivesAFailedRefresh() async {
        let codex = StubProvider(hasAccess: true, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .success(MetricsFixtures.cursor()))
        let kimi = StubProvider(hasAccess: true, result: .success(MetricsFixtures.kimiCode()))
        let healthSuite = "UsageDataManagerTests-kimi-health-\(UUID().uuidString)"
        createdSuiteNames.append(healthSuite)
        let healthDefaults = UserDefaults(suiteName: healthSuite)!
        let health = ProviderParseHealthStore(userDefaults: healthDefaults)
        let (manager, sharedStore) = makeManager(
            codex: codex,
            cursor: cursor,
            kimi: kimi,
            enabling: [.kimiCode],
            parseHealthStore: health
        )

        let report = await manager.refreshAll()

        XCTAssertEqual(kimi.fetchCount, 1)
        XCTAssertEqual(report.outcome(for: .kimiCode)?.state, .refreshed)
        XCTAssertEqual(manager.metrics[.kimiCode]?.extraUsage?.state, .on)
        sharedStore.flushPendingWrites()
        XCTAssertNotNil(sharedStore.loadMetrics()[.kimiCode])
        XCTAssertEqual(health.records[.kimiCode]?.consecutiveFailures, 0)

        // A later failed poll keeps the last good numbers and records the failure.
        kimi.result = .failure(ServiceError.parsingError(nil))
        let failed = await manager.refreshAll()
        XCTAssertEqual(failed.outcome(for: .kimiCode)?.state, .failed)
        XCTAssertNotNil(manager.metrics[.kimiCode])
        XCTAssertEqual(health.records[.kimiCode]?.consecutiveFailures, 1)
        XCTAssertTrue(health.records[.kimiCode]?.lastFailureWasShapeMismatch ?? false)
    }

    func testKimiCodeWithoutCredentialsIsSkippedNotFetched() async {
        let codex = StubProvider(hasAccess: true, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .success(MetricsFixtures.cursor()))
        let kimi = StubProvider(hasAccess: false, result: .success(MetricsFixtures.kimiCode()))
        let (manager, _) = makeManager(codex: codex, cursor: cursor, kimi: kimi, enabling: [.kimiCode])

        let report = await manager.refreshAll()

        XCTAssertEqual(kimi.fetchCount, 0)
        XCTAssertEqual(report.outcome(for: .kimiCode)?.state, .skipped)
    }

    // MARK: - Refresh generation

    func testRefreshAllPreservesCachedMetricsWhenProviderFails() async {
        // Cursor previously cached a distinctive value; this refresh it throws.
        let cachedCursor = MetricsFixtures.cursor(planUsed: 999)
        let codex = StubProvider(hasAccess: true, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .failure(StubError.fetchFailed))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            preload: [.codexCli: MetricsFixtures.codexCli(), .xai: cachedCursor]
        )

        let report = await manager.refreshAll()

        // Codex refreshed; Cursor degraded gracefully to its cached value.
        XCTAssertEqual(Set(manager.metrics.keys), [.codexCli, .xai])
        XCTAssertEqual(manager.metrics[.xai]?.weeklyLimit?.used, 999)
        XCTAssertNotNil(manager.refreshFailures[ProviderAccount(service: .xai, scope: .providerWide)])
        XCTAssertEqual(report.outcome(for: .codexCli)?.state, .refreshed)
        XCTAssertEqual(report.outcome(for: .xai)?.state, .failed)
        XCTAssertEqual(report.outcome(for: .xai)?.servedFromCache, true)
        XCTAssertEqual(report.outcome(for: .xai)?.lastUpdated, cachedCursor.lastUpdated)
    }

    func testRefreshAllSkipsDisabledProvider() async {
        let codex = StubProvider(hasAccess: true, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(codex: codex, cursor: cursor, hidden: [.xai])

        await manager.refreshAll()

        XCTAssertEqual(Set(manager.metrics.keys), [.codexCli])
        XCTAssertEqual(cursor.fetchCount, 0, "disabled provider must not be fetched")
    }

    func testRefreshAllSkipsProviderWithoutAccess() async {
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(codex: codex, cursor: cursor)

        await manager.refreshAll()

        XCTAssertEqual(codex.fetchCount, 0, "provider without access must not be fetched")
        XCTAssertEqual(Set(manager.metrics.keys), [.xai])
    }

    func testRefreshSingleDisabledServiceRemovesIt() async {
        let codex = StubProvider(hasAccess: true, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .success(MetricsFixtures.cursor()))
        let (manager, sharedStore) = makeManager(
            codex: codex,
            cursor: cursor,
            hidden: [.xai],
            preload: [.xai: MetricsFixtures.cursor()]
        )

        // Cursor is disabled, so refreshing it should drop the cached entry.
        await manager.refresh(service: .xai)

        XCTAssertNil(manager.metrics[.xai])
        sharedStore.flushPendingWrites()
        XCTAssertNil(sharedStore.loadMetrics()[.xai])
    }

    // MARK: - Concurrency

    func testRefreshCommitsHealthyBlockingWindowsWhenOptionalQuotaIsMalformed() async {
        let refreshed = UsageMetrics(
            service: .codexCli,
            weeklyLimit: UsageLimit(used: 20, total: 100, resetTime: nil),
            codeReviewLimit: UsageLimit(used: -1, total: 100, resetTime: nil),
            additionalLimits: [UsageLimit(used: .nan, total: 100, resetTime: nil)]
        )
        let provider = StubProvider(hasAccess: true, result: .success(refreshed))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, store) = makeManager(codex: provider, cursor: cursor)
        await manager.refresh(service: .codexCli)
        XCTAssertEqual(manager.metrics[.codexCli]?.weeklyLimit?.used, 20)
        XCTAssertNil(manager.metrics[.codexCli]?.codeReviewLimit)
        XCTAssertTrue(manager.refreshFailures.isEmpty)
        store.flushPendingWrites()
        XCTAssertEqual(store.loadMetrics()[.codexCli]?.weeklyLimit?.used, 20)
    }
}
