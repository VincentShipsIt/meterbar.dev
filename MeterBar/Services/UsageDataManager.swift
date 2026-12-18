import Combine
import Foundation
import MeterBarShared
import os

/// The single-account provider surface `UsageDataManager` orchestrates (Cursor,
/// Kimi Code).
/// Behind a protocol so the manager's merge / graceful-degradation
/// logic can be tested with stub providers instead of the real network + local
/// credential files. Claude Code has its own account-aware path and is not part
/// of this seam.
protocol SimpleUsageProviding: AnyObject {
    var hasAccess: Bool { get }

    /// Returns once `hasAccess` is meaningful. A provider that checks access
    /// asynchronously at construction waits for that first check here, so the
    /// refresh gates do not read its initial `false` as "signed out".
    func prepareAccess() async

    func fetchUsageMetrics() async throws -> UsageMetrics

    /// The running counter this provider reported on its last successful poll,
    /// or nil if it has not polled successfully or publishes no such counter.
    ///
    /// Required, with no default: a provider that serves a running scalar and
    /// no history will not re-serve a day once it has passed, so the poll is
    /// the only point at which its spend can be captured for a dated series.
    /// One that publishes none returns nil and says why. Read after
    /// `fetchUsageMetrics()` rather than returned from it, because that return
    /// value is serialized into the app-group cache the widget and the CLI
    /// decode.
    var latestUsageObservation: ProviderUsageObservation? { get }

    /// Called after the ledger accepted `observation` and was saved. A provider
    /// whose reading marks an account change must keep marking until then.
    func didPersistUsageObservation(_ observation: ProviderUsageObservation)
}

/// `prepareAccess()` is defaulted because providers whose `hasAccess` is
/// computed on demand have nothing to prepare, and `didPersistUsageObservation`
/// because only a provider that marks series boundaries has state to clear.
/// `latestUsageObservation` is deliberately
/// not, so a new provider has to decide whether it has a counter to record
/// instead of silently opting out of the ledger.
extension SimpleUsageProviding {
    func prepareAccess() async {}
    func didPersistUsageObservation(_ observation: ProviderUsageObservation) {}
}

extension CursorLocalService: SimpleUsageProviding {}

protocol ClaudeCodeUsageProviding: AnyObject {
    var hasAccess: Bool { get }
    /// What the service last observed per account. `hasAccess` above describes
    /// only the default profile, so it cannot say why a secondary account's
    /// refresh failed — without this the manager would fall back to that
    /// account's cache with no way to mark the card as stale or logged out.
    var accountAuthStates: [UUID: ClaudeCodeAuthState] { get }
    func fetchUsageMetrics(account: ClaudeCodeAccount) async throws -> UsageMetrics
    func fetchUsageMetrics(
        account: ClaudeCodeAccount,
        trigger: ClaudeTokenRefreshTrigger
    ) async throws -> UsageMetrics
}

extension ClaudeCodeUsageProviding {
    func fetchUsageMetrics(
        account: ClaudeCodeAccount,
        trigger: ClaudeTokenRefreshTrigger
    ) async throws -> UsageMetrics {
        _ = trigger
        return try await fetchUsageMetrics(account: account)
    }
}

extension ClaudeCodeLocalService: ClaudeCodeUsageProviding {}

protocol CodexUsageProviding: AnyObject {
    /// `nonisolated` so the witness thunk forwards `account` without a main-actor
    /// entry hop — see the lifetime note on `CodexCliLocalService.canAccess`.
    /// The refresh legs call this off the main actor, which is exactly where a
    /// hopping thunk would strand the indirect argument.
    nonisolated func canAccess(account: CodexAccount) async -> Bool
    func fetchUsageMetrics(account: CodexAccount) async throws -> UsageMetrics
}

extension CodexCliLocalService: CodexUsageProviding {}

protocol GrokUsageProviding: AnyObject {
    func canAccess(account: GrokAccount) -> Bool
    func fetchUsageMetrics(account: GrokAccount) async throws -> UsageMetrics
}

extension GrokCLIUsageService: GrokUsageProviding {}

/// Account-aware seam for the OpenRouter API keys. `canAccess` is a sync,
/// prompt-free Keychain attribute probe (never a decrypt), so — unlike Codex's
/// async probe — it can gate the leg directly.
protocol OpenRouterUsageProviding: AnyObject {
    func canAccess(account: OpenRouterAccount) -> Bool
    func fetchUsageMetrics(account: OpenRouterAccount) async throws -> UsageMetrics
    /// Per-key running-spend observations from the most recent polls, keyed by
    /// account id. Read after the fan-out folds to build the ledger entry.
    var latestAccountObservations: [UUID: ProviderUsageObservation] { get }
}

extension OpenRouterService: OpenRouterUsageProviding {}

@MainActor
class UsageDataManager: ObservableObject {
    static let shared = UsageDataManager(demoMode: DemoMode.isActive)

    @Published private(set) var usageCache = UsageCache()
    /// Display-only projections. All stored entries use ProviderAccount keys.
    var metrics: [ServiceType: UsageMetrics] {
        get { usageCache.providerMetrics }
        set { usageCache.replaceProviderMetrics(newValue) }
    }
    var claudeCodeAccountMetrics: [UUID: UsageMetrics] {
        get { usageCache.accounts(for: .claudeCode) }
        set { usageCache.replaceAccounts(newValue, for: .claudeCode) }
    }
    /// Per-account auth/staleness, resolved once per refresh cycle. Drives the
    /// card overlay so a failed leg that falls back to cached numbers cannot
    /// render a green band as if it had just refreshed.
    @Published private(set) var claudeCodeAccountStates: [UUID: ClaudeCodeAuthState] = [:]
    var codexAccountMetrics: [UUID: UsageMetrics] {
        get { usageCache.accounts(for: .codexCli) }
        set { usageCache.replaceAccounts(newValue, for: .codexCli) }
    }
    var grokAccountMetrics: [UUID: UsageMetrics] {
        get { usageCache.accounts(for: .xai) }
        set { usageCache.replaceAccounts(newValue, for: .xai) }
    }
    /// Last good reading from the Cursor dashboard leg of xAI, kept so a transient
    /// failure does not drop legacy Cursor rows from the merged card.
    private var lastCursorMetrics: UsageMetrics?
    var openRouterAccountMetrics: [UUID: UsageMetrics] {
        get { usageCache.accounts(for: .openRouter) }
        set { usageCache.replaceAccounts(newValue, for: .openRouter) }
    }
    @Published var isLoading: Bool = false
    @Published private(set) var refreshFailures: [ProviderAccount: Error] = [:]
    /// Human-readable explanation for the interval currently installed. The
    /// Diagnostics page reads this value; no activity timestamps are exposed.
    private(set) var effectiveRefreshReason = "Fixed interval selected."

    /// Advances once per committed metric snapshot. Notification checks subscribe
    /// to this rather than polling on a timer, so a limit crossing is evaluated
    /// the moment a refresh lands instead of up to five minutes later.
    @Published private(set) var refreshGeneration: UInt64 = 0

    /// Per-account write generation for `codexAccountMetrics` /
    /// `grokAccountMetrics`, bumped by every write to that account's entry —
    /// a full-refresh phase's commit or a targeted reset-credit apply. Lets a
    /// refresh phase that started fetching before a redemption landed detect,
    /// at commit time, that its result is now stale for that one account —
    /// see `mergeAccountMetrics`. Claude and OpenRouter have no targeted
    /// writer racing their refresh, so they carry no generation of their own.
    private var codexAccountMetricsGeneration: [UUID: UInt64] = [:]
    private var grokAccountMetricsGeneration: [UUID: UInt64] = [:]

    @Published private var refreshIntervalRaw: Int {
        didSet {
            preferences.set(refreshIntervalRaw, forKey: StorageKeys.refreshInterval)
        }
    }

    var refreshInterval: RefreshInterval {
        get { RefreshInterval(rawValue: refreshIntervalRaw) ?? .defaultInterval }
        set {
            refreshIntervalRaw = newValue.rawValue
            setupAutoRefresh()
        }
    }

    private let claudeCodeService: ClaudeCodeUsageProviding
    /// The single-account providers, keyed by service. One table rather than a
    /// stored property per provider, so a new single-account provider is one
    /// entry here instead of another init parameter and `switch` arm.
    private let simpleProviders: [ServiceType: SimpleUsageProviding]
    private let codexCliService: CodexUsageProviding
    private let openRouterService: OpenRouterUsageProviding
    private let grokService: GrokUsageProviding
    private let claudeCodeAccountStore: ClaudeCodeAccountStore
    private let codexAccountStore: CodexAccountStore
    private let grokAccountStore: GrokAccountStore
    private let openRouterAccountStore: OpenRouterAccountStore
    private let providerVisibilityStore: ProviderVisibilityStore
    private let parseHealthStore: ProviderParseHealthStore
    private let refreshLockMode: UsageRefreshLockMode
    private let refreshLockFactory: @Sendable () -> WakeLock
    private let accountFailoverCoordinator: AccountFailoverCoordinator

    /// Where polled running counters are accumulated into a dated series.
    ///
    /// Its own artifact, not shared with the scan caches: those are derived
    /// from log files that can be re-read, while this ledger is the only copy
    /// of Cursor's and OpenRouter's history that will ever exist. `CostTracker`
    /// reads the same file back when it builds the published summary.
    private let usageLedgerStore: ProviderUsageLedgerStore?

    /// When true, the manager publishes the synthetic `DemoData` fixture and
    /// performs no real fetches, cache reads, or shared-store writes. Gated at
    /// `shared` on `DemoMode.isActive`; never touches real user data.
    private let demoMode: Bool

    private var refreshTimer: Timer?
    private(set) var scheduledRefreshInterval: TimeInterval?
    private(set) var scheduledRefreshRepeats = false
    private let cacheKey = StorageKeys.cachedUsageMetrics
    private let sharedStore: SharedDataStore
    private let preferences: UserDefaults
    private let cacheDefaults: UserDefaults
    private let adaptiveRefreshEngine: AdaptiveRefreshCadenceEngine
    private let adaptiveNow: @Sendable () -> Date
    private let adaptivePowerState: @Sendable () -> AdaptiveRefreshPowerState
    private var adaptiveQuotaSnapshot = AdaptiveQuotaSnapshot(values: [:])
    private var lastMeterBarInteractionAt: Date?
    private var lastQuotaMovementAt: Date?
    private var cadenceCancellables = Set<AnyCancellable>()

