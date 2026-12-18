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
final class UsageDataManagerTests: XCTestCase {
    /// Distinguishes a serial orchestration from a concurrent one without ever
    /// risking a hang: each fetch registers itself and parks at a barrier, so
    /// the last leg to arrive releases them all. A serial implementation never
    /// gets a peer, so its parked leg is freed by the deadline instead and
    /// `maxInFlight` stays 1.
    ///
    /// The wait is a real barrier rather than a bounded number of
    /// `Task.yield()` turns: a yield budget is not a synchronization primitive,
    /// and on a loaded machine the peer legs need not be scheduled within it —
    /// which would under-report concurrency and fail a healthy build.
    ///
    /// Everything here runs on the main actor alongside the manager, so plain
    /// mutable state is safe.
    @MainActor
    private final class ConcurrencyProbe {
        /// Only ever reached when the orchestration under test is serial — the
        /// assertion is failing by then either way — so this trades a slow
        /// failure for a deterministic one.
        private static let peerDeadline = Duration.seconds(5)

        private(set) var maxInFlight = 0
        private var inFlight = 0
        private let expected: Int
        private var parked: [CheckedContinuation<Void, Never>] = []
        private var deadline: Task<Void, Never>?

        init(expected: Int) {
            self.expected = expected
        }

        func recordFetch() async {
            inFlight += 1
            maxInFlight = max(maxInFlight, inFlight)
            if inFlight >= expected {
                releaseParkedLegs()
            } else {
                await withCheckedContinuation { continuation in
                    parked.append(continuation)
                    startDeadlineIfNeeded()
                }
            }
            inFlight -= 1
        }

        private func startDeadlineIfNeeded() {
            guard deadline == nil else { return }
            deadline = Task { [weak self] in
                try? await Task.sleep(for: ConcurrencyProbe.peerDeadline)
                guard !Task.isCancelled else { return }
                self?.releaseParkedLegs()
            }
        }

        private func releaseParkedLegs() {
            deadline?.cancel()
            deadline = nil
            let waiting = parked
            parked = []
            for continuation in waiting { continuation.resume() }
        }
    }

    private final class StubClaudeProvider: ClaudeCodeUsageProviding {
        var hasAccess: Bool
        var result: Result<UsageMetrics, Error>
        var resultsByAccount: [UUID: Result<UsageMetrics, Error>] = [:]
        var accountAuthStates: [UUID: ClaudeCodeAuthState] = [:]
        var probe: ConcurrencyProbe?
        private(set) var fetchCount = 0
        private(set) var fetchedAccountIDs: [UUID] = []
        private(set) var refreshTriggers: [ClaudeTokenRefreshTrigger] = []

        init(hasAccess: Bool, result: Result<UsageMetrics, Error>) {
            self.hasAccess = hasAccess
            self.result = result
        }

        func fetchUsageMetrics(account: ClaudeCodeAccount) async throws -> UsageMetrics {
            try await fetchUsageMetrics(account: account, trigger: .background)
        }

        func fetchUsageMetrics(
            account: ClaudeCodeAccount,
            trigger: ClaudeTokenRefreshTrigger
        ) async throws -> UsageMetrics {
            fetchCount += 1
            fetchedAccountIDs.append(account.id)
            refreshTriggers.append(trigger)
            await probe?.recordFetch()
            return try (resultsByAccount[account.id] ?? result).get()
        }

        func resetFetchLog() {
            fetchCount = 0
            fetchedAccountIDs = []
            refreshTriggers = []
        }
    }

    /// Stub provider whose access flag and fetch result are fully controlled.
    private final class StubProvider: SimpleUsageProviding, CodexUsageProviding {
        var hasAccess: Bool
        /// Nil unless a test gives the stub a counter to record.
        var latestUsageObservation: ProviderUsageObservation?
        private(set) var persistedObservations: [ProviderUsageObservation] = []
        var result: Result<UsageMetrics, Error>
        var suspendsFetch = false
        var probe: ConcurrencyProbe?
        /// Fulfilled the moment the fetch is entered, so a test that needs the
        /// fetch suspended can wait for it to actually start.
        var fetchStarted: XCTestExpectation?
        private(set) var fetchCount = 0
        private var fetchContinuation: CheckedContinuation<Void, Never>?

        init(hasAccess: Bool, result: Result<UsageMetrics, Error>) {
            self.hasAccess = hasAccess
            self.result = result
        }

