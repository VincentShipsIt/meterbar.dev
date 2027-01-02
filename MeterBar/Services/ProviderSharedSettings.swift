import Foundation
import MeterBarShared

/// Small string settings that the bundled CLI must see exactly as the app does.
///
/// The CLI is a separate process with its own `UserDefaults` domain, so a value
/// the user picks in Settings (Z.ai's region, later Copilot's account scope) is
/// mirrored into the app-group directory alongside the other refresh
/// configuration. It never holds a credential — those live in the Keychain.
nonisolated enum ProviderSharedSettings {
    private static let fileName = "refresh-provider-settings-v1.json"

    static func value(
        for key: String,
        directory: URL? = SharedMetricsStore.containerURL
    ) -> String? {
        load(directory: directory)[key]
    }

    static func set(
        _ value: String?,
        for key: String,
        directory: URL? = SharedMetricsStore.containerURL
    ) {
        guard let directory else { return }
        var settings = load(directory: directory)
        settings[key] = value
        guard let data = try? JSONEncoder().encode(settings) else { return }
        try? SecureFileWriter.write(data, to: directory.appendingPathComponent(fileName))
    }

    private static func load(directory: URL?) -> [String: String] {
        guard let directory,
              let data = try? Data(contentsOf: directory.appendingPathComponent(fileName)) else {
            return [:]
        }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }
}

/// The user's Z.ai region choice. Unknown or missing values fall back to the
/// international host, never to anything user-supplied.
nonisolated enum ZaiRegionSetting {
    static let key = "zaiCodingPlanRegion"

    static func current(directory: URL? = SharedMetricsStore.containerURL) -> ZaiCodingPlanRegion {
        ProviderSharedSettings.value(for: key, directory: directory)
            .flatMap(ZaiCodingPlanRegion.init(rawValue:)) ?? .default
    }

    static func save(_ region: ZaiCodingPlanRegion, directory: URL? = SharedMetricsStore.containerURL) {
        ProviderSharedSettings.set(region.rawValue, for: key, directory: directory)
    }
}

/// Where GitHub Copilot's billing is read from: the billing scope, the account
/// login, and (for organization-managed licences) the organization. Logins are
/// validated on the way in and on the way out, because they are interpolated
/// into a request path.
nonisolated struct GitHubCopilotAccountConfig: Equatable {
    // MARK: Internal

    var scope: GitHubCopilotBillingScope = .personal
    var username: String?
    var organization: String?

    /// Enough to build a request: a username, and an organization when the
    /// licence is organization-managed.
    var isComplete: Bool {
        username != nil && (scope == .personal || organization != nil)
    }

    static func load(directory: URL? = SharedMetricsStore.containerURL) -> GitHubCopilotAccountConfig {
        func login(_ key: String) -> String? {
            ProviderSharedSettings.value(for: key, directory: directory).flatMap {
                GitHubLogin.isValid($0) ? $0 : nil
            }
        }
        return GitHubCopilotAccountConfig(
            scope: ProviderSharedSettings.value(for: scopeKey, directory: directory)
                .flatMap(GitHubCopilotBillingScope.init(rawValue:)) ?? .personal,
            username: login(usernameKey),
            organization: login(organizationKey)
        )
    }

    /// The last account classification, persisted (as a secret-free token) so
    /// the CLI's `doctor` can report it without making a request.
    static func loadSupport(directory: URL? = SharedMetricsStore.containerURL) -> GitHubCopilotAccountSupport? {
        ProviderSharedSettings.value(for: supportKey, directory: directory)
            .flatMap(GitHubCopilotAccountSupport.init(token:))
    }

    static func saveSupport(
        _ support: GitHubCopilotAccountSupport?,
        directory: URL? = SharedMetricsStore.containerURL
    ) {
        ProviderSharedSettings.set(support?.token, for: supportKey, directory: directory)
    }

    /// Invalid logins are dropped rather than stored, so a bad paste can never
    /// be read back as a request path.
    func save(directory: URL? = SharedMetricsStore.containerURL) {
        ProviderSharedSettings.set(scope.rawValue, for: Self.scopeKey, directory: directory)
        let validUsername = username.flatMap { GitHubLogin.isValid($0) ? $0 : nil }
        let validOrganization = organization.flatMap { GitHubLogin.isValid($0) ? $0 : nil }
        ProviderSharedSettings.set(validUsername, for: Self.usernameKey, directory: directory)
        ProviderSharedSettings.set(validOrganization, for: Self.organizationKey, directory: directory)
    }

    // MARK: Private

    private static let scopeKey = "githubCopilotScope"
    private static let usernameKey = "githubCopilotUsername"
    private static let organizationKey = "githubCopilotOrganization"
    private static let supportKey = "githubCopilotSupport"
}

