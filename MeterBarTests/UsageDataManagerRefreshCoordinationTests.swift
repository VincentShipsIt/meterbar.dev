import Combine
import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// Overlapping cycles, the cross-process refresh lock and the refresh generation.
@MainActor
final class UsageDataManagerRefreshCoordinationTests: UsageDataManagerTestCase {
    // MARK: - Demo mode

    func testRefreshAllSkipsOverlappingCycle() async {
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .success(MetricsFixtures.cursor()))
        cursor.suspendsFetch = true
        let cursorFetchStarted = fetchStartSignal("cursor fetch reached")
        cursor.fetchStarted = cursorFetchStarted
        let (manager, _) = makeManager(codex: codex, cursor: cursor)

        let firstRefresh = Task { await manager.refreshAll() }
        await waitForFetchStart(cursorFetchStarted)
        guard cursor.fetchCount == 1, manager.isLoading else {
            cursor.resumeFetch()
            _ = await firstRefresh.value
            return XCTFail("the first refresh should be suspended inside the provider fetch")
        }

        await manager.refreshAll()

        XCTAssertEqual(cursor.fetchCount, 1)
        cursor.resumeFetch()
        _ = await firstRefresh.value
        XCTAssertFalse(manager.isLoading)
    }

    // MARK: - Cross-process refresh lock

    func testRefreshAllAcquiresSharedLockBeforeFetchAndReleasesAfterSuccess() async {
        let lockURL = tempDirectory.appendingPathComponent("refresh-success.lock")
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .success(MetricsFixtures.cursor()))
        cursor.suspendsFetch = true
        let cursorFetchStarted = fetchStartSignal("cursor fetch reached")
        cursor.fetchStarted = cursorFetchStarted
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            refreshLockFactory: {
                WakeLock(lockURL: lockURL, legacyLockURLs: [], holderKind: .app)
            }
        )

        let refresh = Task { await manager.refreshAll() }
        await waitForFetchStart(cursorFetchStarted)
        guard cursor.fetchCount == 1 else {
            cursor.resumeFetch()
            _ = await refresh.value
            return XCTFail("refresh should reach the suspended provider fetch")
        }

        let contender = WakeLock(lockURL: lockURL, legacyLockURLs: [], holderKind: .cli)
        guard case .contended = contender.acquire() else {
            cursor.resumeFetch()
            _ = await refresh.value
            return XCTFail("app refresh must hold the shared lock while fetching")
        }

        cursor.resumeFetch()
        _ = await refresh.value
        XCTAssertEqual(contender.acquire(), .acquired)
        contender.release()
    }

    func testRefreshAllSkipsWithoutFetchingWhenSharedLockIsHeld() async {
        let lockURL = tempDirectory.appendingPathComponent("refresh-contended.lock")
        let holder = WakeLock(lockURL: lockURL, legacyLockURLs: [], holderKind: .cli)
        XCTAssertEqual(holder.acquire(), .acquired)
        defer { holder.release() }
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            refreshLockFactory: {
                WakeLock(lockURL: lockURL, legacyLockURLs: [], holderKind: .app)
            }
        )

        let report = await manager.refreshAll(trigger: .userInitiated)

        XCTAssertEqual(cursor.fetchCount, 0)
        XCTAssertEqual(report.outcome(for: .xai)?.state, .skipped)
        XCTAssertEqual(report.outcome(for: .xai)?.reason, "Another MeterBar refresh is already running.")
        XCTAssertFalse(manager.isLoading)
    }

    func testRefreshAllReleasesSharedLockAfterProviderFailure() async {
        let lockURL = tempDirectory.appendingPathComponent("refresh-failure.lock")
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .failure(StubError.fetchFailed))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            refreshLockFactory: {
                WakeLock(lockURL: lockURL, legacyLockURLs: [], holderKind: .app)
            }
        )

        let report = await manager.refreshAll()

        XCTAssertEqual(report.outcome(for: .xai)?.state, .failed)
        let contender = WakeLock(lockURL: lockURL, legacyLockURLs: [], holderKind: .cli)
        XCTAssertEqual(contender.acquire(), .acquired)
        contender.release()
    }

    func testCLIOwnedRefreshLockDoesNotGetReacquiredByManager() async {
        let lockURL = tempDirectory.appendingPathComponent("refresh-cli-owned.lock")
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            refreshLockMode: .externallyOwned,
            refreshLockFactory: {
                WakeLock(lockURL: lockURL, legacyLockURLs: [], holderKind: .app)
            }
        )
        let engine = UsageRefreshEngine(
            lock: WakeLock(lockURL: lockURL, legacyLockURLs: [], holderKind: .cli),
            timeout: 1,
            refresh: { await manager.refreshAll(trigger: .userInitiated) },
            cacheSnapshot: { [:] }
        )

        let response = await engine.run().response

        XCTAssertEqual(response.outcome, .success)
        XCTAssertEqual(cursor.fetchCount, 1)
    }

    // MARK: - Refresh generation

    /// `refreshGeneration` is the notification layer's trigger: it must advance
    /// exactly once for every committed snapshot, so a subscriber can re-evaluate
    /// limits on real change instead of polling a timer.
    func testRefreshGenerationAdvancesOncePerCommittedSnapshot() async {
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(codex: codex, cursor: cursor)

        XCTAssertEqual(manager.refreshGeneration, 0)

        await manager.refreshAll()
        XCTAssertEqual(manager.refreshGeneration, 1)

        await manager.refresh(service: .xai)
        XCTAssertEqual(manager.refreshGeneration, 2)
    }

    func testRefreshGenerationDoesNotAdvanceForASkippedOverlappingCycle() async {
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .success(MetricsFixtures.cursor()))
        cursor.suspendsFetch = true
        let cursorFetchStarted = fetchStartSignal("cursor fetch reached")
        cursor.fetchStarted = cursorFetchStarted
        let (manager, _) = makeManager(codex: codex, cursor: cursor)

        let firstRefresh = Task { await manager.refreshAll() }
        await waitForFetchStart(cursorFetchStarted)
        guard cursor.fetchCount == 1, manager.isLoading else {
            cursor.resumeFetch()
            _ = await firstRefresh.value
            return XCTFail("the first refresh should be suspended inside the provider fetch")
        }

        // The overlapping call returns without committing anything.
        await manager.refreshAll()
        XCTAssertEqual(manager.refreshGeneration, 0)

        cursor.resumeFetch()
        _ = await firstRefresh.value
        XCTAssertEqual(manager.refreshGeneration, 1)
    }

    /// Clearing a provider that was just turned off is a committed change even
    /// though nothing was fetched — subscribers must see it.
    func testRefreshGenerationAdvancesWhenADisabledProviderIsCleared() async {
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            hidden: [.xai],
            preload: [.xai: MetricsFixtures.cursor()]
        )

        await manager.refresh(service: .xai)

        XCTAssertEqual(cursor.fetchCount, 0)
        XCTAssertNil(manager.metrics[.xai])
        XCTAssertEqual(manager.refreshGeneration, 1)
    }

    func testRefreshGenerationAdvancesForCodexResetCreditRefresh() {
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(codex: codex, cursor: cursor)

        manager.applyCodexResetCreditRefresh(MetricsFixtures.codexCli(), accountID: CodexAccount.defaultID)

        XCTAssertEqual(manager.refreshGeneration, 1)
    }

    func testRefreshGenerationPublishesEveryCommitToSubscribers() async {
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(codex: codex, cursor: cursor)
        var observed: [UInt64] = []
        let cancellable = manager.$refreshGeneration.dropFirst().sink { observed.append($0) }

        await manager.refreshAll()
        await manager.refreshAll()

        XCTAssertEqual(observed, [1, 2])
        withExtendedLifetime(cancellable) {}
    }
}