    /// Defaults wire the production singletons so `shared` behaves exactly as
    /// before; tests inject stub providers, an isolated `UserDefaults` suite, a
    /// temp-directory `SharedDataStore`, and disable the auto-refresh timer.
    /// The store defaults are `nil` sentinels resolved in the body because the
    /// MainActor-isolated singletons cannot appear in (nonisolated) default
    /// argument position.
    init(
        codexCliService: CodexUsageProviding? = nil,
        cursorService: SimpleUsageProviding = CursorLocalService.shared,
        additionalSimpleProviders: [ServiceType: SimpleUsageProviding]? = nil,
        openRouterService: OpenRouterUsageProviding = OpenRouterService.shared,
        grokService: GrokUsageProviding = GrokCLIUsageService.shared,
        claudeCodeService: ClaudeCodeUsageProviding = ClaudeCodeLocalService.shared,
        claudeCodeAccountStore: ClaudeCodeAccountStore? = nil,
        codexAccountStore: CodexAccountStore? = nil,
        grokAccountStore: GrokAccountStore? = nil,
        openRouterAccountStore: OpenRouterAccountStore? = nil,
        providerVisibilityStore: ProviderVisibilityStore? = nil,
        sharedStore: SharedDataStore = .shared,
        usageLedgerStore: ProviderUsageLedgerStore? = .applicationSupport,
        preferences: UserDefaults = .standard,
        cacheDefaults: UserDefaults = .standard,
        parseHealthStore: ProviderParseHealthStore? = nil,
        accountFailoverCoordinator: AccountFailoverCoordinator? = nil,
        schedulesAutoRefresh: Bool = true,
        refreshLockMode: UsageRefreshLockMode = .acquirePerRefresh,
        refreshLockFactory: @escaping @Sendable () -> WakeLock = {
            UsageRefreshLock.make(holderKind: .app)
        },
        adaptiveNow: @escaping @Sendable () -> Date = { Date() },
        adaptivePowerState: @escaping @Sendable () -> AdaptiveRefreshPowerState = {
            .current
        },
        demoMode: Bool = false
    ) {
        self.demoMode = demoMode
        self.usageLedgerStore = usageLedgerStore
        self.codexCliService = codexCliService ?? CodexCliLocalService.shared
        let additionalSimpleProviders = additionalSimpleProviders ?? [
            .kimiCode: KimiCodeService.shared,
            .zaiCodingPlan: ZaiCodingPlanService.shared,
            .githubCopilot: GitHubCopilotService.shared,
            .museCode: MuseCodeService.shared,
            .claudePlatform: ClaudePlatformService.shared,
            .antigravity: AntigravityService.shared,
        ]
        self.simpleProviders = additionalSimpleProviders.merging([.xai: cursorService]) { _, explicit in explicit }
        self.openRouterService = openRouterService
        self.grokService = grokService
        self.claudeCodeService = claudeCodeService
        self.claudeCodeAccountStore = claudeCodeAccountStore ?? .shared
        self.codexAccountStore = codexAccountStore ?? .shared
        self.grokAccountStore = grokAccountStore ?? .shared
        self.openRouterAccountStore = openRouterAccountStore ?? .shared
        self.providerVisibilityStore = providerVisibilityStore ?? .shared
        self.sharedStore = sharedStore
        self.preferences = preferences
        self.cacheDefaults = cacheDefaults
        self.parseHealthStore = parseHealthStore ?? .shared
        self.accountFailoverCoordinator = accountFailoverCoordinator ?? .shared
        self.refreshLockMode = refreshLockMode
        self.refreshLockFactory = refreshLockFactory
        self.adaptiveNow = adaptiveNow
        self.adaptivePowerState = adaptivePowerState
        adaptiveRefreshEngine = AdaptiveRefreshCadenceEngine(now: adaptiveNow)
        refreshIntervalRaw = Self.savedRefreshInterval(in: preferences).rawValue

        guard !demoMode else {
            // Publish the synthetic fixture and stop: no cached reads, no
            // per-account metrics, no auto-refresh timer. Real caches are left
            // untouched so a normal launch is unaffected.
            metrics = DemoData.metrics()
            return
        }

        loadCachedData()
        loadCachedAccountMetrics()
        adaptiveQuotaSnapshot = makeAdaptiveQuotaSnapshot()
        if schedulesAutoRefresh {
            observeAdaptivePowerChanges()
            setupAutoRefresh()
        }
    }

    /// Refresh every enabled provider, preserving each provider's last-known-good
    /// metrics when its fetch fails.
    ///
    /// Returns a per-provider report. UI call sites can ignore it; `meterbar
    /// refresh` uses it to report refreshed/failed/skipped state without
    /// re-deriving truth from an aggregate failure.
    @discardableResult
    func refreshForExplicitAction(
        _ action: AdaptiveRefreshTrigger
    ) async -> UsageRefreshReport {
        guard action != .scheduled else {
            return await refreshAll(trigger: .background)
        }
        lastMeterBarInteractionAt = adaptiveNow()
        // Popover open bypasses cadence but retains the background credential
        // policy: merely viewing MeterBar must not raise a Keychain prompt.
        // The Refresh buttons carry stronger intent and may request access.
        let tokenTrigger: ClaudeTokenRefreshTrigger = action == .manualRefresh
            ? .userInitiated
            : .background
        return await refreshAll(trigger: tokenTrigger)
    }

    @discardableResult
    func refreshAll(
        trigger: ClaudeTokenRefreshTrigger = .background
    ) async -> UsageRefreshReport {
        let startedAt = Date()
        guard !demoMode else {
            return UsageRefreshReport(
                startedAt: startedAt,
                finishedAt: Date(),
                outcomes: ServiceType.allCases.map {
                    ProviderRefreshOutcome(
                        provider: $0,
                        state: .skipped,
                        reason: Self.demoModeReason,
                        servedFromCache: metrics[$0] != nil,
                        lastUpdated: metrics[$0]?.lastUpdated
                    )
                }
            )
        }
        defer { rescheduleAdaptiveRefreshIfNeeded() }
        guard !isLoading else {
            return skippedRefreshReport(startedAt: startedAt, enabledReason: "Another refresh is already running.")
        }

        let refreshLock: WakeLock?
        switch await acquireRefreshLock() {
        case let .acquired(lock):
            refreshLock = lock
        case let .skipped(reason):
            return skippedRefreshReport(startedAt: startedAt, enabledReason: reason)
        }
        defer { refreshLock?.release() }

        isLoading = true
        defer { isLoading = false }
        var newMetrics: [ServiceType: UsageMetrics] = [:]
        var states: [ServiceType: (state: ProviderRefreshState, reason: String?)] = [:]

        let hasEnabledClaudeAccount = !claudeCodeAccountStore.enabledAccounts.isEmpty
        let hasEnabledCodexAccount = !codexAccountStore.enabledAccounts.isEmpty
        let hasEnabledGrokAccount = !grokAccountStore.enabledAccounts.isEmpty
        let hasEnabledOpenRouterKey = !openRouterAccountStore.enabledAccounts.isEmpty

        // The four phases own disjoint state, so they run concurrently: a cycle
        // now costs the slowest phase instead of their sum. Every published
        // assignment is deferred until all four have collected, which
        // is what lets the account fetchers keep reading the *previous* cache for
        // their graceful-degradation fallbacks.
        async let claudeFetch = claudeAccountFetch(
            isEnabled: providerVisibilityStore.isEnabled(.claudeCode) && hasEnabledClaudeAccount,
            trigger: trigger
        )
        async let codexFetch = codexAccountFetch(
            isEnabled: providerVisibilityStore.isEnabled(.codexCli) && hasEnabledCodexAccount
        )
        async let grokFetch = grokAccountFetch(
            isEnabled: providerVisibilityStore.isEnabled(.xai) && hasEnabledGrokAccount
        )
        async let openRouterFetch = openRouterAccountFetch(
            isEnabled: providerVisibilityStore.isEnabled(.openRouter) && hasEnabledOpenRouterKey
        )
        async let simpleFetch = refreshSimpleProviders()

        let claudeResult = await claudeFetch
        let fetchedCodex = await codexFetch
        let fetchedGrok = await grokFetch
        let openRouterResult = await openRouterFetch
        let simpleResults = await simpleFetch
        let codexResult = fetchedCodex.map {
            acceptedAccountFetch($0, for: .codexCli, revisions: codexAccountStore.credentialRevisions)
        }
        let grokResult = fetchedGrok.map {
            acceptedAccountFetch($0, for: .xai, revisions: grokAccountStore.credentialRevisions)
        }

        var nextFailures = refreshFailures
        for service: ServiceType in [.claudeCode, .codexCli, .openRouter] {
            nextFailures.removeValue(forKey: ProviderAccount(service: service, scope: .providerWide))
        }
        installAccountFailures(claudeResult, for: .claudeCode, into: &nextFailures)
        installAccountFailures(codexResult, for: .codexCli, into: &nextFailures)
        installAccountFailures(grokResult, for: .xai, into: &nextFailures)
        installAccountFailures(openRouterResult, for: .openRouter, into: &nextFailures)
        for service in simpleServices {
            nextFailures[ProviderAccount(service: service, scope: .providerWide)] = simpleResults.failures[service]
        }
        refreshFailures = nextFailures

        // Batch every cache mutation into one local copy so `@Published usageCache`
        // publishes once per refresh instead of five times (avoiding redundant
        // SwiftUI redraws and StatusItemPresenter probe spawns).
        var nextCache = usageCache

        // Claude Code metrics (local files). Its auth states and skip reason
        // differ; Codex, Grok, and OpenRouter share `foldUniformAccountPhase`.
        if let claudeResult {
            nextCache.replaceAccounts(claudeResult.metrics, for: .claudeCode)
            claudeCodeAccountStates = claudeResult.accountStates

            if let representativeMetrics = representativeClaudeCodeMetrics(from: claudeResult.metrics) {
                newMetrics[.claudeCode] = representativeMetrics
            } else if let cachedMetrics = self.metrics[.claudeCode] {
                newMetrics[.claudeCode] = cachedMetrics
            }
            states[.claudeCode] = accountFetchState(claudeResult)
        } else {
            nextCache.replaceAccounts([:], for: .claudeCode)
            claudeCodeAccountStates = [:]
            states[.claudeCode] = (.skipped, claudeCodeSkipReason(hasEnabledAccount: hasEnabledClaudeAccount))
        }

        foldUniformAccountPhase(
            .codexCli,
            result: codexResult,
            // Reads the staged cache rather than `$0.metrics`: `storeAccountMetrics`
            // below runs first and may have preserved a newer targeted write
            // for one account, and the representative must reflect that
            // merged snapshot, not this fetch's raw (possibly now-stale) result.
            representative: { _ in representativeCodexMetrics(from: nextCache.accounts(for: .codexCli)) },
            storeAccountMetrics: { result in
                let merged = mergeAccountMetrics(
                    fetched: result?.metrics ?? [:],
                    current: nextCache.accounts(for: .codexCli),
                    startGenerations: result?.metricsGenerationAtStart,
                    currentGenerations: codexAccountMetricsGeneration
                )
                nextCache.replaceAccounts(merged, for: .codexCli)
            },
            newMetrics: &newMetrics,
            states: &states
        )

        foldUniformAccountPhase(
            .xai,
            result: grokResult,
            // See the matching comment on the Codex phase above.
            representative: { _ in representativeGrokMetrics(from: nextCache.accounts(for: .xai)) },
            storeAccountMetrics: { result in
                let merged = mergeAccountMetrics(
                    fetched: result?.metrics ?? [:],
                    current: nextCache.accounts(for: .xai),
                    startGenerations: result?.metricsGenerationAtStart,
                    currentGenerations: grokAccountMetricsGeneration
                )
                nextCache.replaceAccounts(merged, for: .xai)
            },
            newMetrics: &newMetrics,
            states: &states
        )

        foldUniformAccountPhase(
            .openRouter,
            result: openRouterResult,
            representative: { representativeOpenRouterMetrics(from: $0.metrics) },
            storeAccountMetrics: { nextCache.replaceAccounts($0?.metrics ?? [:], for: .openRouter) },
            newMetrics: &newMetrics,
            states: &states
        )

        // Simple (single-account) providers. On failure the final merge loop
        // below preserves any cached metrics (graceful degradation).
        foldCursorSource(simpleResults, newMetrics: &newMetrics, states: &states)
        newMetrics.merge(simpleResults.metrics.filter { $0.key != .xai }) { _, refreshed in refreshed }
        states.merge(simpleResults.states.filter { $0.key != .xai }) { _, refreshed in refreshed }

        // Merge new metrics with existing cached metrics for services that failed to fetch
        for service in ServiceType.allCases where providerVisibilityStore.isEnabled(service) {
            if service == .claudeCode, !hasEnabledClaudeAccount { continue }
            // Account caches are merged during their provider-specific refresh.
            if service == .codexCli || service == .openRouter { continue }
            // Grok accounts degrade through their own cache; the merged card
            // only falls back to its last reading when no Grok data exists.
            if service == .xai, hasEnabledGrokAccount, !nextCache.accounts(for: .xai).isEmpty { continue }
            if newMetrics[service] == nil, let cachedMetric = self.metrics[service] {
                newMetrics[service] = cachedMetric
            }
        }

        nextCache.replaceProviderMetrics(newMetrics)
        usageCache = nextCache
        publishMetrics()
        await accountFailoverCoordinator.evaluate(
            claudeMetrics: claudeCodeAccountMetrics,
            codexMetrics: codexAccountMetrics,
            evidence: AccountFailoverRefreshEvidence(
                claudeSuccessfulAccountIDs: claudeResult?.successfulAccountIDs ?? [],
                codexSuccessfulAccountIDs: codexResult?.successfulAccountIDs ?? []
            )
        )

        return UsageRefreshReport(
            startedAt: startedAt,
            finishedAt: Date(),
            outcomes: states.map { service, state in
                ProviderRefreshOutcome(
                    provider: service,
                    state: state.state,
                    reason: state.reason,
                    servedFromCache: state.state != .refreshed && newMetrics[service] != nil,
                    lastUpdated: newMetrics[service]?.lastUpdated
                )
            }
        )
    }

