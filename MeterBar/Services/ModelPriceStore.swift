import Combine
import Foundation
import MeterBarShared
import os

/// Keeps model prices current between app releases (#735).
///
/// Prices come from the file bundled with the app. At most once a day, right
/// before a cost scan, the app downloads the same file from the public
/// repository. A download that fails or breaks a rule changes nothing.
@MainActor
final class ModelPriceStore: ObservableObject {
    static let shared = ModelPriceStore()

    typealias Fetch = @concurrent @Sendable (_ etag: String?) async throws -> ModelPriceResponse

    private static let refreshInterval: TimeInterval = 24 * 60 * 60

    /// The day the prices in use were last checked against their sources.
    @Published private(set) var asOfDate: Date
    @Published private(set) var isAutomaticUpdateEnabled: Bool

    private let userDefaults: UserDefaults
    private let cache: ModelPriceCache?
    private let fetch: Fetch
    private let now: () -> Date
    private var isRefreshing = false

    init(
        userDefaults: UserDefaults = .standard,
        cache: ModelPriceCache? = .applicationSupport,
        fetch: Fetch? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        self.userDefaults = userDefaults
        self.cache = cache
        self.now = now
        if let fetch {
            self.fetch = fetch
        } else {
            let client = ModelPriceClient()
            self.fetch = { try await client.fetch(etag: $0) }
        }
        isAutomaticUpdateEnabled = userDefaults.object(forKey: StorageKeys.modelPriceUpdatesEnabled) as? Bool ?? true
        cache?.activate(now: now())
        asOfDate = ModelPricing.activeTable.asOfDate
    }

    /// Off stops the download. The last accepted prices stay in use.
    func setAutomaticUpdateEnabled(_ isEnabled: Bool) {
        isAutomaticUpdateEnabled = isEnabled
        userDefaults.set(isEnabled, forKey: StorageKeys.modelPriceUpdatesEnabled)
    }

    func refreshIfDue() async {
        let startedAt = now()
        guard isAutomaticUpdateEnabled, !isRefreshing, isDue(at: startedAt) else { return }

        isRefreshing = true
        defer { isRefreshing = false }
        // Recorded before the request, so a failing one also waits a day.
        userDefaults.set(startedAt, forKey: StorageKeys.modelPriceLastCheckAt)

        // A copy that no longer validates must be replaced, so its ETag is not sent.
        let etag = cache?.load(now: startedAt)?.etag
        do {
            let fetch = fetch
            let response = try await ServiceSupport.detached(priority: .utility) { try await fetch(etag) }
            guard case let .document(body, newTag) = response else { return }

            let table = try ModelPriceCache.validated(body, now: startedAt)
            ModelPricing.activate(table)
            asOfDate = table.asOfDate
            try cache?.save(body, etag: newTag)
        } catch {
            AppLog.cost.notice("Model prices not updated: \(String(describing: error), privacy: .private)")
        }
    }

    /// A last check in the future means the clock was set back since.
    private func isDue(at date: Date) -> Bool {
        guard let lastCheck = userDefaults.object(forKey: StorageKeys.modelPriceLastCheckAt) as? Date else {
            return true
        }
        let elapsed = date.timeIntervalSince(lastCheck)
        return elapsed < 0 || elapsed >= Self.refreshInterval
    }
}
