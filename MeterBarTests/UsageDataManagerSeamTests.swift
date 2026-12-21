import Combine
import Foundation
import MeterBarShared
import os
import XCTest
@testable import MeterBar

/// Pins the behavior that sits on `UsageDataManager`'s internal seams: the
/// refresh cadence, the on-disk cache, and the wake catch-up. Orchestration
/// (merge, fallback, locking) is covered by `UsageDataManagerTests`.
@MainActor
final class UsageDataManagerSeamTests: XCTestCase {
    private enum StubError: Error {
        case fetchFailed
    }

    private final class StubSimpleProvider: SimpleUsageProviding {
        let hasAccess = false
        let latestUsageObservation: ProviderUsageObservation? = nil

        func fetchUsageMetrics() async throws -> UsageMetrics {
            throw StubError.fetchFailed
        }
    }

    private final class StubClaudeProvider: ClaudeCodeUsageProviding {
        let hasAccess = true
        let accountAuthStates: [UUID: ClaudeCodeAuthState] = [:]

        func fetchUsageMetrics(account: ClaudeCodeAccount) async throws -> UsageMetrics {
            MetricsFixtures.claudeCode()
        }
    }

    private final class StubCodexProvider: CodexUsageProviding {
        nonisolated func canAccess(account: CodexAccount) async -> Bool { true }

        func fetchUsageMetrics(account: CodexAccount) async throws -> UsageMetrics {
            MetricsFixtures.codexCli()
        }
    }

    private final class StubGrokProvider: GrokUsageProviding {
        func canAccess(account: GrokAccount) -> Bool { true }

        func fetchUsageMetrics(account: GrokAccount) async throws -> UsageMetrics {
            MetricsFixtures.grok()
        }
    }

    private final class StubOpenRouterProvider: OpenRouterUsageProviding {
        let latestAccountObservations: [UUID: ProviderUsageObservation] = [:]
        private(set) var fetchCount = 0

        func canAccess(account: OpenRouterAccount) -> Bool { true }

        func fetchUsageMetrics(account: OpenRouterAccount) async throws -> UsageMetrics {
            fetchCount += 1
            return MetricsFixtures.openRouter()
        }
    }

    private static let accountServices: Set<ServiceType> = [.claudeCode, .codexCli, .xai, .openRouter]

