import Foundation

/// Authored Antigravity sentences shared by the card, settings, and readiness.
///
/// These stay here, not inside `ServiceError`, because the error sanitizer
/// drops any message it did not already allow. The words are the product
/// contract for each support state.
public enum AntigravityCopy {
    /// First `agy` release with `-p` print mode and `--output-format json`.
    public static let minimumVersion = "1.1.11"

    public static let notInstalled =
        "Antigravity CLI (`agy`) was not found. Install it, then sign in."
    public static let notSignedIn = "Not signed in. Run `agy` and sign in."
    public static let outdated =
        "This `agy` version cannot print usage. Update it to \(minimumVersion) or later."
    public static let unreadable =
        "`agy` answered in a shape MeterBar could not read. Update MeterBar or `agy`."
    public static let noQuota = "Antigravity reported no quota windows for this account."
    public static let setupPrompt = "Install Antigravity CLI"

    /// Provider-supplied group names stay verbatim; these are the two titles
    /// MeterBar gives the second group's windows beside the Gemini bars.
    public static let claudeGPTSessionLabel = "Claude + GPT 5-hour"
    public static let claudeGPTWeeklyLabel = "Claude + GPT weekly"
}
