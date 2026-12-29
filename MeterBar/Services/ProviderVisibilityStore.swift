import Combine
import MeterBarShared
import Foundation

final class ProviderVisibilityStore: ObservableObject {
    static let shared = ProviderVisibilityStore()

    @Published private(set) var hiddenServices: Set<ServiceType> = []

    private let userDefaults: UserDefaults
    private let refreshConfigurationDirectory: URL?
    private let storageKey = StorageKeys.hiddenProviderServices

    var enabledServices: Set<ServiceType> {
        Set(ServiceType.allCases).subtracting(hiddenServices)
    }

    /// Internal (not private) so tests can construct an instance backed by an
    /// isolated `UserDefaults` suite; production code uses `shared`.
    init(userDefaults: UserDefaults = .standard, refreshConfigurationDirectory: URL? = nil) {
        self.userDefaults = userDefaults
        self.refreshConfigurationDirectory = refreshConfigurationDirectory
            ?? (userDefaults === UserDefaults.standard ? SharedMetricsStore.containerURL : nil)
        load()
        persistRefreshConfiguration()
    }

    /// Read-only projection used by the CLI after decoding the app's explicit
    /// shared configuration file.
    init(hiddenServices: Set<ServiceType>) {
        userDefaults = .standard
        refreshConfigurationDirectory = nil
        self.hiddenServices = hiddenServices
    }

    func isEnabled(_ service: ServiceType) -> Bool {
        !hiddenServices.contains(service)
    }

    func set(_ service: ServiceType, isEnabled enabled: Bool) {
        var nextHiddenServices = hiddenServices

        if enabled {
            nextHiddenServices.remove(service)
        } else {
            nextHiddenServices.insert(service)
        }

        guard nextHiddenServices != hiddenServices else { return }
        hiddenServices = nextHiddenServices
        switch service {
        case .openRouter:
            userDefaults.set(enabled, forKey: StorageKeys.openRouterProviderEnabled)
        case .kimiCode:
            userDefaults.set(enabled, forKey: StorageKeys.kimiCodeProviderEnabled)
        case .zaiCodingPlan:
            userDefaults.set(enabled, forKey: StorageKeys.zaiCodingPlanProviderEnabled)
        case .githubCopilot:
            userDefaults.set(enabled, forKey: StorageKeys.githubCopilotProviderEnabled)
        case .museCode:
            userDefaults.set(enabled, forKey: StorageKeys.museCodeProviderEnabled)
        case .museApp:
            userDefaults.set(enabled, forKey: StorageKeys.museAppProviderEnabled)
        case .claudePlatform:
            userDefaults.set(enabled, forKey: StorageKeys.claudePlatformProviderEnabled)
        case .antigravity:
            userDefaults.set(enabled, forKey: StorageKeys.antigravityProviderEnabled)
        case .xai:
            userDefaults.set(enabled, forKey: StorageKeys.xaiProviderEnabled)
        case .claudeCode, .codexCli:
            break
        }
        save()
    }

    private func load() {
        let rawValues = userDefaults.stringArray(forKey: storageKey) ?? []
        hiddenServices = Set(rawValues.compactMap(ServiceType.init(rawValue:)))
        // Opt-in providers stay hidden until their own preference key says
        // otherwise, so a stale entry in the hidden list is never a decision.
        if !userDefaults.bool(forKey: StorageKeys.openRouterProviderEnabled) {
            hiddenServices.insert(.openRouter)
        }
        if !userDefaults.bool(forKey: StorageKeys.kimiCodeProviderEnabled) {
            hiddenServices.insert(.kimiCode)
        }
        if !userDefaults.bool(forKey: StorageKeys.zaiCodingPlanProviderEnabled) {
            hiddenServices.insert(.zaiCodingPlan)
        }
        if !userDefaults.bool(forKey: StorageKeys.githubCopilotProviderEnabled) {
            hiddenServices.insert(.githubCopilot)
        }
        if !userDefaults.bool(forKey: StorageKeys.museCodeProviderEnabled) {
            hiddenServices.insert(.museCode)
        }
        if !userDefaults.bool(forKey: StorageKeys.museAppProviderEnabled) {
            hiddenServices.insert(.museApp)
        }
        if !userDefaults.bool(forKey: StorageKeys.claudePlatformProviderEnabled) {
            hiddenServices.insert(.claudePlatform)
        }
        if !userDefaults.bool(forKey: StorageKeys.antigravityProviderEnabled) {
            hiddenServices.insert(.antigravity)
        }
        // xAI is a first-class provider, so only an explicit opt-out hides it.
        // The hidden list may carry the legacy "Grok" or "Cursor" entries,
        // which both decode to `.xai`. "Grok" was never a decision on its own
        // (see below) and a hidden Cursor must not hide the merged provider
        // for someone who still uses Grok, so only the preference key decides.
        // While Grok was opt-in, `load()` inserted it into `hiddenServices` and
        // any later `save()` persisted it into the hidden list — including for
        // users who never opened the setting.
        if userDefaults.object(forKey: StorageKeys.xaiProviderEnabled) as? Bool == false {
            hiddenServices.insert(.xai)
        } else {
            hiddenServices.remove(.xai)
        }
    }

    private func save() {
        let rawValues = hiddenServices.map(\.rawValue).sorted()
        userDefaults.set(rawValues, forKey: storageKey)
        persistRefreshConfiguration()
    }

    private func persistRefreshConfiguration() {
        guard let refreshConfigurationDirectory else { return }
        UsageRefreshConfigurationStore.saveVisibility(
            hiddenServices,
            directory: refreshConfigurationDirectory
        )
        UsageRefreshConfigurationStore.saveOptedInServices(
            ProviderEnablement.explicitOptInServices.subtracting(hiddenServices),
            directory: refreshConfigurationDirectory
        )
    }
}