        func fetchUsageMetrics() async throws -> UsageMetrics {
            fetchCount += 1
            fetchStarted?.fulfill()
            if suspendsFetch {
                await withCheckedContinuation { continuation in
                    fetchContinuation = continuation
                }
            }
            await probe?.recordFetch()
            return try result.get()
        }

        func didPersistUsageObservation(_ observation: ProviderUsageObservation) {
            persistedObservations.append(observation)
        }

        func canAccess(account: CodexAccount) async -> Bool { hasAccess }
        func fetchUsageMetrics(account: CodexAccount) async throws -> UsageMetrics {
            try await fetchUsageMetrics()
        }

        func resumeFetch() {
            suspendsFetch = false
            fetchContinuation?.resume()
            fetchContinuation = nil
        }
    }

    private enum StubError: Error { case fetchFailed }

    /// Carries a phase label so a test can assert *which* leg's failure ended up
    /// under its account key, rather than merely that some failure did.
    private struct TaggedError: Error { let tag: String }

    private final class MultiAccountCodexProvider: CodexUsageProviding {
        var metricsByAccount: [UUID: UsageMetrics]
        var failingAccountIDs: Set<UUID> = []
        var probe: ConcurrencyProbe?

        init(metricsByAccount: [UUID: UsageMetrics]) {
            self.metricsByAccount = metricsByAccount
        }

        func canAccess(account: CodexAccount) async -> Bool {
            metricsByAccount[account.id] != nil
        }

        func fetchUsageMetrics(account: CodexAccount) async throws -> UsageMetrics {
            await probe?.recordFetch()
            if failingAccountIDs.contains(account.id) { throw StubError.fetchFailed }
            guard let metrics = metricsByAccount[account.id] else { throw StubError.fetchFailed }
            return metrics
        }
    }

    private final class MultiAccountGrokProvider: GrokUsageProviding {
        var metricsByAccount: [UUID: UsageMetrics]
        var failingAccountIDs: Set<UUID> = []
        var probe: ConcurrencyProbe?
        /// Mirrors `StubProvider.suspendsFetch`: lets a test pause the fetch
        /// mid-flight to simulate a refresh that is still in progress while a
        /// targeted write (e.g. reset-credit redemption) lands.
        var suspendsFetch = false
        /// Fulfilled the moment the fetch is entered, so a test that needs the
        /// fetch suspended can wait for it to actually start.
        var fetchStarted: XCTestExpectation?
        private(set) var fetchCount = 0
        private var fetchContinuation: CheckedContinuation<Void, Never>?

        init(metricsByAccount: [UUID: UsageMetrics]) {
            self.metricsByAccount = metricsByAccount
        }

        func canAccess(account: GrokAccount) -> Bool {
            metricsByAccount[account.id] != nil
        }

        func fetchUsageMetrics(account: GrokAccount) async throws -> UsageMetrics {
            fetchCount += 1
            fetchStarted?.fulfill()
            if suspendsFetch {
                await withCheckedContinuation { continuation in
                    fetchContinuation = continuation
                }
            }
            await probe?.recordFetch()
            if failingAccountIDs.contains(account.id) { throw StubError.fetchFailed }
            guard let metrics = metricsByAccount[account.id] else { throw StubError.fetchFailed }
            return metrics
        }

        func resumeFetch() {
            suspendsFetch = false
            fetchContinuation?.resume()
            fetchContinuation = nil
        }
    }

