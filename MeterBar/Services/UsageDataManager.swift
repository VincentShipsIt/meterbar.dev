import Combine
import Foundation
import MeterBarShared
import os
/// Publishes every provider's usage, and is the one place that commits it.
///
/// This file holds the published state, the refresh cycle and its commits.
/// The rest of the manager lives beside it:
/// - `UsageProviding.swift`: the protocols the providers are reached through.
/// - `UsageDataManager+ProviderFetch.swift`: fetching, without committing.
/// - `UsageDataManager+RefreshOutcome.swift`: provider states and skip reasons.
/// - `UsageDataManager+Wake.swift`: catching up after sleep.
/// - `UsageRefreshScheduler.swift`: when the next automatic refresh runs.
/// - `UsageMetricsCacheStore.swift`: reading and writing the cached snapshot.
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
    @Published var isLoading: Bool = false {
        didSet { refreshChangedSessions() }
    }
    /// Providers whose stored session changed while a refresh was running. That
    /// refresh may still carry the previous session's result.
    private var sessionsChangedMidRefresh: Set<ServiceType> = []
    @Published private(set) var refreshFailures: [ProviderAccount: Error] = [:]
    /// Human-readable explanation for the interval currently installed. The
    /// Diagnostics page reads this value; no activity timestamps are exposed.
    var effectiveRefreshReason: String { refreshScheduler.effectiveReason }
    var scheduledRefreshInterval: TimeInterval? { refreshScheduler.scheduledInterval }
    var scheduledRefreshRepeats: Bool { refreshScheduler.scheduledRepeats }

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
    private(set) var codexAccountMetricsGeneration: [UUID: UInt64] = [:]
    private(set) var grokAccountMetricsGeneration: [UUID: UInt64] = [:]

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

    let claudeCodeService: ClaudeCodeUsageProviding
    /// The single-account providers, keyed by service. One table rather than a
    /// stored property per provider, so a new single-account provider is one
    /// entry here instead of another init parameter and `switch` arm.
    let simpleProviders: [ServiceType: SimpleUsageProviding]
    let codexCliService: CodexUsageProviding
    let openRouterService: OpenRouterUsageProviding
    let grokService: GrokUsageProviding
    let claudeCodeAccountStore: ClaudeCodeAccountStore
    let codexAccountStore: CodexAccountStore
    let grokAccountStore: GrokAccountStore
    let openRouterAccountStore: OpenRouterAccountStore
    let providerVisibilityStore: ProviderVisibilityStore
    let parseHealthStore: ProviderParseHealthStore
    private let refreshLockMode: UsageRefreshLockMode
    private let refreshLockFactory: @Sendable () -> WakeLock
    private let accountFailoverCoordinator: AccountFailoverCoordinator

    /// Where polled running counters are accumulated into a dated series.
    ///
    /// Its own artifact, not shared with the scan caches: those are derived
    /// from log files that can be re-read, while this ledger is the only copy
    /// of Cursor's and OpenRouter's history that will ever exist. `CostTracker`
    /// reads the same file back when it builds the published summary.
    let usageLedgerStore: ProviderUsageLedgerStore?

    /// When true, the manager publishes the synthetic `DemoData` fixture and
    /// performs no real fetches, cache reads, or shared-store writes. Gated at
    /// `shared` on `DemoMode.isActive`; never touches real user data.
    let demoMode: Bool

    private let preferences: UserDefaults
    private let cacheStore: UsageMetricsCacheStore
    private let refreshScheduler: UsageRefreshScheduler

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
            .museApp: MuseAppService.shared,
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
        self.preferences = preferences
        cacheStore = UsageMetricsCacheStore(defaults: cacheDefaults, sharedStore: sharedStore)
        self.parseHealthStore = parseHealthStore ?? .shared
        self.accountFailoverCoordinator = accountFailoverCoordinator ?? .shared
        self.refreshLockMode = refreshLockMode
        self.refreshLockFactory = refreshLockFactory
        refreshScheduler = UsageRefreshScheduler(now: adaptiveNow, powerState: adaptivePowerState)
        refreshIntervalRaw = Self.savedRefreshInterval(in: preferences).rawValue

        guard !demoMode else {
            // Publish the synthetic fixture and stop: no cached reads, no
            // per-account metrics, no auto-refresh timer. Real caches are left
            // untouched so a normal launch is unaffected.
            metrics = DemoData.metrics()
            return
        }

        usageCache = cacheStore.load()
        refreshScheduler.setQuotaBaseline(usageCache)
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
        refreshScheduler.recordInteraction()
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
            nextFailures[ProviderAccount(service: service, scope: .providerWide)] =
                acceptsSimpleResult(for: service) ? simpleResults.failures[service] : nil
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
        newMetrics.merge(
            simpleResults.metrics.filter { $0.key != .xai && acceptsSimpleResult(for: $0.key) }
        ) { _, refreshed in refreshed }
        states.merge(simpleResults.states.filter { $0.key != .xai }) { _, refreshed in refreshed }
        for service in simpleResults.metrics.keys where service != .xai && !acceptsSimpleResult(for: service) {
            states[service] = (.skipped, "Its settings changed during the refresh.")
        }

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
             .museApp,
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
             .museApp,
             .claudePlatform,
             .antigravity:
            return nil
        }
    }

    /// Drops the reading of a session that was replaced or removed, then reads
    /// the new one. A refresh already running finishes first.
    func sessionChanged(for service: ServiceType) async {
        guard !demoMode else { return }
        metrics.removeValue(forKey: service)
        clearFailures(for: service)
        publishMetrics()
        guard !isLoading else {
            sessionsChangedMidRefresh.insert(service)
            return
        }
        await refresh(service: service)
    }

    /// False when the provider was switched off, or its session changed, after
    /// the running refresh asked it.
    private func acceptsSimpleResult(for service: ServiceType) -> Bool {
        providerVisibilityStore.isEnabled(service) && !sessionsChangedMidRefresh.contains(service)
    }

    private func refreshChangedSessions() {
        guard !isLoading, !sessionsChangedMidRefresh.isEmpty else { return }
        let services = sessionsChangedMidRefresh
        sessionsChangedMidRefresh = []
        Task {
            for service in services { await refresh(service: service) }
        }
    }

    func refresh(service: ServiceType) async {
        guard !demoMode else { return }
        refreshScheduler.recordInteraction()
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
                if let cachedData = cacheStore.loadProviderMetrics()[service] {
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
             .museApp,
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
             .museApp,
             .claudePlatform,
             .antigravity:
            preconditionFailure("Single-account providers use refreshedSimpleMetrics")
        }

        if let cachedMetric = metrics[service] { return cachedMetric }
        throw ServiceError.notAuthenticated
    }

    /// Persist and broadcast the current snapshot. Every mutation that changes
    /// what an observer would see funnels through here, so the three caches can
    /// never drift apart and `refreshGeneration` advances exactly once per
    /// committed change — which is what the notification layer subscribes to.
    private func publishMetrics() {
        let quotaMoved = refreshScheduler.recordQuotaMovement(usageCache)
        cacheStore.save(usageCache, accountSnapshots: accountSnapshots())
        refreshGeneration &+= 1
        // Codex reset-credit and other publish-only paths skip the refresh
        // methods' adaptive defer, so reschedule here when movement is real.
        if quotaMoved {
            rescheduleAdaptiveRefreshIfNeeded()
        }
    }

    /// The enabled accounts' readings under their display names, in the order
    /// the widget and the CLI list them.
    private func accountSnapshots() -> [AccountUsageSnapshot] {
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
        return claudeSnapshots + codexSnapshots + grokSnapshots + openRouterSnapshots
    }

    func accountFailures(for service: ServiceType) -> [UUID: ServiceError] {
        refreshFailures.reduce(into: [:]) { result, entry in
            guard entry.key.service == service, case let .account(id) = entry.key.scope else { return }
            result[id.value] = ServiceSupport.serviceError(from: entry.value)
        }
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
        refreshScheduler.schedule(refreshInterval) { [weak self] in
            await self?.refreshAll(trigger: .background)
        }
    }

    private func rescheduleAdaptiveRefreshIfNeeded() {
        guard refreshInterval == .adaptive else { return }
        setupAutoRefresh()
    }

    private func observeAdaptivePowerChanges() {
        refreshScheduler.observePowerChanges { [weak self] in
            guard let self, self.refreshInterval == .adaptive else { return }
            self.objectWillChange.send()
            self.rescheduleAdaptiveRefreshIfNeeded()
        }
    }

    private static func savedRefreshInterval(in preferences: UserDefaults) -> RefreshInterval {
        guard let rawValue = preferences.object(forKey: StorageKeys.refreshInterval) as? Int else {
            return .defaultInterval
        }
        return RefreshInterval(rawValue: rawValue) ?? .defaultInterval
    }
}
