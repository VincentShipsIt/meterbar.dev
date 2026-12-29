import Foundation

/// What MeterBar can honestly say about a muse.ai plan.
///
/// The raw value is a stable, secret-free token persisted for the CLI's
/// `doctor`. The session cookie never leaves the Keychain.
public enum MuseAppAccountSupport: String, Codable, Sendable, Equatable {
    /// The site reports a weekly percentage.
    case readable
    /// The site says the plan has no weekly limit.
    case unlimited
    /// The site says it does not know the usage right now.
    case notReported

    public var isReadable: Bool { self == .readable }

    /// Authored copy; never provider text.
    public var message: String {
        switch self {
        case .readable:
            return "Muse weekly usage is readable."
        case .unlimited:
            return "Muse reports no weekly limit for this plan."
        case .notReported:
            return "Muse is not reporting usage for this account right now."
        }
    }
}
