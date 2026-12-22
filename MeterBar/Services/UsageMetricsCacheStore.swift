import Foundation
import MeterBarShared

/// Reads and writes the last committed `UsageCache`: the app's own defaults,
/// plus the app-group snapshot the widget and the CLI read.
@MainActor
struct UsageMetricsCacheStore {
    /// The account-aware providers and the defaults key each one is cached under.
    private static let accountCaches: [(service: ServiceType, key: String)] = [
        (.claudeCode, StorageKeys.cachedClaudeCodeAccountMetrics),
        (.codexCli, StorageKeys.cachedCodexAccountMetrics),
        (.xai, StorageKeys.cachedGrokAccountMetrics),
        (.openRouter, StorageKeys.cachedOpenRouterAccountMetrics),
    ]

    let defaults: UserDefaults
    let sharedStore: SharedDataStore

    /// The cache as of the last commit.
    ///
    /// A bundled CLI process has a different defaults domain than the app, so
    /// whatever its defaults lack falls back to the app-group snapshot. That
    /// way failures preserve the same last-known-good values `meterbar usage`
    /// already exposes.
    func load() -> UsageCache {
        var cache = UsageCache()
        let providerMetrics = loadProviderMetrics()
        cache.replaceProviderMetrics(providerMetrics.isEmpty ? sharedStore.loadMetrics() : providerMetrics)

        for (service, key) in Self.accountCaches {
            guard let data = defaults.data(forKey: key),
                  let accounts = MetricsCodec.decodeAccountMap(data, service: service) else { continue }
            cache.replaceAccounts(accounts, for: service)
        }
        let missing = Self.accountCaches.map(\.service).filter { cache.accounts(for: $0).isEmpty }
        guard !missing.isEmpty else { return cache }
        let sharedSnapshots = sharedStore.loadAccountMetrics()
        for service in missing {
            cache.replaceAccounts(Self.sharedFallback(service, from: sharedSnapshots), for: service)
        }
        return cache
    }

    /// The provider-wide metrics in this process's defaults, with no fallback.
    func loadProviderMetrics() -> [ServiceType: UsageMetrics] {
        guard let data = defaults.data(forKey: StorageKeys.cachedUsageMetrics) else { return [:] }
        return MetricsCodec.decode(data)
    }

    /// `accountSnapshots` carries the account names the shared store needs and
    /// the cache does not hold.
    func save(_ cache: UsageCache, accountSnapshots: [AccountUsageSnapshot]) {
        if let data = MetricsCodec.encode(cache.providerMetrics) {
            defaults.set(data, forKey: StorageKeys.cachedUsageMetrics)
        }
        for (service, key) in Self.accountCaches {
            if let data = MetricsCodec.encodeAccountMap(cache.accounts(for: service), service: service) {
                defaults.set(data, forKey: key)
            }
        }
        sharedStore.save(metrics: cache.providerMetrics, accountMetrics: accountSnapshots)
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
}
