import Foundation
import MeterBarShared

/// Turning fetch results into provider states, skip reasons and the account
/// maps to commit. These helpers write only to what the caller hands them;
/// `UsageDataManager.swift` owns the commit itself.
extension UsageDataManager {
    static let disabledReason = "Provider is turned off in MeterBar."
    static let demoModeReason = "Demo mode is showing sample data."
    static let notSignedInReason = "No readable credentials for this provider."
    static let noEnabledAccountsReason = "No enabled accounts for this provider."
    static let refreshContendedReason = "Another MeterBar refresh is already running."
    static let refreshLockUnavailableReason = "The shared MeterBar refresh lock is unavailable."

    /// Folds one Codex/Grok/OpenRouter-shaped account phase into the committed
    /// snapshot: publish the fetch result and its representative, or clear the
    /// phase's caches and mark it skipped when it never ran (disabled or no
    /// enabled accounts). Claude has its own block in `refreshAll`.
    func foldUniformAccountPhase(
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
    func mergeAccountMetrics(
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

    func skippedRefreshReport(startedAt: Date, enabledReason: String) -> UsageRefreshReport {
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

    func claudeCodeSkipReason(hasEnabledAccount: Bool) -> String {
        if !providerVisibilityStore.isEnabled(.claudeCode) { return Self.disabledReason }
        if !hasEnabledAccount { return "No enabled Claude Code accounts." }
        return Self.notSignedInReason
    }

    /// Map a multi-account fetch onto one provider-level state. Any successful
    /// account means the provider refreshed; otherwise a recorded failure wins
    /// over an unreachable/no-account skip.
    func accountFetchState(_ fetch: AccountFetchResult) -> (ProviderRefreshState, String?) {
        if fetch.successCount > 0 { return (.refreshed, nil) }
        if let failure = fetch.firstFailure {
            return (.failed, ServiceSupport.safeErrorMessage(for: failure))
        }
        return (.skipped, Self.notSignedInReason)
    }
}