    private static let disabledReason = "Provider is turned off in MeterBar."
    private static let demoModeReason = "Demo mode is showing sample data."
    private static let notSignedInReason = "No readable credentials for this provider."
    private static let noEnabledAccountsReason = "No enabled accounts for this provider."
    private static let refreshContendedReason = "Another MeterBar refresh is already running."
    private static let refreshLockUnavailableReason = "The shared MeterBar refresh lock is unavailable."

    /// Folds one Codex/Grok/OpenRouter-shaped account phase into the committed
    /// snapshot: publish the fetch result and its representative, or clear the
    /// phase's caches and mark it skipped when it never ran (disabled or no
    /// enabled accounts). Claude has its own block above.
    private func foldUniformAccountPhase(
        _ service: ServiceType,
        result: AccountFetchResult?,
        representative: (AccountFetchResult) -> UsageMetrics?,
        storeAccountMetrics: (AccountFetchResult?) -> Void,
        newMetrics: inout [ServiceType: UsageMetrics],
        states: inout [ServiceType: (state: ProviderRefreshState, reason: String?)]
    ) {
        if let result {
            storeAccountMetrics(result)
            if let representative = representative(result) {
                newMetrics[service] = representative
            }
            states[service] = accountFetchState(result)
        } else {
            storeAccountMetrics(nil)
            states[service] = (
                .skipped,
                providerVisibilityStore.isEnabled(service) ? Self.noEnabledAccountsReason : Self.disabledReason
            )
        }
    }

    /// Folds the Cursor dashboard leg into the xAI provider.
    ///
    /// xAI is one provider backed by two sources: the Grok CLI accounts (the
    /// account-aware phase) and the Cursor dashboard (a single-account
    /// "simple" leg keyed `.xai`). `XAIUsageMerger` draws the shared weekly
    /// pool once and keeps legacy Cursor monthly rows. A transient Cursor
    /// failure reuses its last good reading so the legacy rows do not flicker
    /// away; signing out of Cursor (a skip, not a failure) drops them.
    private func foldCursorSource(
        _ simpleResults: SimpleProviderRefresh,
        newMetrics: inout [ServiceType: UsageMetrics],
        states: inout [ServiceType: (state: ProviderRefreshState, reason: String?)]
    ) {
        let cursorState = simpleResults.states[.xai]
        var cursor = simpleResults.metrics[.xai]
        if let cursor {
            lastCursorMetrics = cursor
        } else if cursorState?.state == .failed {
            cursor = lastCursorMetrics
        } else {
            lastCursorMetrics = nil
        }
        if let merged = XAIUsageMerger.merge(grok: newMetrics[.xai], cursor: cursor) {
            newMetrics[.xai] = merged
        }

        let grokState = states[.xai]
        guard let cursorState else { return }
        guard let grokState else {
            states[.xai] = cursorState
            return
        }
        if grokState.state == .refreshed || cursorState.state == .refreshed {
            states[.xai] = (.refreshed, nil)
        } else if grokState.state == .failed {
            states[.xai] = grokState
        } else if cursorState.state == .failed {
            states[.xai] = cursorState
        } else if grokState.reason == Self.disabledReason {
            states[.xai] = grokState
        } else {
            states[.xai] = (.skipped, Self.notSignedInReason)
        }
    }

    /// Commits a fetched account-metrics dictionary without discarding a
    /// targeted write — a reset-credit redemption applied via
    /// `applyCodexResetCreditRefresh` / `applyGrokResetCreditRefresh` — that
    /// landed for one account while this fetch was in flight.
    ///
    /// `startGenerations` is the per-account write-generation snapshot the
    /// fetch captured right before it began polling; `currentGenerations` is
    /// read now, at commit time. An account whose generation moved in
    /// between was written by something else after this fetch had already
    /// read its (now stale) value, so the current value is kept instead of
    /// being overwritten by the fetch's result — the whole-dictionary replace
    /// this used to be must not silently discard the newer write. A missing
    /// entry in `startGenerations` means the account had never been written
    /// through this generation before the fetch started, i.e. generation 0 —
    /// not "unprotected" — so it defaults to 0 rather than skipping the
    /// account. `nil` `startGenerations` itself (Claude, OpenRouter — no
    /// targeted writer races their refresh) falls back to a plain replace,
    /// matching prior behavior.
    private func mergeAccountMetrics(
        fetched: [UUID: UsageMetrics],
        current: [UUID: UsageMetrics],
        startGenerations: [UUID: UInt64]?,
        currentGenerations: [UUID: UInt64]
    ) -> [UUID: UsageMetrics] {
        guard let startGenerations else { return fetched }
        var merged = fetched
        for (accountID, currentGeneration) in currentGenerations {
            let startGeneration = startGenerations[accountID] ?? 0
            guard startGeneration != currentGeneration, let preserved = current[accountID] else { continue }
            merged[accountID] = preserved
        }
        return merged
    }

    private enum RefreshLockLease {
        case acquired(WakeLock?)
        case skipped(reason: String)
    }

    /// `WakeLock.acquire()` includes filesystem work. Keep that work off the
    /// main actor even though `LOCK_NB` guarantees it never waits for a holder.
    private func acquireRefreshLock() async -> RefreshLockLease {
        guard refreshLockMode == .acquirePerRefresh else { return .acquired(nil) }
        let makeLock = refreshLockFactory
        let (lock, acquisition) = await Task.detached(priority: .userInitiated) {
            let lock = makeLock()
            return (lock, lock.acquire())
        }.value

        switch acquisition {
        case .acquired:
            return .acquired(lock)
        case .contended:
            AppLog.usage.info("Skipping provider refresh because the shared refresh lock is held.")
            return .skipped(reason: Self.refreshContendedReason)
        case let .legacyHeld(guidance):
            AppLog.usage.error("Skipping provider refresh because a legacy lock is held: \(guidance)")
            return .skipped(reason: Self.refreshLockUnavailableReason)
        case let .unavailable(reason):
            AppLog.usage.error("Skipping provider refresh because the lock is unavailable: \(reason)")
            return .skipped(reason: Self.refreshLockUnavailableReason)
        }
    }