    private var tempDirectory: URL!
    private var createdSuiteNames: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("UsageDataManagerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDirectory { try? FileManager.default.removeItem(at: tempDirectory) }
        // Drop the UUID-scoped suites so repeated runs don't accumulate
        // plist-backed preference domains (same convention as the other
        // suite-based tests, e.g. NotificationPreferencesStoreTests).
        for suite in createdSuiteNames {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        createdSuiteNames = []
        tempDirectory = nil
        try super.tearDownWithError()
    }

    /// Builds a manager with isolated stores. `hidden` always includes
    /// `.claudeCode`; `preload` seeds the on-disk cache before construction so
    /// graceful-degradation paths have something to preserve.
    private func makeManager(
        codex: CodexUsageProviding,
        cursor: StubProvider,
        kimi: StubProvider? = nil,
        zai: StubProvider? = nil,
        copilot: StubProvider? = nil,
        grok: GrokUsageProviding? = nil,
        claude: ClaudeCodeUsageProviding? = nil,
        claudeCodeAccountStore: ClaudeCodeAccountStore? = nil,
        codexAccountStore: CodexAccountStore? = nil,
        grokAccountStore: GrokAccountStore? = nil,
        providerVisibilityStore: ProviderVisibilityStore? = nil,
        hidden: Set<ServiceType> = [],
        enabling: Set<ServiceType> = [],
        preload: [ServiceType: UsageMetrics] = [:],
        preloadClaudeAccountMetrics: [UUID: UsageMetrics] = [:],
        preloadGrokAccountMetrics: [UUID: UsageMetrics] = [:],
        preloadSharedAccountMetrics: [AccountUsageSnapshot] = [],
        savedRefreshInterval: RefreshInterval? = nil,
        parseHealthStore: ProviderParseHealthStore? = nil,
        schedulesAutoRefresh: Bool = false,
        refreshLockMode: UsageRefreshLockMode = .acquirePerRefresh,
        refreshLockFactory: (@Sendable () -> WakeLock)? = nil,
        adaptiveNow: @escaping @Sendable () -> Date = { Date() },
        adaptivePowerState: @escaping @Sendable () -> AdaptiveRefreshPowerState = {
            .unconstrained
        },
        demoMode: Bool = false,
        usageLedgerStore: ProviderUsageLedgerStore? = nil
    ) -> (manager: UsageDataManager, sharedStore: SharedDataStore) {
        let suiteName = "UsageDataManagerTests-\(UUID().uuidString)"
        createdSuiteNames.append(contentsOf: [suiteName, "\(suiteName)-vis"])
        guard let cacheDefaults = UserDefaults(suiteName: suiteName),
              let visibilityDefaults = UserDefaults(suiteName: "\(suiteName)-vis") else {
            preconditionFailure("Unable to create isolated test defaults")
        }
        if !preload.isEmpty, let data = MetricsCodec.encode(preload) {
            cacheDefaults.set(data, forKey: StorageKeys.cachedUsageMetrics)
        }
        if !preloadClaudeAccountMetrics.isEmpty,
           let data = try? JSONEncoder().encode(preloadClaudeAccountMetrics) {
            cacheDefaults.set(data, forKey: StorageKeys.cachedClaudeCodeAccountMetrics)
        }
        if !preloadGrokAccountMetrics.isEmpty,
           let data = try? JSONEncoder().encode(preloadGrokAccountMetrics) {
            cacheDefaults.set(data, forKey: StorageKeys.cachedGrokAccountMetrics)
        }
        if let savedRefreshInterval {
            cacheDefaults.set(savedRefreshInterval.rawValue, forKey: StorageKeys.refreshInterval)
        }

        let visibility = providerVisibilityStore
            ?? ProviderVisibilityStore(userDefaults: visibilityDefaults)
        let hiddenProviders = claude == nil ? hidden.union([.claudeCode]) : hidden
        for service in hiddenProviders {
            visibility.set(service, isEnabled: false)
        }
        for service in enabling {
            visibility.set(service, isEnabled: true)
        }

        let sharedStore = SharedDataStore(directoryOverride: tempDirectory) {}
        if !preloadSharedAccountMetrics.isEmpty {
            sharedStore.saveAccountMetrics(preloadSharedAccountMetrics)
            sharedStore.flushPendingWrites()
        }

        let isolatedLockURL = tempDirectory
            .appendingPathComponent("refresh-\(UUID().uuidString).lock")
        let manager = UsageDataManager(
            codexCliService: codex,
            cursorService: cursor,
            additionalSimpleProviders: [
                .kimiCode: kimi ?? StubProvider(hasAccess: false, result: .failure(StubError.fetchFailed)),
                .zaiCodingPlan: zai ?? StubProvider(hasAccess: false, result: .failure(StubError.fetchFailed)),
                .githubCopilot: copilot ?? StubProvider(hasAccess: false, result: .failure(StubError.fetchFailed))
            ],
            grokService: grok ?? MultiAccountGrokProvider(metricsByAccount: [:]),
            claudeCodeService: claude ?? ClaudeCodeLocalService.shared,
            claudeCodeAccountStore: claudeCodeAccountStore,
            codexAccountStore: codexAccountStore,
            grokAccountStore: grokAccountStore,
            providerVisibilityStore: visibility,
            sharedStore: sharedStore,
            usageLedgerStore: usageLedgerStore,
            preferences: cacheDefaults,
            cacheDefaults: cacheDefaults,
            parseHealthStore: parseHealthStore,
            schedulesAutoRefresh: schedulesAutoRefresh,
            refreshLockMode: refreshLockMode,
            refreshLockFactory: refreshLockFactory ?? {
                WakeLock(lockURL: isolatedLockURL, legacyLockURLs: [], holderKind: .app)
            },
            adaptiveNow: adaptiveNow,
            adaptivePowerState: adaptivePowerState,
            demoMode: demoMode
        )
        return (manager, sharedStore)
    }

    /// The signal a suspending stub provider fulfils as it enters its fetch.
    ///
    /// Over-fulfilment is allowed because a provider may legitimately be
    /// fetched again later in the same test; only the first arrival is what a
    /// caller waits on.
    private func fetchStartSignal(_ description: String) -> XCTestExpectation {
        let signal = expectation(description: description)
        signal.assertForOverFulfill = false
        return signal
    }

    /// Waits for a concurrently started refresh to actually reach the provider
    /// fetch a test needs suspended.
    ///
    /// Spinning a fixed number of `Task.yield()` turns is not a
    /// synchronization primitive: under CPU contention the refresh task need
    /// not be scheduled within the budget, which failed these tests
    /// deterministically on a loaded machine. Wait on the provider's own
    /// signal instead.
    private func waitForFetchStart(_ signal: XCTestExpectation) async {
        await fulfillment(of: [signal], timeout: 10)
    }

    // MARK: - Usage ledger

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

    func testChangingRefreshIntervalPublishesToObservers() {
        let codex = StubProvider(hasAccess: true, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(codex: codex, cursor: cursor)
        var publicationCount = 0
        let cancellable = manager.objectWillChange.sink { publicationCount += 1 }
        let newInterval: RefreshInterval = manager.refreshInterval == .fiveMinutes ? .manual : .fiveMinutes

        manager.refreshInterval = newInterval

        XCTAssertEqual(publicationCount, 1)
        withExtendedLifetime(cancellable) {}
    }

    func testMissingRefreshPreferenceDefaultsToTenMinutes() {
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(codex: codex, cursor: cursor)

        XCTAssertEqual(manager.refreshInterval, .tenMinutes)
    }

    func testExistingRefreshPreferencesArePreserved() {
        let existingChoices: [RefreshInterval] = [
            .adaptive,
            .oneMinute,
            .twoMinutes,
            .fiveMinutes,
            .fifteenMinutes,
            .thirtyMinutes,
            .manual
        ]

        for existingChoice in existingChoices {
            let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
            let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
            let (manager, _) = makeManager(
                codex: codex,
                cursor: cursor,
                savedRefreshInterval: existingChoice
            )

            XCTAssertEqual(manager.refreshInterval, existingChoice)
        }
    }

    func testDefaultBackgroundSchedulerUsesTenMinuteCadence() throws {
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            schedulesAutoRefresh: true
        )

        XCTAssertEqual(try XCTUnwrap(manager.scheduledRefreshInterval), 600, accuracy: 0.01)

        manager.refreshInterval = .manual
        XCTAssertNil(manager.scheduledRefreshInterval)
    }

    func testEveryFixedIntervalKeepsItsRepeatingTimerCadence() throws {
        let fixedIntervals: [RefreshInterval] = [
            .oneMinute,
            .twoMinutes,
            .fiveMinutes,
            .tenMinutes,
            .fifteenMinutes,
            .thirtyMinutes,
        ]

        for fixedInterval in fixedIntervals {
            let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
            let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
            let (manager, _) = makeManager(
                codex: codex,
                cursor: cursor,
                savedRefreshInterval: fixedInterval,
                schedulesAutoRefresh: true
            )

            XCTAssertEqual(
                try XCTUnwrap(manager.scheduledRefreshInterval),
                fixedInterval.seconds,
                accuracy: 0.01
            )
            XCTAssertTrue(manager.scheduledRefreshRepeats)
        }
    }

    func testAdaptiveSchedulerStartsIdleAndReschedulesAfterExplicitInteraction() async {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            savedRefreshInterval: .adaptive,
            schedulesAutoRefresh: true,
            adaptiveNow: { now }
        )

        XCTAssertEqual(try XCTUnwrap(manager.scheduledRefreshInterval), 1_800, accuracy: 0.01)
        XCTAssertFalse(manager.scheduledRefreshRepeats)

        await manager.refreshForExplicitAction(.manualRefresh)

        XCTAssertEqual(try XCTUnwrap(manager.scheduledRefreshInterval), 120, accuracy: 0.01)
        XCTAssertEqual(manager.effectiveRefreshReason, AdaptiveRefreshReason.recentInteraction.displayText)
    }

