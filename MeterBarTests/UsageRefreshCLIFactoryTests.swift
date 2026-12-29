import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

@MainActor
final class UsageRefreshCLIFactoryTests: XCTestCase {

    // MARK: Internal

    override func tearDownWithError() throws {
        for name in suiteNames {
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
        }
        // Health records are written on a background queue; a write still in
        // flight recreates files inside the directory being removed.
        parseHealthStores.forEach { $0.flushPendingWrites() }
        parseHealthStores = []
        for directory in directories {
            try FileManager.default.removeItem(at: directory)
        }
        suiteNames = []
        directories = []
    }

    func testZaiRegionChangeRetriesRejectedKeyThroughActualManager() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let keychain = KeychainManager(
            backend: SeededKeychainBackend(),
            currentService: "test.zai.region",
            legacyServices: []
        )
        XCTAssertTrue(keychain.save(key: ZaiCodingPlanService.keychainKey, value: "fixture-key"))
        let service = ZaiCodingPlanService(
            keychain: keychain,
            fetchData: { request in
                guard request.url?.host == ZaiCodingPlanRegion.mainland.host else {
                    throw ServiceError.notAuthenticated
                }
                return Data(
                    #"{"code":200,"success":true,"data":{"limits":[{"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":12}]}}"#
                        .utf8
                )
            },
            region: { ZaiRegionSetting.current(directory: directory) }
        )
        let fixture = try makeFixture(
            accounts: [],
            additionalSimpleProviders: [.zaiCodingPlan: service],
            enabledSimpleProvider: .zaiCodingPlan
        )
        await fixture.manager.refresh(service: .zaiCodingPlan)
        XCTAssertFalse(service.hasAccess)
        XCTAssertNil(fixture.manager.metrics[.zaiCodingPlan])
        service.saveRegion(.international, directory: directory)
        XCTAssertFalse(service.hasAccess, "Reselecting the rejected region must not clear its failure")
        service.saveRegion(.mainland, directory: directory)
        XCTAssertTrue(service.hasAccess, "The same saved key may work at the correct regional endpoint")
        XCTAssertNil(service.lastError)
        await fixture.manager.refresh(service: .zaiCodingPlan)
        XCTAssertEqual(fixture.manager.metrics[.zaiCodingPlan]?.sessionLimit?.used, 12)
        fixture.store.flushPendingWrites()
        XCTAssertEqual(fixture.store.loadMetrics()[.zaiCodingPlan]?.sessionLimit?.used, 12)
    }

    func testClaudePlatformRefreshKeepsTheLastGoodCreditWhenTheConsoleFailsAndSkipsWhenDisabled() async throws {
        let keychain = KeychainManager(
            backend: SeededKeychainBackend(),
            currentService: "test.claudeplatform.refresh",
            legacyServices: []
        )
        XCTAssertTrue(keychain.save(key: ClaudePlatformService.keychainKey, value: "sk-ant-sid01-fixture"))
        let requests = LockedCounter()
        let failing = LockedFlag()
        let org = "22222222-2222-4222-8222-222222222222"
        let service = ClaudePlatformService(
            keychain: keychain,
            fetch: { request in
                requests.increment()
                if failing.value { return .init(data: Data(), statusCode: 503) }
                let path = request.url?.path ?? ""
                if path == "/api/organizations" {
                    return .init(data: Data(#"[{"uuid":"\#(org)","name":"Org","capabilities":["api"]}]"#.utf8), statusCode: 200)
                }
                if path.hasSuffix("/prepaid/credits") {
                    return .init(
                        data: Data(
                            #"{"amount":10000,"currency":"USD","tranches":[{"remaining_amount_minor_units":2500,"granted_amount_minor_units":10000,"program_id":"api_credits"}],"promo_tranches":[]}"#
                                .utf8
                        ),
                        statusCode: 200
                    )
                }
                return .init(data: Data(#"{"amount":0}"#.utf8), statusCode: 200)
            },
            settingsDirectory: nil
        )

        let disabled = try makeFixture(accounts: [], additionalSimpleProviders: [.claudePlatform: service])
        await disabled.manager.refresh(service: .claudePlatform)
        XCTAssertEqual(requests.value, 0, "a disabled provider performs no credential reads or requests")

        let fixture = try makeFixture(
            accounts: [],
            additionalSimpleProviders: [.claudePlatform: service],
            enabledSimpleProvider: .claudePlatform
        )
        await fixture.manager.refresh(service: .claudePlatform)
        XCTAssertEqual(fixture.manager.metrics[.claudePlatform]?.weeklyLimit?.used ?? 0, 75, accuracy: 0.0001)

        failing.value = true
        await fixture.manager.refresh(service: .claudePlatform)
        XCTAssertEqual(
            fixture.manager.metrics[.claudePlatform]?.weeklyLimit?.used ?? 0, 75, accuracy: 0.0001,
            "a Console outage keeps the last good reading"
        )
        XCTAssertTrue(service.hasAccess, "an outage is not a credential problem")
        fixture.store.flushPendingWrites()
        XCTAssertNotNil(fixture.store.loadMetrics()[.claudePlatform])
    }

    func testRefreshThatCannotWriteTheSharedCacheDoesNotReportSuccess() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file)
        directories.append(file)

        let response = try await runEngine(sharedDirectory: file)

        XCTAssertEqual(response.outcome, .refreshFailed)
        XCTAssertEqual(response.outcome.exitCode, 13)
        let message = try XCTUnwrap(response.message)
        XCTAssertTrue(message.hasPrefix("The providers answered, but the shared cache could not be written"), message)
    }

    func testRefreshThatWritesTheSharedCacheReportsSuccess() async throws {
        let response = try await runEngine(sharedDirectory: nil)

        XCTAssertEqual(response.outcome, .success)
        XCTAssertNil(response.message)
    }

    /// The CLI refreshes as soon as it has built the manager, before Cursor's
    /// construction-time access check has landed.
    func testImmediateRefreshWaitsForTheInitialCursorAccessCheck() async throws {
        let usageRequests = LockedCounter()
        let fixture = try makeFixture(
            accounts: [],
            enabledSimpleProvider: .xai,
            cursor: makeSlowStartingCursor(usageRequests: usageRequests)
        )

        await fixture.manager.refreshAll()
        fixture.store.flushPendingWrites()

        XCTAssertEqual(usageRequests.value, 1, "The Cursor leg must be fetched, not skipped as signed out")
        XCTAssertNotNil(fixture.manager.metrics[.xai])
        XCTAssertNotNil(fixture.store.loadMetrics()[.xai])
    }

    func testImmediateSingleProviderRefreshWaitsForTheInitialCursorAccessCheck() async throws {
        let usageRequests = LockedCounter()
        let fixture = try makeFixture(
            accounts: [],
            enabledSimpleProvider: .xai,
            cursor: makeSlowStartingCursor(usageRequests: usageRequests)
        )

        await fixture.manager.refresh(service: .xai)
        fixture.store.flushPendingWrites()

        XCTAssertEqual(usageRequests.value, 1, "The Cursor leg must be fetched, not skipped as signed out")
        XCTAssertNotNil(fixture.manager.metrics[.xai])
        XCTAssertNotNil(fixture.store.loadMetrics()[.xai])
    }

    func testFactoryRefreshesOnlyConfiguredEnabledKeysInProjectedOrder() async throws {
        let first = OpenRouterAccount(id: UUID(), name: "First key")
        let second = OpenRouterAccount(id: UUID(), name: "Second key")
        let disabled = OpenRouterAccount(id: UUID(), name: "Disabled key", isEnabled: false)
        var defaultAccount = OpenRouterAccount.defaultAccount
        defaultAccount.name = "Renamed default"
        defaultAccount.isEnabled = false
        let fixture = try makeFixture(accounts: [second, defaultAccount, disabled, first])

        await fixture.manager.refreshAll()
        fixture.store.flushPendingWrites()

        XCTAssertEqual(Set(fixture.provider.fetched.map(\.id)), Set([second.id, first.id]))
        XCTAssertEqual(Set(fixture.provider.probed.map(\.id)), Set([second.id, first.id]))
        XCTAssertEqual(Set(fixture.manager.openRouterAccountMetrics.keys), Set([second.id, first.id]))
        XCTAssertEqual(fixture.manager.metrics[.openRouter]?.sessionLimit?.used, 20)
        XCTAssertEqual(fixture.store.loadMetrics()[.openRouter]?.sessionLimit?.used, 20)
        let snapshots = fixture.store.loadAccountMetrics()
        XCTAssertEqual(snapshots.map(\.id), [second.id, first.id])
        XCTAssertEqual(snapshots.map(\.name), ["Second key", "First key"])
        XCTAssertEqual(snapshots.map(\.metrics.service), [.openRouter, .openRouter])
    }

    func testFactoryUsesExplicitRenamedDefaultAndPreservesItsSnapshot() async throws {
        var account = OpenRouterAccount.defaultAccount
        account.name = "Configured default"
        let fixture = try makeFixture(accounts: [account])

        await fixture.manager.refreshAll()
        fixture.store.flushPendingWrites()

        XCTAssertEqual(fixture.provider.fetched, [account])
        let snapshot = try XCTUnwrap(fixture.store.loadAccountMetrics().first)
        XCTAssertEqual(snapshot.id, account.id)
        XCTAssertEqual(snapshot.name, "Configured default")
        XCTAssertEqual(snapshot.metrics.service, .openRouter)
        XCTAssertEqual(snapshot.metrics.sessionLimit?.used, fixture.manager.metrics[.openRouter]?.sessionLimit?.used)
        XCTAssertEqual(snapshot.metrics.lastUpdated, fixture.manager.metrics[.openRouter]?.lastUpdated)
    }

    func testFactoryDoesNotRefreshAbsentDefaultWithCustomOnlyProjection() async throws {
        let account = OpenRouterAccount(id: UUID(), name: "Only key")
        let fixture = try makeFixture(accounts: [account])

        await fixture.manager.refreshAll()
        fixture.store.flushPendingWrites()

        XCTAssertEqual(fixture.provider.fetched, [account])
        XCTAssertEqual(fixture.store.loadAccountMetrics().map(\.id), [account.id])
    }

    func testFactoryDoesNotProbeOrFetchAnEmptyAuthoritativeProjection() async throws {
        let fixture = try makeFixture(accounts: [])

        await fixture.manager.refreshAll()
        fixture.store.flushPendingWrites()

        XCTAssertTrue(fixture.provider.probed.isEmpty)
        XCTAssertTrue(fixture.provider.fetched.isEmpty)
        XCTAssertTrue(fixture.manager.openRouterAccountMetrics.isEmpty)
        XCTAssertNil(fixture.manager.metrics[.openRouter])
        XCTAssertNil(fixture.store.loadMetrics()[.openRouter])
        XCTAssertTrue(fixture.store.loadAccountMetrics().isEmpty)
    }

    func testFactoryHonorsInjectedSimpleProviderMembershipIncludingEmptyDictionary() async throws {
        for service in [ServiceType.kimiCode, .zaiCodingPlan, .githubCopilot, .museCode, .museApp] {
            let provider = SimpleProvider(service: service)
            let injected = try makeFixture(
                accounts: [],
                additionalSimpleProviders: [service: provider],
                enabledSimpleProvider: service
            )
            await injected.manager.refreshAll()
            injected.store.flushPendingWrites()
            XCTAssertEqual(provider.fetchCount, 1)
            XCTAssertEqual(injected.manager.metrics[service]?.sessionLimit?.used, 73)
            XCTAssertEqual(injected.store.loadMetrics()[service]?.sessionLimit?.used, 73)

            let omitted = try makeFixture(accounts: [], additionalSimpleProviders: [:], enabledSimpleProvider: service)
            await omitted.manager.refreshAll()
            omitted.store.flushPendingWrites()
            XCTAssertEqual(provider.fetchCount, 1, "An empty injected table must not refresh an omitted provider")
            XCTAssertNil(omitted.manager.metrics[service])
            XCTAssertNil(omitted.store.loadMetrics()[service])
        }
    }

    // MARK: Private

    private struct Fixture {
        let manager: UsageDataManager
        let store: SharedDataStore
        let provider: OpenRouterProvider
    }

    private final class OpenRouterProvider: OpenRouterUsageProviding {

        // MARK: Lifecycle

        init(accounts: [OpenRouterAccount]) {
            self.metrics = Dictionary(uniqueKeysWithValues: accounts.enumerated().map { index, account in
                (account.id, UsageMetrics(
                    service: .openRouter,
                    sessionLimit: UsageLimit(used: Double(index + 1) * 20, total: 100, resetTime: nil)
                ))
            })
        }

        // MARK: Internal

        private(set) var probed: [OpenRouterAccount] = []
        private(set) var fetched: [OpenRouterAccount] = []

        /// No observations means no production ledger read/write.
        var latestAccountObservations: [UUID: ProviderUsageObservation] {
            [:]
        }

        func canAccess(account: OpenRouterAccount) -> Bool {
            probed.append(account)
            return true
        }

        func fetchUsageMetrics(account: OpenRouterAccount) async throws -> UsageMetrics {
            fetched.append(account)
            return try XCTUnwrap(metrics[account.id], "Factory fetched an unconfigured key")
        }

        // MARK: Private

        private let metrics: [UUID: UsageMetrics]

    }

    private final class SimpleProvider: SimpleUsageProviding {
        let service: ServiceType

        init(service: ServiceType) {
            self.service = service
        }
        var hasAccess: Bool {
            true
        }

        var latestUsageObservation: ProviderUsageObservation? {
            nil
        }

        private(set) var fetchCount = 0

        func fetchUsageMetrics() async throws -> UsageMetrics {
            fetchCount += 1
            return UsageMetrics(
                service: service,
                sessionLimit: UsageLimit(used: 73, total: 100, resetTime: nil)
            )
        }
    }

    private final class UnusedProvider: SimpleUsageProviding, CodexUsageProviding,
        GrokUsageProviding, ClaudeCodeUsageProviding {

        // MARK: Internal

        var hasAccess: Bool {
            false
        }

        var accountAuthStates: [UUID: ClaudeCodeAuthState] {
            [:]
        }

        var latestUsageObservation: ProviderUsageObservation? {
            nil
        }

        nonisolated func canAccess(account _: CodexAccount) async -> Bool {
            false
        }

        func canAccess(account _: GrokAccount) -> Bool {
            false
        }

        func fetchUsageMetrics() async throws -> UsageMetrics {
            try unexpectedFetch()
        }

        func fetchUsageMetrics(account _: CodexAccount) async throws -> UsageMetrics {
            try unexpectedFetch()
        }

        func fetchUsageMetrics(account _: GrokAccount) async throws -> UsageMetrics {
            try unexpectedFetch()
        }

        func fetchUsageMetrics(account _: ClaudeCodeAccount) async throws -> UsageMetrics {
            try unexpectedFetch()
        }

        // MARK: Private

        private func unexpectedFetch() throws -> UsageMetrics {
            XCTFail("A hidden provider must not be fetched")
            throw ServiceError.notAuthenticated
        }
    }

    private struct NoCredentialSwitcher: AccountCredentialSwitching {
        func switchCredentials(for _: AccountFailoverEvent) async throws {
            XCTFail("Factory fixtures must not switch credentials")
        }
    }

    private struct NoNotifier: AccountFailoverNotifying {
        func prepareForAutomaticSwitch() async -> Bool {
            XCTFail("Factory fixtures must not request notification permission")
            return false
        }

        func notify(_: AccountFailoverEvent) async -> Bool {
            XCTFail("Factory fixtures must not notify")
            return false
        }
    }

    private var suiteNames: [String] = []
    private var directories: [URL] = []
    private var parseHealthStores: [ProviderParseHealthStore] = []

    private func makeFixture(
        accounts: [OpenRouterAccount],
        additionalSimpleProviders: [ServiceType: SimpleUsageProviding]? = nil,
        enabledSimpleProvider: ServiceType? = nil,
        cursor: SimpleUsageProviding? = nil,
        sharedDirectory: URL? = nil
    ) throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("UsageRefreshCLIFactoryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let defaults = try makeDefaults()
        let store = SharedDataStore(directoryOverride: sharedDirectory ?? directory) {}
        let parseHealth = ProviderParseHealthStore(userDefaults: defaults, sharedDirectoryOverride: directory)
        parseHealthStores.append(parseHealth)
        let unused = UnusedProvider()
        let provider = OpenRouterProvider(accounts: accounts)
        let failover = try AccountFailoverCoordinator(
            settings: AccountFailoverSettingsStore(userDefaults: makeDefaults()),
            claudeAccounts: ClaudeCodeAccountStore(accounts: []),
            codexAccounts: CodexAccountStore(accounts: []),
            credentialSwitcher: NoCredentialSwitcher(),
            notifier: NoNotifier()
        )
        let dependencies = UsageRefreshCLI.ManagerDependencies(
            codex: unused,
            cursor: cursor ?? unused,
            additionalSimpleProviders: additionalSimpleProviders ?? [
                .kimiCode: unused,
                .zaiCodingPlan: unused,
                .githubCopilot: unused,
                .museCode: unused,
                .museApp: unused,
                .claudePlatform: unused,
                .antigravity: unused,
            ],
            openRouter: provider,
            grok: unused,
            claude: unused,
            preferences: defaults,
            cacheDefaults: defaults,
            parseHealth: parseHealth,
            failover: failover
        )
        let configuration = UsageRefreshConfigurationStore.Snapshot(
            hiddenServices: Set(ServiceType.allCases)
                .subtracting([.openRouter] + (enabledSimpleProvider.map { [$0] } ?? [])),
            claudeAccounts: [],
            codexAccounts: [],
            grokAccounts: [],
            openRouterAccounts: accounts
        )
        let manager = UsageRefreshCLI.makeManager(
            sharedStore: store,
            configuration: configuration,
            dependencies: dependencies
        )
        return Fixture(manager: manager, store: store, provider: provider)
    }

    /// One enabled, answering provider run through the engine the CLI builds.
    private func runEngine(sharedDirectory: URL?) async throws -> RefreshCLIResponse {
        let fixture = try makeFixture(
            accounts: [],
            additionalSimpleProviders: [.zaiCodingPlan: SimpleProvider(service: .zaiCodingPlan)],
            enabledSimpleProvider: .zaiCodingPlan,
            sharedDirectory: sharedDirectory
        )
        let lockURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("refresh-\(UUID().uuidString).lock")
        directories.append(lockURL)
        let engine = UsageRefreshCLI.makeEngine(
            manager: fixture.manager,
            sharedStore: fixture.store,
            lock: WakeLock(lockURL: lockURL, legacyLockURLs: [], holderKind: .cli),
            timeout: 10
        )
        return await engine.run().response
    }

    /// A real Cursor service whose credential read resolves later than the
    /// refresh path reaches its access gates. Both percentage fields are set so
    /// the payload yields no counter observation, which would write the
    /// production usage ledger.
    private func makeSlowStartingCursor(usageRequests: LockedCounter) -> CursorLocalService {
        CursorLocalService(
            fetchData: { request in
                if request.url?.path == "/api/usage-summary" { usageRequests.increment() }
                return Data(
                    #"{"individualUsage":{"plan":{"used":60,"limit":750,"autoPercentUsed":8,"apiPercentUsed":4}}}"#.utf8
                )
            },
            credentialReader: { _, _ in
                Thread.sleep(forTimeInterval: 0.3)
                return .credentials(userID: "fixture-user", token: "fixture-token")
            }
        )
    }

    private func makeDefaults() throws -> UserDefaults {
        let name = "UsageRefreshCLIFactoryTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defaults.removePersistentDomain(forName: name)
        suiteNames.append(name)
        return defaults
    }

}

private nonisolated final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

private nonisolated final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false

    var value: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            stored = newValue
            lock.unlock()
        }
    }
}
