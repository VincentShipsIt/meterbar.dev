import Foundation
import MeterBarShared
import os

/// Reaching the providers: fan-out, per-account and single-account fetches,
/// and the representative reading picked from a set of accounts.
///
/// Nothing here commits. Every fetcher returns its result and only reads the
/// manager's cache for a graceful-degradation fallback, after its awaits, so
/// `UsageDataManager.swift` stays the one place that publishes a snapshot.
extension UsageDataManager {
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
    struct SimpleProviderRefresh: @unchecked Sendable {
        let metrics: [ServiceType: UsageMetrics]
        let states: [ServiceType: (state: ProviderRefreshState, reason: String?)]
        /// First failure for the provider-wide refresh report; all failures
        /// are committed separately under their provider/account keys.
        let firstFailure: Error?
        let failures: [ServiceType: Error]
    }

    func refreshSimpleProviders() async -> SimpleProviderRefresh {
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
    func recordUsageObservations(for services: [ServiceType]) {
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
    var simpleServices: [ServiceType] {
        ServiceType.allCases
            .filter { simpleProviders[$0] != nil }
            .sorted { $0.sortOrder < $1.sortOrder }
    }

    /// `@unchecked Sendable` for the same reason as `IndexedFetch`: main-actor
    /// state that never actually leaves the main actor, carrying an `any Error`.
    struct AccountFetchResult: @unchecked Sendable {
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
    func acceptedAccountFetch(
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

    func claudeAccountFetch(
        isEnabled: Bool,
        trigger: ClaudeTokenRefreshTrigger
    ) async -> AccountFetchResult? {
        guard isEnabled else { return nil }
        return await fetchClaudeCodeAccountMetrics(trigger: trigger)
    }

    func codexAccountFetch(isEnabled: Bool) async -> AccountFetchResult? {
        guard isEnabled else { return nil }
        return await fetchCodexAccountMetrics()
    }

    func grokAccountFetch(isEnabled: Bool) async -> AccountFetchResult? {
        guard isEnabled else { return nil }
        return await fetchGrokAccountMetrics()
    }

    func openRouterAccountFetch(isEnabled: Bool) async -> AccountFetchResult? {
        guard isEnabled else { return nil }
        return await fetchOpenRouterAccountMetrics()
    }

    func fetchClaudeCodeAccountMetrics(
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

    func representativeClaudeCodeMetrics(from accountMetrics: [UUID: UsageMetrics]) -> UsageMetrics? {
        if claudeCodeAccountStore.defaultAccountIsEnabled,
           let defaultMetrics = accountMetrics[ClaudeCodeAccount.defaultID] {
            return defaultMetrics
        }
        return claudeCodeAccountStore.enabledAccounts.lazy.compactMap { accountMetrics[$0.id] }.first
    }

    func fetchCodexAccountMetrics() async -> AccountFetchResult {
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

    func representativeCodexMetrics(from accountMetrics: [UUID: UsageMetrics]) -> UsageMetrics? {
        if codexAccountStore.defaultAccountIsEnabled,
           let defaultMetrics = accountMetrics[CodexAccount.defaultID] {
            return defaultMetrics
        }
        return codexAccountStore.enabledAccounts.lazy.compactMap { accountMetrics[$0.id] }.first
    }

    func fetchGrokAccountMetrics() async -> AccountFetchResult {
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

    func representativeGrokMetrics(from accountMetrics: [UUID: UsageMetrics]) -> UsageMetrics? {
        if grokAccountStore.defaultAccountIsEnabled,
           let defaultMetrics = accountMetrics[GrokAccount.defaultID] {
            return defaultMetrics
        }
        return grokAccountStore.enabledAccounts.lazy.compactMap { accountMetrics[$0.id] }.first
    }

    func fetchOpenRouterAccountMetrics() async -> AccountFetchResult {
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

    func representativeOpenRouterMetrics(from accountMetrics: [UUID: UsageMetrics]) -> UsageMetrics? {
        if openRouterAccountStore.defaultAccountIsEnabled,
           let defaultMetrics = accountMetrics[OpenRouterAccount.defaultID] {
            return defaultMetrics
        }
        return openRouterAccountStore.enabledAccounts.lazy.compactMap { accountMetrics[$0.id] }.first
    }

    func hasProviderAccess(_ service: ServiceType) -> Bool {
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
             .museApp,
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
    func fetchSimpleProviderMetrics(_ service: ServiceType) async throws -> UsageMetrics {
        do {
            let result: UsageMetrics
            switch service {
            case .xai,
                 .kimiCode,
                 .zaiCodingPlan,
                 .githubCopilot,
                 .museCode,
                 .museApp,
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

    private static func validatedProviderMetrics(_ metrics: UsageMetrics, for service: ServiceType) throws -> UsageMetrics {
        guard metrics.service == service, !metrics.hasInvalidBlockingQuota else { throw ServiceError.parsingError(nil) }
        return metrics
    }
}