    private func skippedRefreshReport(startedAt: Date, enabledReason: String) -> UsageRefreshReport {
        UsageRefreshReport(
            startedAt: startedAt,
            finishedAt: Date(),
            outcomes: ServiceType.allCases.map {
                ProviderRefreshOutcome(
                    provider: $0,
                    state: .skipped,
                    reason: providerVisibilityStore.isEnabled($0) ? enabledReason : Self.disabledReason,
                    servedFromCache: metrics[$0] != nil,
                    lastUpdated: metrics[$0]?.lastUpdated
                )
            }
        )
    }

    private func claudeCodeSkipReason(hasEnabledAccount: Bool) -> String {
        if !providerVisibilityStore.isEnabled(.claudeCode) { return Self.disabledReason }
        if !hasEnabledAccount { return "No enabled Claude Code accounts." }
        return Self.notSignedInReason
    }

    /// Map a multi-account fetch onto one provider-level state. Any successful
    /// account means the provider refreshed; otherwise a recorded failure wins
    /// over an unreachable/no-account skip.
    private func accountFetchState(_ fetch: AccountFetchResult) -> (ProviderRefreshState, String?) {
        if fetch.successCount > 0 { return (.refreshed, nil) }
        if let failure = fetch.firstFailure {
            return (.failed, ServiceSupport.safeErrorMessage(for: failure))
        }
        return (.skipped, Self.notSignedInReason)
    }

    /// One fanned-out fetch leg, tagged with its position in the original store
    /// order so the fold can restore deterministic ordering.
    ///
    /// `@unchecked Sendable` is honest here: every leg runs on the main actor,
    /// exactly like its parent, so nothing genuinely crosses an isolation
    /// domain. The annotation only satisfies the task-group signature for a
    /// payload carrying an `any Error`.
    private struct IndexedFetch: @unchecked Sendable {
        let index: Int
        let metrics: UsageMetrics?
        let error: Error?
    }

    /// Run `body` once per index concurrently and return the legs in index order.
    ///
    /// `{ @MainActor in }` is required, not decorative: `addTask` closures are
    /// `@Sendable` and therefore nonisolated by default, and the provider
    /// services are not thread-safe. Staying on the main actor is still
    /// concurrent — a main-actor `async` call releases the actor at each of its
    /// own suspension points, so the providers' process and network waits
    /// overlap. That overlap is the whole point.
    private func fanOut(
        count: Int,
        _ body: @escaping @Sendable @MainActor (Int) async throws -> UsageMetrics
    ) async -> [IndexedFetch] {
        guard count > 0 else { return [] }
        return await withTaskGroup(of: IndexedFetch.self) { group in
            for index in 0..<count {
                group.addTask { @MainActor in
                    do {
                        let metrics = try await body(index)
                        return IndexedFetch(index: index, metrics: metrics, error: nil)
                    } catch {
                        return IndexedFetch(index: index, metrics: nil, error: error)
                    }
                }
            }
            var legs: [IndexedFetch] = []
            for await leg in group { legs.append(leg) }
            return legs.sorted { $0.index < $1.index }
        }
    }

    /// Named (rather than a tuple) so it can be returned from an `async let` leg.
    /// `@unchecked Sendable` for the same reason as `IndexedFetch`: main-actor
    /// state that never actually leaves the main actor.
    private struct SimpleProviderRefresh: @unchecked Sendable {
        let metrics: [ServiceType: UsageMetrics]
        let states: [ServiceType: (state: ProviderRefreshState, reason: String?)]
        /// First failure for the provider-wide refresh report; all failures
        /// are committed separately under their provider/account keys.
        let firstFailure: Error?
        let failures: [ServiceType: Error]
    }

    private func refreshSimpleProviders() async -> SimpleProviderRefresh {
        var metrics: [ServiceType: UsageMetrics] = [:]
        var states: [ServiceType: (state: ProviderRefreshState, reason: String?)] = [:]
        var pending: [ServiceType] = []

        // Resolve visibility and access up front and fan out only the legs
        // that will actually reach a provider. Access is read synchronously
        // once the provider has finished any first check of its own.
        // OpenRouter left this path for the account-aware fetcher.
        for service in simpleServices {
            guard providerVisibilityStore.isEnabled(service) else {
                states[service] = (.skipped, Self.disabledReason)
                continue
            }
            await simpleProviders[service]?.prepareAccess()
            guard hasProviderAccess(service) else {
                states[service] = (.skipped, Self.notSignedInReason)
                continue
            }
            pending.append(service)
        }

        let legs = await fanOut(count: pending.count) { [pending] index in
            try await self.fetchSimpleProviderMetrics(pending[index])
        }

        // Fold in the original provider order so the reported failure stays
        // deterministic rather than reflecting whichever leg finished last.
        var firstFailure: Error?
        var failures: [ServiceType: Error] = [:]
        var refreshed: [ServiceType] = []
        for (service, leg) in zip(pending, legs) {
            if let fetched = leg.metrics {
                metrics[service] = fetched
                states[service] = (.refreshed, nil)
                refreshed.append(service)
            } else if let error = leg.error {
                failures[service] = error
                if firstFailure == nil { firstFailure = error }
                let safeMessage = ServiceSupport.safeErrorMessage(for: error)
                let detail = "Failed to fetch \(service.rawValue) metrics: \(safeMessage)"
                AppLog.usage.error("\(detail, privacy: .public)")
                states[service] = (.failed, safeMessage)
            }
        }

        recordUsageObservations(for: refreshed)

        return SimpleProviderRefresh(metrics: metrics, states: states, firstFailure: firstFailure, failures: failures)
    }

