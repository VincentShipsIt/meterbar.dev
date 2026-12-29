import Foundation
import MeterBarShared

/// Turns the caches MeterBar already keeps into the router's candidates.
///
/// Reads nothing itself: every input is a value the caller loaded, so the
/// assembly is testable without an App Group container, and it can carry no
/// credential, path, or email because none of its inputs do.
nonisolated enum RoutingCandidateAssembler {
    /// - Parameters:
    ///   - metrics: the provider-wide snapshots (`loadMetrics()`).
    ///   - accounts: per-account snapshots (`loadAccountMetrics()`).
    ///   - configuration: which providers are hidden and which accounts exist
    ///     and are enabled. `nil` when the app has never written it, in which
    ///     case nothing is known to be hidden. Providers without an account
    ///     list stay disabled until a readable configuration confirms
    ///     visibility.
    ///   - optedInServices: the app's positive opt-in record. Providers in
    ///     `ProviderEnablement.explicitOptInServices` need their entry here as
    ///     well as visibility, because a visibility file written by an older
    ///     app build cannot list them as hidden. `nil` (never written or
    ///     unreadable) keeps those providers disabled.
    ///   - health: persisted fetch and parse health per provider.
    static func assemble(
        metrics: [ServiceType: UsageMetrics],
        accounts: [AccountUsageSnapshot],
        configuration: UsageRefreshConfigurationStore.Snapshot?,
        optedInServices: Set<ServiceType>? = nil,
        health: [ServiceType: ProviderParseHealthRecord]
    ) -> [RoutingCandidate] {
        let hidden = configuration?.hiddenServices ?? []
        var candidates: [RoutingCandidate] = []

        let services = ServiceType.allCases.sorted { $0.sortOrder < $1.sortOrder }
        for service in services where !hidden.contains(service) {
            let serviceHealth = routingHealth(health[service])
            if !hasAccountList(service) {
                // One provider-wide snapshot and no account identity. Being
                // visible is the enabled signal; a legacy or unreadable
                // configuration confirms nothing, so the provider stays out
                // of every recommendation until one is readable.
                candidates.append(RoutingCandidate(
                    service: service,
                    isEnabled: isAccountlessProviderEnabled(
                        service, configuration: configuration, optedIn: optedInServices
                    ),
                    metrics: metrics[service],
                    health: serviceHealth
                ))
                continue
            }
            let configured = configuredAccounts(for: service, in: configuration)
            let snapshots = accounts.filter { $0.metrics.service == service }

            // No per-account snapshots (a Cursor-only xAI user, or a cache
            // written before the account cache existed): the provider-wide
            // snapshot speaks for the provider. A present configuration with no
            // enabled account is authoritative; only a missing legacy
            // configuration permits an unknown account-managed provider. The
            // Cursor source of xAI has no account list, so xAI stays routable.
            guard !snapshots.isEmpty else {
                let isEnabled = service == .xai || configuration == nil || configured.contains { $0.isEnabled }
                candidates.append(RoutingCandidate(
                    service: service,
                    isEnabled: isEnabled,
                    metrics: metrics[service],
                    health: serviceHealth
                ))
                continue
            }

            // Account snapshots exist, so the provider is routed per account;
            // adding its provider-wide roll-up as well would count one quota
            // twice.
            var seen = Set<UUID>()
            for (order, account) in configured.enumerated() {
                seen.insert(account.id)
                let snapshot = snapshots.first { $0.id == account.id }
                candidates.append(RoutingCandidate(
                    service: service,
                    accountID: account.id,
                    accountName: account.name,
                    isEnabled: account.isEnabled,
                    displayOrder: order,
                    metrics: snapshot?.metrics,
                    health: serviceHealth
                ))
            }
            // Keep removed accounts explainable, but a cache cannot revive
            // membership absent from an authoritative configuration. Sort the
            // legacy/orphan tail by UUID so cache serialization order cannot
            // change account priority or rejection order.
            let unlisted = snapshots.filter { !seen.contains($0.id) }
                .sorted { $0.id.uuidString < $1.id.uuidString }
            for (offset, snapshot) in unlisted.enumerated() {
                candidates.append(RoutingCandidate(
                    service: service,
                    accountID: snapshot.id,
                    accountName: snapshot.name,
                    isEnabled: configuration == nil,
                    displayOrder: configured.count + offset,
                    metrics: snapshot.metrics,
                    health: serviceHealth
                ))
            }
        }
        return candidates
    }

    /// Sustained failures reject the provider; any recent failure scores it down.
    static func routingHealth(_ record: ProviderParseHealthRecord?) -> RoutingProviderHealth {
        guard let record else {
            return .healthy
        }
        if record.isSustainedOrParseFailure {
            return .failing
        }
        return record.consecutiveFailures > 0 ? .degraded : .healthy
    }

    /// Whether the provider keeps a user-managed account list, which is what
    /// `configuredAccounts(for:in:)` reads. The others are provider-wide.
    private static func hasAccountList(_ service: ServiceType) -> Bool {
        switch service {
        case .claudeCode,
             .codexCli,
             .xai,
             .openRouter:
            true
        case .kimiCode,
             .zaiCodingPlan,
             .githubCopilot,
             .museCode,
             .museApp,
             .claudePlatform,
             .antigravity:
            false
        }
    }

    private static func isAccountlessProviderEnabled(
        _ service: ServiceType,
        configuration: UsageRefreshConfigurationStore.Snapshot?,
        optedIn: Set<ServiceType>?
    ) -> Bool {
        guard configuration != nil else {
            return false
        }
        guard ProviderEnablement.explicitOptInServices.contains(service) else {
            return true
        }
        return optedIn?.contains(service) == true
    }

    private struct ConfiguredAccount {
        let id: UUID
        let name: String
        let isEnabled: Bool
    }

    private static func configuredAccounts(
        for service: ServiceType,
        in configuration: UsageRefreshConfigurationStore.Snapshot?
    ) -> [ConfiguredAccount] {
        guard let configuration else {
            return []
        }
        switch service {
        case .claudeCode:
            return configuration.claudeAccounts.map {
                ConfiguredAccount(id: $0.id, name: $0.name, isEnabled: $0.isEnabled)
            }
        case .codexCli:
            return configuration.codexAccounts.map {
                ConfiguredAccount(id: $0.id, name: $0.name, isEnabled: $0.isEnabled)
            }
        case .xai:
            return configuration.grokAccounts.map {
                ConfiguredAccount(id: $0.id, name: $0.name, isEnabled: $0.isEnabled)
            }
        case .openRouter:
            return configuration.openRouterAccounts.map {
                ConfiguredAccount(id: $0.id, name: $0.name, isEnabled: $0.isEnabled)
            }
        case .kimiCode,
             .zaiCodingPlan,
             .githubCopilot,
             .museCode,
             .museApp,
             .claudePlatform,
             .antigravity:
            return []
        }
    }
}
