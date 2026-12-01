import Foundation
import MeterBarShared

/// Decides whether an opt-in provider is enabled in the current process.
///
/// The app stores the toggle in its own `UserDefaults` domain. The bundled
/// `meterbar` CLI is a bare executable with no bundle identifier, so its
/// `UserDefaults.standard` is a different domain that never holds the key.
/// Outside the app the answer comes from the same shared visibility projection
/// the CLI already uses for `hiddenServices`, and fails closed when it is
/// missing or unreadable. Inside the app this is exactly the old
/// `UserDefaults` read: no disk access, off by default.
nonisolated enum ProviderEnablement {
    /// `Bundle.main.bundleIdentifier` is nil for the bare CLI executable and
    /// set for the app (Release and Debug ids) and for XCTest hosts, which
    /// keeps tests on the `UserDefaults` path. Evaluated once.
    nonisolated static let isAppProcess: Bool = Bundle.main.bundleIdentifier != nil

    /// `sharedDirectory` is an autoclosure so the app path never resolves the
    /// App Group container.
    nonisolated static func isEnabled(
        _ service: ServiceType,
        preferenceKey: String,
        userDefaults: UserDefaults = .standard,
        sharedDirectory: @autoclosure () -> URL? = SharedMetricsStore.containerURL,
        isAppProcess: Bool = ProviderEnablement.isAppProcess
    ) -> Bool {
        if isAppProcess {
            return userDefaults.bool(forKey: preferenceKey)
        }
        guard let hiddenServices = UsageRefreshConfigurationStore.loadHiddenServices(
            directory: sharedDirectory()
        ) else {
            return false
        }
        return !hiddenServices.contains(service)
    }
}