    /// Folds this refresh's polled counters into the persisted ledger.
    ///
    /// A poll that is not recorded here is spend that can never reach the
    /// chart: neither provider serves dated history, so the delta between two
    /// consecutive polls is the only measurement of a day that exists, and it
    /// is gone once the next poll overwrites the counter in memory.
    ///
    /// Failure to persist is logged, not surfaced: the refresh itself
    /// succeeded, and the counters are running totals, so the next poll's delta
    /// spans the gap and no spend is lost — only its attribution to a
    /// particular day.
    private func recordUsageObservations(for services: [ServiceType]) {
        guard !demoMode, let store = usageLedgerStore else { return }
        let observations = services.compactMap { simpleProvider(for: $0)?.latestUsageObservation }
        guard !observations.isEmpty else { return }

        do {
            for observation in try store.record(observations) {
                simpleProvider(for: observation.provider)?.didPersistUsageObservation(observation)
            }
        } catch {
            AppLog.usage.error(
                "Failed to persist provider usage observations: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    private func simpleProvider(for service: ServiceType) -> SimpleUsageProviding? {
        simpleProviders[service]
    }

    /// The single-account providers in display order, so the refresh fold (and
    /// the failure it reports first) stays deterministic.
    private var simpleServices: [ServiceType] {
        ServiceType.allCases
            .filter { simpleProviders[$0] != nil }
            .sorted { $0.sortOrder < $1.sortOrder }
    }

    /// Clears one provider's per-account caches (used on disable and when its
    /// enabled-account set becomes empty). The Cursor leg keeps only a last-good reading.
    private func clearAccountState(for service: ServiceType) {
        switch service {
        case .claudeCode:
            claudeCodeAccountMetrics = [:]
            claudeCodeAccountStates = [:]
        case .codexCli:
            codexAccountMetrics = [:]
        case .xai:
            grokAccountMetrics = [:]
            lastCursorMetrics = nil
        case .openRouter:
            openRouterAccountMetrics = [:]
        case .kimiCode,
             .zaiCodingPlan,
             .githubCopilot,
             .museCode,
             .claudePlatform,
             .antigravity:
            break
        }
    }

    /// How many enabled accounts back `service`'s fetch. `nil` for the
    /// single-account providers, which have no empty-set early-out.
    private func enabledAccountCount(for service: ServiceType) -> Int? {
        switch service {
        case .claudeCode:
            return claudeCodeAccountStore.enabledAccounts.count
        case .codexCli:
            return codexAccountStore.enabledAccounts.count
        case .xai:
            // The Cursor dashboard is a second source, so xAI has nothing to
            // fetch only when no Grok account is enabled and Cursor is unreadable.
            let cursorReadable = simpleProviders[.xai]?.hasAccess ?? false
            return grokAccountStore.enabledAccounts.isEmpty && !cursorReadable ? 0 : nil
        case .openRouter:
            return openRouterAccountStore.enabledAccounts.count
        case .kimiCode,
             .zaiCodingPlan,
             .githubCopilot,
             .museCode,
             .claudePlatform,
             .antigravity:
            return nil
        }
    }

    func refresh(service: ServiceType) async {
        guard !demoMode else { return }
        lastMeterBarInteractionAt = adaptiveNow()
        defer { rescheduleAdaptiveRefreshIfNeeded() }
        guard !isLoading else { return }
        guard case let .acquired(refreshLock) = await acquireRefreshLock() else { return }
        defer { refreshLock?.release() }
        isLoading = true
        defer { isLoading = false }
        guard providerVisibilityStore.isEnabled(service) else {
            clearFailures(for: service)
            metrics.removeValue(forKey: service)
            clearAccountState(for: service)
            publishMetrics()
            return
        }

        await simpleProviders[service]?.prepareAccess()

        // Every account-aware provider with zero enabled accounts has nothing
        // to fetch; xAI counts its Cursor source and the single-account providers never take this early-out.
        if enabledAccountCount(for: service) == 0 {
            clearFailures(for: service)
            clearAccountState(for: service)
            metrics.removeValue(forKey: service)
            publishMetrics()
            return
        }

        do {
            let newMetrics = try await refreshedMetrics(for: service)

            metrics[service] = newMetrics
            publishMetrics()
        } catch {
            if !refreshFailures.keys.contains(where: { $0.service == service }) {
                refreshFailures[ProviderAccount(service: service, scope: .providerWide)] = error
            }
            if service == .codexCli || service == .openRouter {
                // Account-aware aggregate metrics carry no account identity. Scoped
                // per-account caches are restored inside the provider fetcher;
                // if none exist, showing no data is safer than relabeling a
                // different profile's stale quota.
                metrics.removeValue(forKey: service)
                publishMetrics()
            } else if metrics[service] == nil {
                // Preserve existing cached metrics for single-account services.
                if let cachedData = loadCachedMetricsFromDisk()[service] {
                    metrics[service] = cachedData
                    // Restoring from cache still changes what subscribers see,
                    // so it publishes like any other committed snapshot.
                    publishMetrics()
                }
            }
        }
    }

    /// Refreshes one Claude profile without touching its peers.
    ///
    /// Settings uses this for the per-account arrow action. The provider-level
    /// refresh continues to fan out across every enabled profile.
    func refreshClaudeCodeAccount(id: UUID) async {
        guard !demoMode, !isLoading else { return }
        guard providerVisibilityStore.isEnabled(.claudeCode),
              let account = claudeCodeAccountStore.enabledAccounts.first(where: { $0.id == id }) else {
            return
        }
        guard case let .acquired(refreshLock) = await acquireRefreshLock() else { return }
        defer { refreshLock?.release() }

        isLoading = true
        defer { isLoading = false }
        let fetch = await fetchClaudeCodeAccountMetrics(
            accounts: [account],
            trigger: .userInitiated,
            recordsProviderHealth: false
        )

        if let refreshed = fetch.metrics[id] {
            claudeCodeAccountMetrics[id] = refreshed
        } else {
            claudeCodeAccountMetrics.removeValue(forKey: id)
        }

        if let state = fetch.accountStates[id] {
            claudeCodeAccountStates[id] = state
        } else {
            claudeCodeAccountStates.removeValue(forKey: id)
        }

        installAccountFailures(fetch, for: .claudeCode, only: [id])
        if let representative = representativeClaudeCodeMetrics(from: claudeCodeAccountMetrics) {
            metrics[.claudeCode] = representative
        } else {
            metrics.removeValue(forKey: .claudeCode)
        }
        publishMetrics()
    }

    /// A delayed repeating timer does not replay missed ticks after sleep. The
    /// workspace wake hook calls this method once; it catches up only when an
    /// enabled source has no data or its oldest successful snapshot is at least
    /// ten minutes old. Manual-only mode remains fully manual.
    func refreshAfterWakeIfNeeded(now: Date = Date()) async {
        guard !demoMode else { return }
        guard refreshInterval != .manual, await shouldCatchUpAfterWake(now: now) else { return }
        await refreshAll(trigger: .background)
    }

    /// Installs the post-redemption Codex usage response into the same caches
    /// used by the popover, dashboard, widget, and CLI. The service has already
    /// performed the network refresh; this method only publishes that result.
    ///
    /// Bumping this account's write generation is what protects the redemption
    /// from a concurrent `refreshAll`/`refresh(service:)` whole-dictionary
    /// commit: a phase that started fetching before this landed will see its
    /// captured start generation no longer match at commit time and keep this
    /// value instead of overwriting it with its now-stale result — see
    /// `mergeAccountMetrics`.
    @discardableResult
    func applyCodexResetCreditRefresh(_ refreshedMetrics: UsageMetrics, accountID: UUID) -> Bool {
        guard !demoMode, refreshedMetrics.service == .codexCli,
              !refreshedMetrics.hasInvalidBlockingQuota else { return false }
        codexAccountMetrics[accountID] = refreshedMetrics
        codexAccountMetricsGeneration[accountID, default: 0] &+= 1
        if let representative = representativeCodexMetrics(from: codexAccountMetrics) {
            metrics[.codexCli] = representative
        }
        refreshFailures.removeValue(forKey: ProviderAccount(service: .codexCli, scope: .account(AccountID(accountID))))
        publishMetrics()
        return true
    }

    /// Installs the post-redemption Grok usage response into the same caches
    /// used by the popover, dashboard, widget, and CLI. See
    /// `applyCodexResetCreditRefresh` for why the generation bump matters.
    @discardableResult
    func applyGrokResetCreditRefresh(_ refreshedMetrics: UsageMetrics, accountID: UUID) -> Bool {
        guard !demoMode, refreshedMetrics.service == .xai,
              !refreshedMetrics.hasInvalidBlockingQuota else { return false }
        grokAccountMetrics[accountID] = refreshedMetrics
        grokAccountMetricsGeneration[accountID, default: 0] &+= 1
        if let representative = representativeGrokMetrics(from: grokAccountMetrics) {
            metrics[.xai] = XAIUsageMerger.merge(grok: representative, cursor: lastCursorMetrics)
        }
        refreshFailures.removeValue(forKey: ProviderAccount(service: .xai, scope: .account(AccountID(accountID))))
        publishMetrics()
        return true
    }

    private func refreshedMetrics(for service: ServiceType) async throws -> UsageMetrics {
        switch service {
        case .kimiCode,
             .zaiCodingPlan,
             .githubCopilot,
             .museCode,
             .claudePlatform,
             .antigravity:
            return try await refreshedSimpleMetrics(for: service)
        case .xai:
            return try await refreshedXAIMetrics()
        case .claudeCode, .codexCli, .openRouter:
            return try await refreshedAccountAwareMetrics(for: service)
        }
    }

    /// A single-account provider's refresh with cache-preserving degradation.
    private func refreshedSimpleMetrics(for service: ServiceType) async throws -> UsageMetrics {
        guard hasProviderAccess(service) else { throw ServiceError.notAuthenticated }
        do {
            let refreshed = try await fetchSimpleProviderMetrics(service)
            refreshFailures.removeValue(forKey: ProviderAccount(service: service, scope: .providerWide))
            return refreshed
        } catch {
            if let cachedMetric = metrics[service] {
                refreshFailures[ProviderAccount(service: service, scope: .providerWide)] = error
                return cachedMetric
            }
            throw error
        }
    }

    /// xAI's per-service refresh: the Grok accounts and the Cursor dashboard
    /// are polled together and folded by `XAIUsageMerger`.
    private func refreshedXAIMetrics() async throws -> UsageMetrics {
        let fetched = await fetchGrokAccountMetrics()
        var cursor: UsageMetrics?
        var cursorFailure: Error?
        if hasProviderAccess(.xai) {
            do {
                cursor = try await fetchSimpleProviderMetrics(.xai)
                refreshFailures.removeValue(forKey: ProviderAccount(service: .xai, scope: .providerWide))
                lastCursorMetrics = cursor
                recordUsageObservations(for: [.xai])
            } catch {
                cursorFailure = error
                cursor = lastCursorMetrics
            }
        } else {
            lastCursorMetrics = nil
        }

        let fetch = acceptedAccountFetch(fetched, for: .xai, revisions: grokAccountStore.credentialRevisions)
        grokAccountMetrics = mergeAccountMetrics(
            fetched: fetch.metrics,
            current: grokAccountMetrics,
            startGenerations: fetch.metricsGenerationAtStart,
            currentGenerations: grokAccountMetricsGeneration
        )
        installAccountFailures(fetch, for: .xai)

        let grok = representativeGrokMetrics(from: grokAccountMetrics)
        if let merged = XAIUsageMerger.merge(grok: grok, cursor: cursor) {
            if let cursorFailure {
                refreshFailures[ProviderAccount(service: .xai, scope: .providerWide)] = cursorFailure
            }
            return merged
        }
        if let cursorFailure { throw cursorFailure }
        throw ServiceError.notAuthenticated
    }

    /// The account-aware providers' per-service refresh. Each account fetcher
    /// returns account-scoped failures for this path to commit.
    private func refreshedAccountAwareMetrics(for service: ServiceType) async throws -> UsageMetrics {
        switch service {
        case .claudeCode:
            let fetch = await fetchClaudeCodeAccountMetrics(trigger: .userInitiated)
            claudeCodeAccountMetrics = fetch.metrics
            claudeCodeAccountStates = fetch.accountStates
            refreshFailures.removeValue(forKey: ProviderAccount(service: service, scope: .providerWide))
            installAccountFailures(fetch, for: service)
            if let representative = representativeClaudeCodeMetrics(from: fetch.metrics) { return representative }
        case .codexCli:
            let fetched = await fetchCodexAccountMetrics()
            let fetch = acceptedAccountFetch(fetched, for: service, revisions: codexAccountStore.credentialRevisions)
            codexAccountMetrics = mergeAccountMetrics(
                fetched: fetch.metrics,
                current: codexAccountMetrics,
                startGenerations: fetch.metricsGenerationAtStart,
                currentGenerations: codexAccountMetricsGeneration
            )
            refreshFailures.removeValue(forKey: ProviderAccount(service: service, scope: .providerWide))
            installAccountFailures(fetch, for: service)
            if let representative = representativeCodexMetrics(from: codexAccountMetrics) { return representative }
            throw ServiceError.notAuthenticated
        case .openRouter:
            let fetch = await fetchOpenRouterAccountMetrics()
            openRouterAccountMetrics = fetch.metrics
            refreshFailures.removeValue(forKey: ProviderAccount(service: service, scope: .providerWide))
            installAccountFailures(fetch, for: service)
            if let representative = representativeOpenRouterMetrics(from: fetch.metrics) { return representative }
            throw ServiceError.notAuthenticated
        case .xai,
             .kimiCode,
             .zaiCodingPlan,
             .githubCopilot,
             .museCode,
             .claudePlatform,
             .antigravity:
            preconditionFailure("Single-account providers use refreshedSimpleMetrics")
        }

        if let cachedMetric = metrics[service] { return cachedMetric }
        throw ServiceError.notAuthenticated
    }

    private func loadCachedData() {
        let decoded = loadCachedMetricsFromDisk()
        if !decoded.isEmpty {
            metrics = decoded
            return
        }
        // A bundled CLI process has a different defaults domain than the app.
        // Fall back to the app-group snapshot so failures preserve the same
        // last-known-good values `meterbar usage` already exposes.
        let shared = sharedStore.loadMetrics()
        if !shared.isEmpty {
            metrics = shared
        }
    }

    /// Decode cached metrics from disk without modifying instance state.
    private func loadCachedMetricsFromDisk() -> [ServiceType: UsageMetrics] {
        guard let data = cacheDefaults.data(forKey: cacheKey) else {
            return [:]
        }
        return MetricsCodec.decode(data)
    }

    /// Persist and broadcast the current snapshot. Every mutation that changes
    /// what an observer would see funnels through here, so the three caches can
    /// never drift apart and `refreshGeneration` advances exactly once per
    /// committed change — which is what the notification layer subscribes to.
    private func publishMetrics() {
        let quotaMoved = recordQuotaMovement()
        saveCachedData()
        saveCachedAccountMetrics()
        saveSharedData(metrics)
        refreshGeneration &+= 1
        // Codex reset-credit and other publish-only paths skip the refresh
        // methods' adaptive defer, so reschedule here when movement is real.
        if quotaMoved {
            rescheduleAdaptiveRefreshIfNeeded()
        }
    }

    private func saveCachedData() {
        if let data = MetricsCodec.encode(metrics) {
            cacheDefaults.set(data, forKey: cacheKey)
        }
    }

    private func loadCachedAccountMetrics() {
        claudeCodeAccountMetrics = Self.decodedAccountCache(
            StorageKeys.cachedClaudeCodeAccountMetrics, service: .claudeCode, in: cacheDefaults
        ) ?? claudeCodeAccountMetrics
        codexAccountMetrics = Self.decodedAccountCache(
            StorageKeys.cachedCodexAccountMetrics, service: .codexCli, in: cacheDefaults
        ) ?? codexAccountMetrics
        grokAccountMetrics = Self.decodedAccountCache(
            StorageKeys.cachedGrokAccountMetrics, service: .xai, in: cacheDefaults
        ) ?? grokAccountMetrics
        openRouterAccountMetrics = Self.decodedAccountCache(
            StorageKeys.cachedOpenRouterAccountMetrics, service: .openRouter, in: cacheDefaults
        ) ?? openRouterAccountMetrics

        guard claudeCodeAccountMetrics.isEmpty
            || codexAccountMetrics.isEmpty
            || grokAccountMetrics.isEmpty
            || openRouterAccountMetrics.isEmpty else {
            return
        }
        let sharedSnapshots = sharedStore.loadAccountMetrics()
        if claudeCodeAccountMetrics.isEmpty {
            claudeCodeAccountMetrics = Self.sharedFallback(.claudeCode, from: sharedSnapshots)
        }
        if codexAccountMetrics.isEmpty {
            codexAccountMetrics = Self.sharedFallback(.codexCli, from: sharedSnapshots)
        }
        if grokAccountMetrics.isEmpty {
            grokAccountMetrics = Self.sharedFallback(.xai, from: sharedSnapshots)
        }
        if openRouterAccountMetrics.isEmpty {
            openRouterAccountMetrics = Self.sharedFallback(.openRouter, from: sharedSnapshots)
        }
    }

    private static func decodedAccountCache(
        _ key: String,
        service: ServiceType,
        in defaults: UserDefaults
    ) -> [UUID: UsageMetrics]? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return MetricsCodec.decodeAccountMap(data, service: service)
    }

    private static func sharedFallback(
        _ service: ServiceType,
        from snapshots: [AccountUsageSnapshot]
    ) -> [UUID: UsageMetrics] {
        var result: [UUID: UsageMetrics] = [:]
        for snapshot in snapshots where snapshot.metrics.service == service {
            if let previous = result[snapshot.id], previous.lastUpdated >= snapshot.metrics.lastUpdated { continue }
            result[snapshot.id] = snapshot.metrics
        }
        return result
    }

    private func saveCachedAccountMetrics() {
        if let data = MetricsCodec.encodeAccountMap(claudeCodeAccountMetrics, service: .claudeCode) {
            cacheDefaults.set(data, forKey: StorageKeys.cachedClaudeCodeAccountMetrics)
        }
        if let data = MetricsCodec.encodeAccountMap(codexAccountMetrics, service: .codexCli) {
            cacheDefaults.set(data, forKey: StorageKeys.cachedCodexAccountMetrics)
        }
        if let data = MetricsCodec.encodeAccountMap(grokAccountMetrics, service: .xai) {
            cacheDefaults.set(data, forKey: StorageKeys.cachedGrokAccountMetrics)
        }
        if let data = MetricsCodec.encodeAccountMap(openRouterAccountMetrics, service: .openRouter) {
            cacheDefaults.set(data, forKey: StorageKeys.cachedOpenRouterAccountMetrics)
        }
    }

    private func saveSharedData(_ metrics: [ServiceType: UsageMetrics]) {
        let claudeSnapshots = claudeCodeAccountStore.enabledAccounts.compactMap { account -> AccountUsageSnapshot? in
            guard let metrics = claudeCodeAccountMetrics[account.id] else { return nil }
            return AccountUsageSnapshot(id: account.id, name: account.name, metrics: metrics)
        }
        let codexSnapshots = codexAccountStore.enabledAccounts.compactMap { account -> AccountUsageSnapshot? in
            guard let metrics = codexAccountMetrics[account.id] else { return nil }
            return AccountUsageSnapshot(id: account.id, name: account.name, metrics: metrics)
        }
        let grokSnapshots = grokAccountStore.enabledAccounts.compactMap { account -> AccountUsageSnapshot? in
            guard let metrics = grokAccountMetrics[account.id] else { return nil }
            return AccountUsageSnapshot(id: account.id, name: account.name, metrics: metrics)
        }
        let openRouterSnapshots: [AccountUsageSnapshot] = openRouterAccountStore.enabledAccounts.compactMap { account in
            guard let metrics = openRouterAccountMetrics[account.id] else { return nil }
            return AccountUsageSnapshot(id: account.id, name: account.name, metrics: metrics)
        }
        let accountSnapshots = claudeSnapshots + codexSnapshots + grokSnapshots + openRouterSnapshots
        sharedStore.save(metrics: metrics, accountMetrics: accountSnapshots)
    }

    func accountFailures(for service: ServiceType) -> [UUID: ServiceError] {
        refreshFailures.reduce(into: [:]) { result, entry in
            guard entry.key.service == service, case let .account(id) = entry.key.scope else { return }
            result[id.value] = ServiceSupport.serviceError(from: entry.value)
        }
    }

    private static func validatedProviderMetrics(_ metrics: UsageMetrics, for service: ServiceType) throws -> UsageMetrics {
        guard metrics.service == service, !metrics.hasInvalidBlockingQuota else { throw ServiceError.parsingError(nil) }
        return metrics
    }

    private func clearFailures(for service: ServiceType) {
        refreshFailures = refreshFailures.filter { $0.key.service != service }
    }

    private func installAccountFailures(
        _ result: AccountFetchResult?, for service: ServiceType, only accountIDs: Set<UUID>? = nil
    ) {
        var updated = refreshFailures
        installAccountFailures(result, for: service, only: accountIDs, into: &updated)
        refreshFailures = updated
    }

    private func installAccountFailures(
        _ result: AccountFetchResult?,
        for service: ServiceType,
        only accountIDs: Set<UUID>? = nil,
        into target: inout [ProviderAccount: Error]
    ) {
        let currentGenerations: [UUID: UInt64]
        switch service {
        case .codexCli: currentGenerations = codexAccountMetricsGeneration
        case .xai: currentGenerations = grokAccountMetricsGeneration
        default: currentGenerations = [:]
        }
        func canCommit(_ id: UUID) -> Bool {
            guard accountIDs?.contains(id) ?? true else { return false }
            guard let start = result?.metricsGenerationAtStart else { return true }
            return start[id, default: 0] == currentGenerations[id, default: 0]
        }
        target = target.filter { entry in
            guard entry.key.service == service, case let .account(id) = entry.key.scope else { return true }
            return !canCommit(id.value)
        }
        for (id, failure) in result?.failures ?? [:] where canCommit(id) {
            target[ProviderAccount(service: service, scope: .account(AccountID(id)))] = failure
        }
    }

    private func setupAutoRefresh() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        scheduledRefreshInterval = nil
        scheduledRefreshRepeats = false

        switch refreshInterval {
        case .manual:
            effectiveRefreshReason = "Automatic refresh is disabled."
            return
        case .adaptive:
            let decision = adaptiveRefreshEngine.decision(signals: adaptiveSignals())
            installRefreshTimer(interval: decision.interval, repeats: false)
            effectiveRefreshReason = decision.reason.displayText
        default:
            let interval = refreshInterval.seconds
            installRefreshTimer(interval: interval, repeats: true)
            effectiveRefreshReason = "Fixed interval selected."
        }
    }