    private var tempDirectory: URL!
    private var createdSuiteNames: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("UsageDataManagerSeamTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDirectory { try? FileManager.default.removeItem(at: tempDirectory) }
        for suite in createdSuiteNames {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        createdSuiteNames = []
        tempDirectory = nil
        try super.tearDownWithError()
    }

    private func makeDefaults() throws -> UserDefaults {
        let suiteName = "UsageDataManagerSeamTests-\(UUID().uuidString)"
        createdSuiteNames.append(suiteName)
        return try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    private func makeSharedStore() throws -> SharedDataStore {
        let directory = tempDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return SharedDataStore(directoryOverride: directory) {}
    }

    private func makeManager(
        cacheDefaults: UserDefaults? = nil,
        sharedStore: SharedDataStore? = nil,
        openRouter: StubOpenRouterProvider? = nil,
        enabled: Set<ServiceType> = [],
        schedulesAutoRefresh: Bool = false,
        adaptiveNow: @escaping @Sendable () -> Date = { Date() },
        adaptivePowerState: @escaping @Sendable () -> AdaptiveRefreshPowerState = { .unconstrained }
    ) throws -> UsageDataManager {
        let defaults = try cacheDefaults ?? makeDefaults()
        let accountDefaults = try makeDefaults()
        let visibility = ProviderVisibilityStore(userDefaults: accountDefaults)
        for service in ServiceType.allCases {
            visibility.set(service, isEnabled: enabled.contains(service))
        }
        let lockURL = tempDirectory.appendingPathComponent("refresh-\(UUID().uuidString).lock")
        return UsageDataManager(
            codexCliService: StubCodexProvider(),
            cursorService: StubSimpleProvider(),
            additionalSimpleProviders: [:],
            openRouterService: openRouter ?? StubOpenRouterProvider(),
            grokService: StubGrokProvider(),
            claudeCodeService: StubClaudeProvider(),
            claudeCodeAccountStore: ClaudeCodeAccountStore(userDefaults: accountDefaults),
            codexAccountStore: CodexAccountStore(userDefaults: accountDefaults),
            grokAccountStore: GrokAccountStore(userDefaults: accountDefaults),
            openRouterAccountStore: OpenRouterAccountStore(userDefaults: accountDefaults),
            providerVisibilityStore: visibility,
            sharedStore: try sharedStore ?? makeSharedStore(),
            usageLedgerStore: nil,
            preferences: defaults,
            cacheDefaults: defaults,
            schedulesAutoRefresh: schedulesAutoRefresh,
            refreshLockFactory: {
                WakeLock(lockURL: lockURL, legacyLockURLs: [], holderKind: .app)
            },
            adaptiveNow: adaptiveNow,
            adaptivePowerState: adaptivePowerState
        )
    }

    // MARK: - Cadence

    func testEffectiveRefreshReasonFollowsTheSelectedInterval() throws {
        let manager = try makeManager(schedulesAutoRefresh: true)
        XCTAssertEqual(manager.effectiveRefreshReason, "Fixed interval selected.")

        manager.refreshInterval = .manual
        XCTAssertEqual(manager.effectiveRefreshReason, "Automatic refresh is disabled.")
        XCTAssertNil(manager.scheduledRefreshInterval)
        XCTAssertFalse(manager.scheduledRefreshRepeats)

        manager.refreshInterval = .adaptive
        XCTAssertEqual(manager.effectiveRefreshReason, AdaptiveRefreshReason.idle.displayText)
        XCTAssertFalse(manager.scheduledRefreshRepeats)

        manager.refreshInterval = .fiveMinutes
        XCTAssertEqual(manager.effectiveRefreshReason, "Fixed interval selected.")
        XCTAssertTrue(manager.scheduledRefreshRepeats)
    }

    func testSelectingAnIntervalSchedulesEvenWhenAutoRefreshStartsOff() throws {
        let manager = try makeManager(schedulesAutoRefresh: false)
        XCTAssertNil(manager.scheduledRefreshInterval)

        manager.refreshInterval = .fiveMinutes

        XCTAssertEqual(manager.scheduledRefreshInterval, RefreshInterval.fiveMinutes.seconds)
    }

    func testPowerChangeReschedulesAndPublishesInAdaptiveMode() async throws {
        let power = OSAllocatedUnfairLock(initialState: AdaptiveRefreshPowerState.unconstrained)
        let manager = try makeManager(
            schedulesAutoRefresh: true,
            adaptivePowerState: { power.withLock { $0 } }
        )
        manager.refreshInterval = .adaptive
        XCTAssertEqual(manager.effectiveRefreshReason, AdaptiveRefreshReason.idle.displayText)
        var publicationCount = 0
        let cancellable = manager.objectWillChange.sink { publicationCount += 1 }

        power.withLock { $0 = Self.overheated }
        await deliver(ProcessInfo.thermalStateDidChangeNotification)

        XCTAssertEqual(manager.effectiveRefreshReason, AdaptiveRefreshReason.thermalPressure.displayText)
        XCTAssertEqual(publicationCount, 1)

        power.withLock { $0 = .unconstrained }
        await deliver(.NSProcessInfoPowerStateDidChange)

        XCTAssertEqual(manager.effectiveRefreshReason, AdaptiveRefreshReason.idle.displayText)
        XCTAssertEqual(publicationCount, 2)
        withExtendedLifetime(cancellable) {}
    }

    func testPowerChangeIsIgnoredOutsideAdaptiveMode() async throws {
        let manager = try makeManager(schedulesAutoRefresh: true, adaptivePowerState: { Self.overheated })
        manager.refreshInterval = .fiveMinutes
        var publicationCount = 0
        let cancellable = manager.objectWillChange.sink { publicationCount += 1 }

        await deliver(ProcessInfo.thermalStateDidChangeNotification)

        XCTAssertEqual(manager.scheduledRefreshInterval, RefreshInterval.fiveMinutes.seconds)
        XCTAssertEqual(manager.effectiveRefreshReason, "Fixed interval selected.")
        XCTAssertEqual(publicationCount, 0)
        withExtendedLifetime(cancellable) {}
    }

    private nonisolated static let overheated = AdaptiveRefreshPowerState(
        isOnBattery: false,
        isLowPowerModeEnabled: false,
        thermalState: .serious
    )

    /// Posts `name` and returns after every main-run-loop subscriber registered
    /// before this call has handled it: the probe subscribes last, on the same
    /// scheduler, so its delivery is queued behind theirs.
    private func deliver(_ name: Notification.Name) async {
        let delivered = expectation(description: "\(name.rawValue) delivered")
        delivered.assertForOverFulfill = false
        let probe = NotificationCenter.default.publisher(for: name)
            .receive(on: RunLoop.main)
            .sink { _ in delivered.fulfill() }
        NotificationCenter.default.post(name: name, object: nil)
        await fulfillment(of: [delivered], timeout: 5)
        withExtendedLifetime(probe) {}
    }

    // MARK: - Cache

    private func weeklyUsage<Key: Hashable>(_ metrics: [Key: UsageMetrics]) -> [Key: Double] {
        metrics.compactMapValues { $0.weeklyLimit?.used }
    }

    func testEveryAccountCacheSurvivesARelaunch() async throws {
        let cacheDefaults = try makeDefaults()
        let first = try makeManager(cacheDefaults: cacheDefaults, enabled: Self.accountServices)
        await first.refreshAll()
        XCTAssertFalse(first.claudeCodeAccountMetrics.isEmpty)
        XCTAssertFalse(first.codexAccountMetrics.isEmpty)
        XCTAssertFalse(first.grokAccountMetrics.isEmpty)
        XCTAssertFalse(first.openRouterAccountMetrics.isEmpty)

        // A new, empty shared store: only `cacheDefaults` can supply the values.
        let relaunched = try makeManager(cacheDefaults: cacheDefaults)

        XCTAssertEqual(weeklyUsage(relaunched.metrics), weeklyUsage(first.metrics))
        XCTAssertEqual(weeklyUsage(relaunched.claudeCodeAccountMetrics), weeklyUsage(first.claudeCodeAccountMetrics))
        XCTAssertEqual(weeklyUsage(relaunched.codexAccountMetrics), weeklyUsage(first.codexAccountMetrics))
        XCTAssertEqual(weeklyUsage(relaunched.grokAccountMetrics), weeklyUsage(first.grokAccountMetrics))
        XCTAssertEqual(weeklyUsage(relaunched.openRouterAccountMetrics), weeklyUsage(first.openRouterAccountMetrics))
    }

    func testSharedSnapshotFillsOnlyTheAccountCachesThatAreEmpty() throws {
        let accountID = UUID()
        let cachedGrok = MetricsFixtures.grok(weeklyUsedPercent: 11)
        let cacheDefaults = try makeDefaults()
        cacheDefaults.set(
            MetricsCodec.encodeAccountMap([accountID: cachedGrok], service: .xai),
            forKey: StorageKeys.cachedGrokAccountMetrics
        )
        let sharedStore = try makeSharedStore()
        sharedStore.save(
            metrics: [.openRouter: MetricsFixtures.openRouter()],
            accountMetrics: [
                AccountUsageSnapshot(id: accountID, name: "Grok", metrics: MetricsFixtures.grok(weeklyUsedPercent: 99)),
                AccountUsageSnapshot(id: accountID, name: "OpenRouter", metrics: MetricsFixtures.openRouter()),
            ]
        )
        sharedStore.flushPendingWrites()

        let manager = try makeManager(cacheDefaults: cacheDefaults, sharedStore: sharedStore)

        XCTAssertEqual(weeklyUsage(manager.grokAccountMetrics), [accountID: 11])
        XCTAssertEqual(weeklyUsage(manager.openRouterAccountMetrics), [accountID: 42])
        XCTAssertEqual(weeklyUsage(manager.metrics), [.openRouter: 42])
        XCTAssertTrue(manager.claudeCodeAccountMetrics.isEmpty)
        XCTAssertTrue(manager.codexAccountMetrics.isEmpty)
    }

    // MARK: - Wake

    func testWakeCatchesUpWhenAnEnabledAccountHasNoData() async throws {
        let openRouter = StubOpenRouterProvider()
        let manager = try makeManager(openRouter: openRouter, enabled: [.openRouter])

        await manager.refreshAfterWakeIfNeeded(now: MetricsFixtures.referenceDate)
        XCTAssertEqual(openRouter.fetchCount, 1)

        // The first pass filled the account in, so the second has nothing to do.
        await manager.refreshAfterWakeIfNeeded(now: MetricsFixtures.referenceDate)
        XCTAssertEqual(openRouter.fetchCount, 1)
    }

    func testWakeDoesNothingWhenNoSourceIsEnabled() async throws {
        let openRouter = StubOpenRouterProvider()
        let manager = try makeManager(openRouter: openRouter)

        await manager.refreshAfterWakeIfNeeded(now: .distantFuture)

        XCTAssertEqual(openRouter.fetchCount, 0)
        XCTAssertEqual(manager.refreshGeneration, 0)
    }
}
