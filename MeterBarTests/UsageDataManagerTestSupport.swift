import Combine
import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// Fixtures shared by the `UsageDataManager` test classes.
@MainActor
class UsageDataManagerTestCase: XCTestCase {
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
    final class ConcurrencyProbe {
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

    final class StubClaudeProvider: ClaudeCodeUsageProviding {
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
    final class StubProvider: SimpleUsageProviding, CodexUsageProviding {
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

    enum StubError: Error { case fetchFailed }

    /// Carries a phase label so a test can assert *which* leg's failure ended up
    /// under its account key, rather than merely that some failure did.
    struct TaggedError: Error { let tag: String }

    final class MultiAccountCodexProvider: CodexUsageProviding {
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

    final class MultiAccountGrokProvider: GrokUsageProviding {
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

    var tempDirectory: URL!

    var createdSuiteNames: [String] = []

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
    func makeManager(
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
    func fetchStartSignal(_ description: String) -> XCTestExpectation {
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
    func waitForFetchStart(_ signal: XCTestExpectation) async {
        await fulfillment(of: [signal], timeout: 10)
    }

    /// Builds a manager whose three refresh phases all run — and whose simple
    /// provider always fails — so a test only has to say how Claude and Codex
    /// behave. The shared probe holds every leg open until all three are in
    /// flight, which is what makes completion order genuinely non-deterministic.
    func makeAllPhasesFailingManager(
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
}