    private func installRefreshTimer(interval: TimeInterval, repeats: Bool) {
        let timer = Timer(timeInterval: interval, repeats: repeats) { [weak self] _ in
            Task { @MainActor in
                await self?.refreshAll(trigger: .background)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
        scheduledRefreshInterval = interval
        scheduledRefreshRepeats = repeats
    }

    private func rescheduleAdaptiveRefreshIfNeeded() {
        guard refreshInterval == .adaptive else { return }
        setupAutoRefresh()
    }

    private func observeAdaptivePowerChanges() {
        let center = NotificationCenter.default
        Publishers.Merge(
            center.publisher(for: .NSProcessInfoPowerStateDidChange),
            center.publisher(for: ProcessInfo.thermalStateDidChangeNotification)
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _ in
            guard let self, self.refreshInterval == .adaptive else { return }
            self.objectWillChange.send()
            self.rescheduleAdaptiveRefreshIfNeeded()
        }
        .store(in: &cadenceCancellables)
    }

    private func adaptiveSignals() -> AdaptiveRefreshSignals {
        AdaptiveRefreshSignals(
            lastInteractionAt: lastMeterBarInteractionAt,
            lastQuotaMovementAt: lastQuotaMovementAt,
            power: adaptivePowerState()
        )
    }

    @discardableResult
    private func recordQuotaMovement() -> Bool {
        let latest = makeAdaptiveQuotaSnapshot()
        let moved = adaptiveQuotaSnapshot.hasMovement(comparedTo: latest)
        if moved {
            lastQuotaMovementAt = adaptiveNow()
        }
        adaptiveQuotaSnapshot = latest
        return moved
    }

    private func makeAdaptiveQuotaSnapshot() -> AdaptiveQuotaSnapshot {
        var values: [String: Double] = [:]

        func collect(_ metrics: UsageMetrics, prefix: String) {
            if let limit = metrics.sessionLimit {
                values["\(prefix).session"] = limit.used
            }
            if let limit = metrics.weeklyLimit {
                values["\(prefix).weekly"] = limit.used
            }
            if let limit = metrics.codeReviewLimit {
                values["\(prefix).model"] = limit.used
            }
        }

        for (service, providerMetrics) in metrics {
            collect(providerMetrics, prefix: service.rawValue)
        }
        for (accountID, accountMetrics) in claudeCodeAccountMetrics {
            collect(accountMetrics, prefix: "claude.\(accountID.uuidString)")
        }
        for (accountID, accountMetrics) in codexAccountMetrics {
            collect(accountMetrics, prefix: "codex.\(accountID.uuidString)")
        }
        for (accountID, accountMetrics) in grokAccountMetrics {
            collect(accountMetrics, prefix: "grok.\(accountID.uuidString)")
        }
        for (accountID, accountMetrics) in openRouterAccountMetrics {
            collect(accountMetrics, prefix: "openrouter.\(accountID.uuidString)")
        }
        return AdaptiveQuotaSnapshot(values: values)
    }

    private static func savedRefreshInterval(in preferences: UserDefaults) -> RefreshInterval {
        guard let rawValue = preferences.object(forKey: StorageKeys.refreshInterval) as? Int else {
            return .defaultInterval
        }
        return RefreshInterval(rawValue: rawValue) ?? .defaultInterval
    }

    private func shouldCatchUpAfterWake(now: Date) async -> Bool {
        var lastUpdatedDates: [Date] = []
        var hasEnabledSource = false
        var hasMissingData = false

        func collect(_ metric: UsageMetrics?) {
            hasEnabledSource = true
            guard let metric else {
                hasMissingData = true
                return
            }
            lastUpdatedDates.append(metric.lastUpdated)
        }

        if providerVisibilityStore.isEnabled(.claudeCode),
           claudeCodeService.hasAccess,
           !claudeCodeAccountStore.enabledAccounts.isEmpty {
            for account in claudeCodeAccountStore.enabledAccounts {
                collect(claudeCodeAccountMetrics[account.id])
            }
        }

        if providerVisibilityStore.isEnabled(.codexCli),
           !codexAccountStore.enabledAccounts.isEmpty {
            for account in codexAccountStore.enabledAccounts {
                guard await codexCliService.canAccess(account: account) else { continue }
                collect(codexAccountMetrics[account.id])
            }
        }

        if providerVisibilityStore.isEnabled(.xai),
           !grokAccountStore.enabledAccounts.isEmpty {
            for account in grokAccountStore.enabledAccounts where grokService.canAccess(account: account) {
                collect(grokAccountMetrics[account.id])
            }
        }

        if providerVisibilityStore.isEnabled(.openRouter),
           !openRouterAccountStore.enabledAccounts.isEmpty {
            for account in openRouterAccountStore.enabledAccounts
            where openRouterService.canAccess(account: account) {
                collect(openRouterAccountMetrics[account.id])
            }
        }

        for service in simpleServices
        where providerVisibilityStore.isEnabled(service) && hasProviderAccess(service) {
            collect(metrics[service])
        }

        guard hasEnabledSource else { return false }
        if hasMissingData { return true }
        guard let oldestUpdate = lastUpdatedDates.min() else { return true }
        return now.timeIntervalSince(oldestUpdate) >= RefreshInterval.tenMinutes.seconds
    }

    /// `@unchecked Sendable` for the same reason as `IndexedFetch`: main-actor
    /// state that never actually leaves the main actor, carrying an `any Error`.
    private struct AccountFetchResult: @unchecked Sendable {
        var metrics: [UUID: UsageMetrics]
        var successCount: Int
        var firstFailure: Error?
        var failures: [UUID: Error] = [:]
        var successfulAccountIDs: Set<UUID> = []
        /// Claude-only; defaulted because the Codex path shares this type and
        /// has no per-account auth state of its own.
        var accountStates: [UUID: ClaudeCodeAuthState] = [:]
        /// Per-account write-generation snapshot captured right before this
        /// fetch began — Codex and Grok only, where a reset-credit redemption
        /// can race the fetch. `nil` for Claude/OpenRouter, whose commit sites
        /// then fall back to a plain whole-dictionary replace. See
        /// `mergeAccountMetrics`.
        var metricsGenerationAtStart: [UUID: UInt64]?
        var credentialRevisionsAtStart: [UUID: CredentialRevision] = [:]
    }

    /// Check after all sibling fetches finish. A directory can change while
    /// another provider is still pending, even after this response arrived.
    private func acceptedAccountFetch(
        _ fetched: AccountFetchResult,
        for service: ServiceType,
        revisions: [UUID: CredentialRevision]
    ) -> AccountFetchResult {
        var result = fetched
        for (id, revision) in revisions where fetched.credentialRevisionsAtStart[id] != revision {
            if result.metrics.removeValue(forKey: id) != nil, result.failures[id] == nil {
                result.successCount -= 1
            }
            result.successfulAccountIDs.remove(id)
            if result.failures.removeValue(forKey: id) != nil {
                result.firstFailure = result.failures.values.first
            }
        }
        if result.successCount > 0 {
            parseHealthStore.recordSuccess(service)
        } else if let failure = result.firstFailure {
            parseHealthStore.recordFailure(service, error: failure)
        }
        return result
    }

    /// Sentinel that lets the `canAccess` probe move inside the concurrent leg
    /// while still folding back to today's plain-skip semantics: an unreachable
    /// account contributes no metrics, no cached fallback, and no failure.
    private struct CodexAccountUnreachable: Error {}
    private struct GrokAccountUnreachable: Error {}
    /// A key with no Keychain item: a skip, not a failure — the account exists
    /// but its credential was never entered (or was removed).
    private struct OpenRouterKeyUnreachable: Error {}

    private func claudeAccountFetch(
        isEnabled: Bool,
        trigger: ClaudeTokenRefreshTrigger
    ) async -> AccountFetchResult? {
        guard isEnabled else { return nil }
        return await fetchClaudeCodeAccountMetrics(trigger: trigger)
    }

    private func codexAccountFetch(isEnabled: Bool) async -> AccountFetchResult? {
        guard isEnabled else { return nil }
        return await fetchCodexAccountMetrics()
    }

    private func grokAccountFetch(isEnabled: Bool) async -> AccountFetchResult? {
        guard isEnabled else { return nil }
        return await fetchGrokAccountMetrics()
    }

    private func openRouterAccountFetch(isEnabled: Bool) async -> AccountFetchResult? {
        guard isEnabled else { return nil }
        return await fetchOpenRouterAccountMetrics()
    }

    private func fetchClaudeCodeAccountMetrics(
        accounts: [ClaudeCodeAccount]? = nil,
        trigger: ClaudeTokenRefreshTrigger,
        recordsProviderHealth: Bool = true
    ) async -> AccountFetchResult {
        let enabledAccounts = accounts ?? claudeCodeAccountStore.enabledAccounts
        var refreshedMetrics: [UUID: UsageMetrics] = [:]
        var accountStates: [UUID: ClaudeCodeAuthState] = [:]
        var firstFailure: Error?
        var failures: [UUID: Error] = [:]
        var successCount = 0
        var successfulAccountIDs: Set<UUID> = []

        let legs = await fanOut(count: enabledAccounts.count) { [enabledAccounts] index in
            try Self.validatedProviderMetrics(try await self.claudeCodeService.fetchUsageMetrics(
                account: enabledAccounts[index],
                trigger: trigger
            ), for: .claudeCode)
        }

        let serviceStates = claudeCodeService.accountAuthStates

        // Fold in account-store order, never completion order, so `firstFailure`
        // (and therefore the surfaced reason) is stable across runs. `zip`
        // rather than subscripting: a count mismatch truncates instead of trapping.
        for (account, leg) in zip(enabledAccounts, legs) {
            var cachedLastUpdated: Date?
            if let metrics = leg.metrics {
                refreshedMetrics[account.id] = metrics
                successCount += 1
                successfulAccountIDs.insert(account.id)
            } else if let error = leg.error {
                failures[account.id] = error
                if firstFailure == nil { firstFailure = error }
                if let cachedMetrics = claudeCodeAccountMetrics[account.id] {
                    // Keeping the numbers is deliberate — an empty card is worse
                    // than an old one — but they are only honest alongside the
                    // state resolved below, which says how old and why.
                    refreshedMetrics[account.id] = cachedMetrics
                    cachedLastUpdated = cachedMetrics.lastUpdated
                }
            }
            let resolvedState = ClaudeAccountStateResolver.state(
                serviceState: serviceStates[account.id],
                didSucceed: leg.metrics != nil,
                failure: leg.error,
                cachedLastUpdated: cachedLastUpdated
            )
            accountStates[account.id] = resolvedState
            if leg.metrics == nil {
                // The card shows only "Stale"; the unified log keeps the why,
                // so a failure can be diagnosed after the fact. The reason is
                // a status message, never credential material.
                let accountID = account.id.uuidString
                let reason = resolvedState.guidanceText
                AppLog.usage.error(
                    "Claude account \(accountID, privacy: .public) refresh failed: \(reason, privacy: .public)"
                )
            }
        }

        // Parse health tracks integration health, not per-account health:
        // if any account parses, the format contract still holds, so one
        // failing account must not dim the whole provider.
        if recordsProviderHealth {
            if successCount > 0 {
                parseHealthStore.recordSuccess(.claudeCode)
            } else if let firstFailure {
                parseHealthStore.recordFailure(.claudeCode, error: firstFailure)
            }
        }

        return AccountFetchResult(
            metrics: refreshedMetrics,
            successCount: successCount,
            firstFailure: firstFailure,
            failures: failures,
            successfulAccountIDs: successfulAccountIDs,
            accountStates: accountStates
        )
    }

    private func representativeClaudeCodeMetrics(from accountMetrics: [UUID: UsageMetrics]) -> UsageMetrics? {
        if claudeCodeAccountStore.defaultAccountIsEnabled,
           let defaultMetrics = accountMetrics[ClaudeCodeAccount.defaultID] {
            return defaultMetrics
        }
        return claudeCodeAccountStore.enabledAccounts.lazy.compactMap { accountMetrics[$0.id] }.first
    }

    private func fetchCodexAccountMetrics() async -> AccountFetchResult {
        let enabledAccounts = codexAccountStore.enabledAccounts
        // Captured before any network leg starts: if a reset-credit redemption
        // writes this account mid-fetch, the commit site compares this
        // snapshot to the generation at commit time and keeps the redemption
        // instead of overwriting it with this fetch's now-stale result.
        let metricsGenerationAtStart = codexAccountMetricsGeneration
        let revisions = codexAccountStore.credentialRevisions
        var refreshedMetrics: [UUID: UsageMetrics] = [:]
        var firstFailure: Error?
        var failures: [UUID: Error] = [:]
        var successCount = 0
        var successfulAccountIDs: Set<UUID> = []

        // `canAccess` is itself an async probe, so it moves into the leg rather
        // than gating it serially; an unreachable account throws the sentinel.
        let legs = await fanOut(count: enabledAccounts.count) { [enabledAccounts] index in
            let account = enabledAccounts[index]
            guard await self.codexCliService.canAccess(account: account) else {
                throw CodexAccountUnreachable()
            }
            return try Self.validatedProviderMetrics(
                try await self.codexCliService.fetchUsageMetrics(account: account), for: .codexCli
            )
        }

        for (account, leg) in zip(enabledAccounts, legs) {
            if let metrics = leg.metrics {
                refreshedMetrics[account.id] = metrics
                successCount += 1
                successfulAccountIDs.insert(account.id)
            } else if let error = leg.error {
                // Matches the previous `continue`: an inaccessible account is a
                // skip, not a failure, and must not resurrect a stale cache.
                if error is CodexAccountUnreachable { continue }
                failures[account.id] = error
                if firstFailure == nil { firstFailure = error }
                if let cachedMetrics = codexAccountMetrics[account.id] {
                    refreshedMetrics[account.id] = cachedMetrics
                }
            }
        }

        return AccountFetchResult(
            metrics: refreshedMetrics,
            successCount: successCount,
            firstFailure: firstFailure,
            failures: failures,
            successfulAccountIDs: successfulAccountIDs,
            metricsGenerationAtStart: metricsGenerationAtStart,
            credentialRevisionsAtStart: revisions
        )
    }

    private func representativeCodexMetrics(from accountMetrics: [UUID: UsageMetrics]) -> UsageMetrics? {
        if codexAccountStore.defaultAccountIsEnabled,
           let defaultMetrics = accountMetrics[CodexAccount.defaultID] {
            return defaultMetrics
        }
        return codexAccountStore.enabledAccounts.lazy.compactMap { accountMetrics[$0.id] }.first
    }

    private func fetchGrokAccountMetrics() async -> AccountFetchResult {
        let enabledAccounts = grokAccountStore.enabledAccounts
        // See the matching comment in `fetchCodexAccountMetrics`.
        let metricsGenerationAtStart = grokAccountMetricsGeneration
        let revisions = grokAccountStore.credentialRevisions
        var refreshedMetrics: [UUID: UsageMetrics] = [:]
        var firstFailure: Error?
        var failures: [UUID: Error] = [:]
        var successCount = 0

        let legs = await fanOut(count: enabledAccounts.count) { [enabledAccounts] index in
            let account = enabledAccounts[index]
            guard self.grokService.canAccess(account: account) else {
                throw GrokAccountUnreachable()
            }
            return try Self.validatedProviderMetrics(
                try await self.grokService.fetchUsageMetrics(account: account), for: .xai
            )
        }

        for (account, leg) in zip(enabledAccounts, legs) {
            if let metrics = leg.metrics {
                refreshedMetrics[account.id] = metrics
                successCount += 1
            } else if let error = leg.error {
                if error is GrokAccountUnreachable { continue }
                failures[account.id] = error
                if firstFailure == nil { firstFailure = error }
                if let cachedMetrics = grokAccountMetrics[account.id] {
                    refreshedMetrics[account.id] = cachedMetrics
                }
            }
        }

        return AccountFetchResult(
            metrics: refreshedMetrics,
            successCount: successCount,
            firstFailure: firstFailure,
            failures: failures,
            metricsGenerationAtStart: metricsGenerationAtStart,
            credentialRevisionsAtStart: revisions
        )
    }

    private func representativeGrokMetrics(from accountMetrics: [UUID: UsageMetrics]) -> UsageMetrics? {
        if grokAccountStore.defaultAccountIsEnabled,
           let defaultMetrics = accountMetrics[GrokAccount.defaultID] {
            return defaultMetrics
        }
        return grokAccountStore.enabledAccounts.lazy.compactMap { accountMetrics[$0.id] }.first
    }

    private func fetchOpenRouterAccountMetrics() async -> AccountFetchResult {
        let enabledAccounts = openRouterAccountStore.enabledAccounts
        var refreshedMetrics: [UUID: UsageMetrics] = [:]
        var firstFailure: Error?
        var failures: [UUID: Error] = [:]
        var successCount = 0
        // Keys that succeeded *this poll*. Only their observations fold into
        // the ledger — a key that failed keeps a stale counter from an earlier
        // poll, and summing it in would look like spend moved when it didn't.
        var polledObservations: [ProviderUsageObservation] = []

        let legs = await fanOut(count: enabledAccounts.count) { [enabledAccounts] index in
            let account = enabledAccounts[index]
            guard self.openRouterService.canAccess(account: account) else {
                throw OpenRouterKeyUnreachable()
            }
            return try Self.validatedProviderMetrics(
                try await self.openRouterService.fetchUsageMetrics(account: account), for: .openRouter
            )
        }

        for (account, leg) in zip(enabledAccounts, legs) {
            if let metrics = leg.metrics {
                refreshedMetrics[account.id] = metrics
                successCount += 1
                if let observation = openRouterService.latestAccountObservations[account.id] {
                    polledObservations.append(observation)
                }
            } else if let error = leg.error {
                // A keyless account is a skip, not a failure, and must not
                // resurrect a stale cache — same semantics as Codex/Grok.
                if error is OpenRouterKeyUnreachable { continue }
                failures[account.id] = error
                if firstFailure == nil { firstFailure = error }
                if let cachedMetrics = openRouterAccountMetrics[account.id] {
                    refreshedMetrics[account.id] = cachedMetrics
                }
            }
        }

        if successCount > 0 {
            parseHealthStore.recordSuccess(.openRouter)
        } else if let firstFailure {
            parseHealthStore.recordFailure(.openRouter, error: firstFailure)
        }

        recordOpenRouterLedgerObservation(
            polledObservations,
            allowsAuthoritativeDaily: successCount == enabledAccounts.count
        )

        return AccountFetchResult(
            metrics: refreshedMetrics,
            successCount: successCount,
            firstFailure: firstFailure,
            failures: failures
        )
    }

    /// Folds this poll's per-key spend readings into the single provider-wide
    /// ledger entry. Only keys that succeeded this poll contribute; the sum of
    /// a partial poll is still honest because each key's counter is its own.
    private func recordOpenRouterLedgerObservation(
        _ observations: [ProviderUsageObservation],
        allowsAuthoritativeDaily: Bool
    ) {
        guard !demoMode, let store = usageLedgerStore, !observations.isEmpty else { return }
        guard let aggregated = OpenRouterService.aggregatedObservation(
            observations,
            observedAt: Date(),
            allowsAuthoritativeDaily: allowsAuthoritativeDaily
        ) else {
            return
        }

        do {
            try store.record([aggregated])
        } catch {
            AppLog.usage.error(
                "Failed to persist provider usage observations: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    private func representativeOpenRouterMetrics(from accountMetrics: [UUID: UsageMetrics]) -> UsageMetrics? {
        if openRouterAccountStore.defaultAccountIsEnabled,
           let defaultMetrics = accountMetrics[OpenRouterAccount.defaultID] {
            return defaultMetrics
        }
        return openRouterAccountStore.enabledAccounts.lazy.compactMap { accountMetrics[$0.id] }.first
    }

    // MARK: - Provider strategy

    private func hasProviderAccess(_ service: ServiceType) -> Bool {
        switch service {
        case .claudeCode:
            return claudeCodeService.hasAccess
        case .codexCli:
            return false
        case .xai,
             .kimiCode,
             .zaiCodingPlan,
             .githubCopilot,
             .museCode,
             .claudePlatform,
             .antigravity:
            // xAI's simple leg is the Cursor dashboard; Grok accounts are
            // gated separately by their own store.
            return simpleProviders[service]?.hasAccess ?? false
        case .openRouter:
            // Access means at least one enabled key has its Keychain item.
            return openRouterAccountStore.enabledAccounts.contains {
                openRouterService.canAccess(account: $0)
            }
        }
    }

    /// Fetch for the single-account providers, including the Cursor leg of xAI
    /// (Claude Code, Codex, Grok, and OpenRouter have account-aware paths).
    private func fetchSimpleProviderMetrics(_ service: ServiceType) async throws -> UsageMetrics {
        do {
            let result: UsageMetrics
            switch service {
            case .xai,
                 .kimiCode,
                 .zaiCodingPlan,
                 .githubCopilot,
                 .museCode,
                 .claudePlatform,
                 .antigravity:
                guard let provider = simpleProviders[service] else { throw ServiceError.notAuthenticated }
                result = try await provider.fetchUsageMetrics()
            case .claudeCode, .codexCli, .openRouter:
                preconditionFailure("Account-aware providers use dedicated fetch paths")
            }
            _ = try Self.validatedProviderMetrics(result, for: service)
            parseHealthStore.recordSuccess(service)
            return result
        } catch {
            parseHealthStore.recordFailure(service, error: error)
            throw error
        }
    }
}
