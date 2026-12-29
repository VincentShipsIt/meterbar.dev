import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// A replaced or removed session must not leave its reading behind.
@MainActor
final class UsageDataManagerSessionChangeTests: UsageDataManagerTestCase {
    private let previous = UsageMetrics(
        service: .kimiCode,
        weeklyLimit: UsageLimit(used: 40, total: 100, resetTime: nil)
    )

    private func signedOut() -> StubProvider {
        StubProvider(hasAccess: false, result: .failure(StubError.fetchFailed))
    }

    func testAFailedFirstReadDoesNotBringBackThePreviousSession() async {
        let provider = StubProvider(hasAccess: true, result: .failure(StubError.fetchFailed))
        let (manager, _) = makeManager(
            codex: signedOut(), cursor: signedOut(), kimi: provider,
            enabling: [.kimiCode], preload: [.kimiCode: previous]
        )
        XCTAssertNotNil(manager.metrics[.kimiCode])

        await manager.sessionChanged(for: .kimiCode)

        XCTAssertEqual(provider.fetchCount, 1)
        XCTAssertNil(manager.metrics[.kimiCode])
    }

    func testARunningRefreshDropsTheOldSessionAndReadsTheNewOne() async {
        let provider = StubProvider(hasAccess: true, result: .success(previous))
        let (manager, cursor, refresh) = await refreshHeldByCursor(provider)

        await manager.sessionChanged(for: .kimiCode)
        provider.result = .success(
            UsageMetrics(service: .kimiCode, weeklyLimit: UsageLimit(used: 7, total: 100, resetTime: nil))
        )
        cursor.resumeFetch()
        let report = await refresh.value

        XCTAssertEqual(report.outcomes.first { $0.provider == .kimiCode }?.state, .skipped)
        for _ in 0..<200 where manager.metrics[.kimiCode] == nil { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(manager.metrics[.kimiCode]?.weeklyLimit?.used, 7)
        XCTAssertEqual(provider.fetchCount, 2)
    }

    func testAProviderSwitchedOffDuringARefreshIsNotPublished() async {
        let provider = StubProvider(hasAccess: true, result: .success(previous))
        let defaults = UserDefaults(suiteName: "session-change-\(UUID().uuidString)") ?? .standard
        let visibility = ProviderVisibilityStore(userDefaults: defaults)
        let (manager, cursor, refresh) = await refreshHeldByCursor(provider, visibility: visibility)

        visibility.set(.kimiCode, isEnabled: false)
        cursor.resumeFetch()
        _ = await refresh.value

        XCTAssertNil(manager.metrics[.kimiCode])
    }

    /// A full refresh whose Kimi leg is done while its Cursor leg still waits.
    private func refreshHeldByCursor(
        _ provider: StubProvider,
        visibility: ProviderVisibilityStore? = nil
    ) async -> (UsageDataManager, StubProvider, Task<UsageRefreshReport, Never>) {
        let cursor = StubProvider(hasAccess: true, result: .failure(StubError.fetchFailed))
        cursor.suspendsFetch = true
        let (manager, _) = makeManager(
            codex: signedOut(), cursor: cursor, kimi: provider,
            providerVisibilityStore: visibility, enabling: [.kimiCode, .xai]
        )
        let started = expectation(description: "cursor fetch started")
        cursor.fetchStarted = started
        let refresh = Task { await manager.refreshAll() }
        await fulfillment(of: [started], timeout: 5)
        for _ in 0..<200 where provider.fetchCount == 0 { try? await Task.sleep(for: .milliseconds(10)) }
        try? await Task.sleep(for: .milliseconds(50))
        return (manager, cursor, refresh)
    }
}