/// The last Claude Console account classification, persisted as a secret-free
/// token so the CLI's `doctor` can report it without a request. The session
/// cookie itself stays in the Keychain and never reaches the app group.
nonisolated enum ClaudePlatformSupportSetting {
    private static let key = "claudePlatformSupport"

    static func load(directory: URL? = SharedMetricsStore.containerURL) -> ClaudePlatformAccountSupport? {
        ProviderSharedSettings.value(for: key, directory: directory)
            .flatMap(ClaudePlatformAccountSupport.init(rawValue:))
    }

    static func save(_ support: ClaudePlatformAccountSupport?, directory: URL? = SharedMetricsStore.containerURL) {
        ProviderSharedSettings.set(support?.rawValue, for: key, directory: directory)
    }
}

/// Secret-free facts about the muse.ai provider: the last account
/// classification, for the CLI's `doctor`, the browser profile the session came
/// from, and the id of the site action that answered last, so neither process searches the page for it again until the
/// site changes. The session cookie stays in the Keychain.
nonisolated enum MuseAppSharedSetting {
    private static let supportKey = "museAppSupport"
    private static let actionKey = "museAppActionID"
    private static let rejectedKey = "museAppSessionRejected"
    private static let searchBlockedKey = "museAppSearchBlockedUntil"
    private static let browserSourceKey = "museAppBrowserSource"

    /// Which browser profile the session was copied from; nil when pasted.
    static func loadBrowserSource(directory: URL? = SharedMetricsStore.containerURL) -> String? {
        ProviderSharedSettings.value(for: browserSourceKey, directory: directory)
    }

    static func saveBrowserSource(_ id: String?, directory: URL? = SharedMetricsStore.containerURL) {
        ProviderSharedSettings.set(id, for: browserSourceKey, directory: directory)
    }

    static func loadSupport(directory: URL? = SharedMetricsStore.containerURL) -> MuseAppAccountSupport? {
        ProviderSharedSettings.value(for: supportKey, directory: directory)
            .flatMap(MuseAppAccountSupport.init(rawValue:))
    }

    static func saveSupport(_ support: MuseAppAccountSupport?, directory: URL? = SharedMetricsStore.containerURL) {
        ProviderSharedSettings.set(support?.rawValue, for: supportKey, directory: directory)
    }

    /// muse.ai refused the stored session, and it has not been replaced since.
    static func loadIsRejected(directory: URL? = SharedMetricsStore.containerURL) -> Bool {
        ProviderSharedSettings.value(for: rejectedKey, directory: directory) == "true"
    }

    static func saveIsRejected(_ isRejected: Bool, directory: URL? = SharedMetricsStore.containerURL) {
        guard isRejected != loadIsRejected(directory: directory) else { return }
        ProviderSharedSettings.set(isRejected ? "true" : nil, for: rejectedKey, directory: directory)
    }

    /// Nil when it has passed, or lies further ahead than MeterBar ever sets it
    /// (the clock was moved).
    static func loadSearchBlockedUntil(now: Date, directory: URL? = SharedMetricsStore.containerURL) -> Date? {
        let stored = ProviderSharedSettings.value(for: searchBlockedKey, directory: directory)
        guard let seconds = stored.flatMap(Double.init) else { return nil }
        let date = Date(timeIntervalSince1970: seconds)
        return date > now && date <= now.addingTimeInterval(MuseAppService.failedSearchCooldown) ? date : nil
    }

    static func saveSearchBlockedUntil(_ date: Date?, directory: URL? = SharedMetricsStore.containerURL) {
        let value = date.map { String($0.timeIntervalSince1970) }
        guard value != ProviderSharedSettings.value(for: searchBlockedKey, directory: directory) else { return }
        ProviderSharedSettings.set(value, for: searchBlockedKey, directory: directory)
    }

    /// The value becomes a request header, so anything but a plain id is ignored.
    static func loadActionID(directory: URL? = SharedMetricsStore.containerURL) -> String? {
        ProviderSharedSettings.value(for: actionKey, directory: directory)
            .flatMap { MuseAppParser.isActionID($0) ? $0 : nil }
    }

    static func saveActionID(_ id: String, directory: URL? = SharedMetricsStore.containerURL) {
        ProviderSharedSettings.set(id, for: actionKey, directory: directory)
    }
}