    func testAdaptiveSchedulerReschedulesToFastBoundWhenQuotaMoves() async {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let cached = UsageMetrics(
            service: .xai,
            weeklyLimit: UsageLimit(used: 10, total: 100, resetTime: nil),
            lastUpdated: now.addingTimeInterval(-60)
        )
        let refreshed = UsageMetrics(
            service: .xai,
            weeklyLimit: UsageLimit(used: 11, total: 100, resetTime: nil),
            lastUpdated: now
        )
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .success(refreshed))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            hidden: [.codexCli],
            preload: [.xai: cached],
            savedRefreshInterval: .adaptive,
            schedulesAutoRefresh: true,
            adaptiveNow: { now }
        )

        await manager.refreshAll()

        XCTAssertEqual(try XCTUnwrap(manager.scheduledRefreshInterval), 60, accuracy: 0.01)
        XCTAssertEqual(manager.effectiveRefreshReason, AdaptiveRefreshReason.recentQuotaMovement.displayText)
    }

    /// Reset-credit publish skips refresh methods; movement must still reschedule Adaptive.
    func testAdaptiveSchedulerReschedulesWhenNonRepresentativeGrokQuotaMoves() async throws {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let accountSuite = "UsageDataManagerTests-grok-adaptive-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let accountStore = GrokAccountStore(userDefaults: accountDefaults)
        accountStore.addAccount(name: "Work", homeDirectory: "/tmp/grok-work")
        let work = try XCTUnwrap(accountStore.customAccounts.first)
        let cachedDefault = MetricsFixtures.grok(weeklyUsedPercent: 18)
        let cachedWork = MetricsFixtures.grok(weeklyUsedPercent: 67)
        let provider = MultiAccountGrokProvider(metricsByAccount: [
            GrokAccount.defaultID: cachedDefault,
            work.id: MetricsFixtures.grok(weeklyUsedPercent: 88)
        ])
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            grok: provider,
            grokAccountStore: accountStore,
            hidden: [.codexCli, .openRouter],
            preloadGrokAccountMetrics: [
                GrokAccount.defaultID: cachedDefault,
                work.id: cachedWork
            ],
            savedRefreshInterval: .adaptive,
            schedulesAutoRefresh: true,
            adaptiveNow: { now }
        )

        XCTAssertEqual(try XCTUnwrap(manager.scheduledRefreshInterval), 1_800, accuracy: 0.01)

        await manager.refreshAll()

        XCTAssertEqual(manager.metrics[.xai]?.weeklyLimit?.used, 18)
        XCTAssertEqual(manager.grokAccountMetrics[work.id]?.weeklyLimit?.used, 88)
        XCTAssertEqual(try XCTUnwrap(manager.scheduledRefreshInterval), 60, accuracy: 0.01)
        XCTAssertEqual(manager.effectiveRefreshReason, AdaptiveRefreshReason.recentQuotaMovement.displayText)
    }

    func testAdaptiveSchedulerReschedulesWhenResetCreditPublishMovesQuota() {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let cached = MetricsFixtures.codexCli(sessionUsedPercent: 40)
        let codex = StubProvider(hasAccess: true, result: .success(cached))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            preload: [.codexCli: cached],
            savedRefreshInterval: .adaptive,
            schedulesAutoRefresh: true,
            adaptiveNow: { now }
        )

        XCTAssertEqual(try XCTUnwrap(manager.scheduledRefreshInterval), 1_800, accuracy: 0.01)

        manager.applyCodexResetCreditRefresh(
            MetricsFixtures.codexCli(sessionUsedPercent: 0, resetCreditsAvailable: 0),
            accountID: CodexAccount.defaultID
        )

        XCTAssertEqual(try XCTUnwrap(manager.scheduledRefreshInterval), 60, accuracy: 0.01)
        XCTAssertEqual(manager.effectiveRefreshReason, AdaptiveRefreshReason.recentQuotaMovement.displayText)
    }

    func testAdaptiveSchedulerUsesInjectedPowerAndThermalSignals() {
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            savedRefreshInterval: .adaptive,
            schedulesAutoRefresh: true,
            adaptivePowerState: {
                AdaptiveRefreshPowerState(
                    isOnBattery: false,
                    isLowPowerModeEnabled: false,
                    thermalState: .serious
                )
            }
        )

        XCTAssertEqual(manager.scheduledRefreshInterval, 1_800)
        XCTAssertEqual(manager.effectiveRefreshReason, AdaptiveRefreshReason.thermalPressure.displayText)
    }

    func testExplicitActionsBypassCadenceWithoutMakingPopoverCredentialReadsInteractive() async {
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
            savedRefreshInterval: .adaptive
        )

        await manager.refreshForExplicitAction(.popoverOpened)
        await manager.refreshForExplicitAction(.manualRefresh)

        XCTAssertEqual(claude.refreshTriggers, [.background, .userInitiated])
    }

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

    func testWakeRefreshesWhenEnabledCachedDataIsTenMinutesOld() async {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let staleMetrics = UsageMetrics(
            service: .xai,
            weeklyLimit: UsageLimit(used: 1, total: 10, resetTime: now),
            lastUpdated: now.addingTimeInterval(-RefreshInterval.tenMinutes.seconds)
        )
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            hidden: [.codexCli],
            preload: [.xai: staleMetrics]
        )

        await manager.refreshAfterWakeIfNeeded(now: now)

        XCTAssertEqual(cursor.fetchCount, 1)
    }

    func testWakeDoesNotRefreshFreshOrManualOnlyData() async {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let freshMetrics = UsageMetrics(
            service: .xai,
            weeklyLimit: UsageLimit(used: 1, total: 10, resetTime: now),
            lastUpdated: now.addingTimeInterval(-RefreshInterval.tenMinutes.seconds + 1)
        )
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            hidden: [.codexCli],
            preload: [.xai: freshMetrics]
        )

        await manager.refreshAfterWakeIfNeeded(now: now)
        XCTAssertEqual(cursor.fetchCount, 0)

        manager.metrics[.xai] = UsageMetrics(
            service: .xai,
            weeklyLimit: freshMetrics.weeklyLimit,
            lastUpdated: now.addingTimeInterval(-RefreshInterval.tenMinutes.seconds)
        )
        manager.refreshInterval = .manual
        await manager.refreshAfterWakeIfNeeded(now: now)

        XCTAssertEqual(cursor.fetchCount, 0)
    }

    func testWakeIgnoresMissingMetricsForInaccessibleCodexAccounts() async {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let freshMetrics = UsageMetrics(
            service: .xai,
            weeklyLimit: UsageLimit(used: 1, total: 10, resetTime: now),
            lastUpdated: now
        )
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            preload: [.xai: freshMetrics]
        )

        await manager.refreshAfterWakeIfNeeded(now: now)

        XCTAssertEqual(cursor.fetchCount, 0)
    }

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

    /// Builds a manager whose three refresh phases all run — and whose simple
    /// provider always fails — so a test only has to say how Claude and Codex
    /// behave. The shared probe holds every leg open until all three are in
    /// flight, which is what makes completion order genuinely non-deterministic.
    private func makeAllPhasesFailingManager(
        claudeResult: Result<UsageMetrics, Error>,
        codexResult: Result<UsageMetrics, Error>
    ) throws -> (manager: UsageDataManager, sharedStore: SharedDataStore) {
        let accountSuite = "UsageDataManagerTests-phase-order-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let probe = ConcurrencyProbe(expected: 3)

        let claude = StubClaudeProvider(hasAccess: true, result: claudeResult)
        claude.probe = probe
        let codex = StubProvider(hasAccess: true, result: codexResult)
        codex.probe = probe
        let cursor = StubProvider(hasAccess: true, result: .failure(TaggedError(tag: "simple")))
        cursor.probe = probe

        return makeManager(
            codex: codex,
            cursor: cursor,
            claude: claude,
            claudeCodeAccountStore: ClaudeCodeAccountStore(userDefaults: accountDefaults),
            hidden: [.openRouter]
        )
    }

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
