import Combine
import Foundation

/// The update framework, as far as this module knows it. The app target supplies
/// the Sparkle-backed one; the CLI and the tests have none.
public protocol SoftwareUpdateDriver: AnyObject {
    var automaticallyChecksForUpdates: Bool { get set }
    var canCheckForUpdates: Bool { get }
    /// Both publishers send the current value on subscription, then each change.
    var automaticallyChecksForUpdatesPublisher: AnyPublisher<Bool, Never> { get }
    var canCheckForUpdatesPublisher: AnyPublisher<Bool, Never> { get }

    func checkForUpdates()
}

/// Builds and starts a driver. The closure it receives returns the feed override
/// for the selected channel, or `nil` for the Info.plist `SUFeedURL`; the driver
/// must ask again on every check.
public typealias SoftwareUpdateDriverFactory = (
    _ feedURLString: @escaping () -> String?
) -> any SoftwareUpdateDriver

/// Release channel the updater points Sparkle at. Stable uses the feed baked
/// into Info.plist (`SUFeedURL`); Nightly swaps to the rolling master feed at
/// runtime via the updater delegate, so one installed app can test master
/// builds without a full release.
enum UpdateChannel: String, CaseIterable, Identifiable {
    case stable
    case nightly

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .stable: "Stable"
        case .nightly: "Nightly"
        }
    }
}

/// Owns the app's update driver and exposes only user-controlled update actions.
/// Automatic network checks remain off until the user explicitly enables them.
final class SoftwareUpdateController: ObservableObject {
    static let shared = SoftwareUpdateController()

    @Published private(set) var automaticallyChecksForUpdates = false
    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var configurationError: String?
    /// Currently selected release channel. Persisted across launches.
    @Published private(set) var channel: UpdateChannel = .stable

    /// UserDefaults key holding the persisted `UpdateChannel.rawValue`.
    static let channelStorageKey = "MeterBarUpdateChannel"

    /// Rolling nightly feed. Uses the fixed `nightly` pre-release tag (not
    /// `/latest/`, which resolves only to non-prerelease releases) so the URL is
    /// permanent. Signed with the same EdDSA key as stable.
    static let nightlyFeedURLString =
        "https://github.com/VincentShipsIt/meterbar.dev/releases/download/nightly/appcast-nightly.xml"

    /// Feed override for a channel. `nil` means "use the Info.plist `SUFeedURL`"
    /// (the stable feed), which is exactly what Sparkle expects from
    /// `feedURLString(for:)` when no override applies.
    static func resolvedFeedURLString(for channel: UpdateChannel) -> String? {
        switch channel {
        case .stable: nil
        case .nightly: nightlyFeedURLString
        }
    }

    static func loadChannel(from defaults: UserDefaults) -> UpdateChannel {
        guard let raw = defaults.string(forKey: channelStorageKey),
              let channel = UpdateChannel(rawValue: raw) else {
            return .stable
        }
        return channel
    }

    static func persistChannel(_ channel: UpdateChannel, to defaults: UserDefaults) {
        defaults.set(channel.rawValue, forKey: channelStorageKey)
    }

    /// True only for a plausible Ed25519 public key. Debug and PR-gate builds
    /// carry the unsubstituted `$(SPARKLE_PUBLIC_ED_KEY)` build variable in
    /// their Info.plist, which the empty-string check alone would let through.
    nonisolated static func isUsableEDPublicKey(_ rawValue: String) -> Bool {
        let key = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !key.hasPrefix("$("), !key.hasPrefix("${") else { return false }
        guard let decoded = Data(base64Encoded: key) else { return false }
        return decoded.count == 32
    }

    private let userDefaults: UserDefaults

    private var driver: (any SoftwareUpdateDriver)?
    private var cancellables = Set<AnyCancellable>()

    /// Installed by `MeterBarMain` before anything touches `shared`. Stays `nil`
    /// in processes that cannot update themselves.
    static var driverFactory: SoftwareUpdateDriverFactory?

    init(
        bundle: Bundle = .main,
        defaults: UserDefaults = .standard,
        driverFactory: SoftwareUpdateDriverFactory? = SoftwareUpdateController.driverFactory
    ) {
        userDefaults = defaults
        channel = Self.loadChannel(from: defaults)

        guard let driverFactory,
              let publicKey = bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              Self.isUsableEDPublicKey(publicKey) else {
            configurationError = "Software updates are unavailable in this build."
            return
        }

        let driver = driverFactory { [weak self] in
            self.flatMap { Self.resolvedFeedURLString(for: $0.channel) }
        }
        self.driver = driver
        driver.automaticallyChecksForUpdatesPublisher
            .sink { [weak self] enabled in
                self?.automaticallyChecksForUpdates = enabled
            }
            .store(in: &cancellables)
        driver.canCheckForUpdatesPublisher
            .sink { [weak self] canCheck in
                self?.canCheckForUpdates = canCheck
            }
            .store(in: &cancellables)
        refreshState()
    }

    func setAutomaticallyChecksForUpdates(_ enabled: Bool) {
        guard let driver else { return }
        driver.automaticallyChecksForUpdates = enabled
        refreshState()
    }

    /// Switch release channel: persist it, then look for a build on the new
    /// channel immediately. The driver asks for the feed on each check, so the
    /// swapped feed takes effect right away.
    func setChannel(_ channel: UpdateChannel) {
        guard channel != self.channel else { return }
        self.channel = channel
        Self.persistChannel(channel, to: userDefaults)
        refreshState()
        if canCheckForUpdates {
            checkForUpdates()
        }
    }

    func checkForUpdates() {
        driver?.checkForUpdates()
        refreshState()
    }

    func refreshState() {
        automaticallyChecksForUpdates = driver?.automaticallyChecksForUpdates ?? false
        canCheckForUpdates = driver?.canCheckForUpdates ?? false
    }
}
