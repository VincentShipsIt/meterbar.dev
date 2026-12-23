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
    private var refreshInProgress: Task<Void, Never>?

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

    /// Every caller waits for a download already in progress, so no scan starts
    /// on prices that are about to change.
    ///
    /// `isScanning` is asked in the same main-actor step that starts the
    /// download, so no scan can begin in between.
    func refreshIfDue(unless isScanning: @MainActor () -> Bool = { false }) async {
        if let refreshInProgress { return await refreshInProgress.value }
        let startedAt = now()
        guard !isScanning(), isAutomaticUpdateEnabled, isDue(at: startedAt) else { return }

        let refresh = Task { await self.refresh(startedAt: startedAt) }
        refreshInProgress = refresh
        await refresh.value
    }

    private func refresh(startedAt: Date) async {
        defer { refreshInProgress = nil }
        // Prices that cannot be saved are never used, so do not ask for them.
        guard let cache else { return }
        // Recorded before the request, so a failing one also waits a day.
        userDefaults.set(startedAt, forKey: StorageKeys.modelPriceLastCheckAt)

        // A copy that no longer validates must be replaced, so its ETag is not sent.
        let etag = cache.load(now: startedAt)?.etag
        do {
            let fetch = fetch
            let response = try await ServiceSupport.detached(priority: .utility) { try await fetch(etag) }
            guard case let .document(body, newTag) = response else { return }

            let table = try ModelPriceCache.validated(body, now: startedAt)
            // Turned off while the download ran.
            guard isAutomaticUpdateEnabled else { return }
            // Saved first: prices in use now must still be in use after a relaunch.
            try cache.save(body, etag: newTag)
            ModelPricing.activate(table)
            asOfDate = table.asOfDate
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
