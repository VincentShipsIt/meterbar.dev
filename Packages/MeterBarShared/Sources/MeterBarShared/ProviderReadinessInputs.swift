import Foundation

// MARK: - Inputs

/// Outcome of probing Cursor's local SQLite state database. Modeled as an enum
/// because database and Keychain access
/// cannot be exercised purely — the impure inspector maps the real read onto
/// one of these cases and the evaluator turns it into checks.
public enum CursorDatabaseProbe: String, Codable, Sendable, Equatable {
    /// No `state.vscdb` found in any known location.
    case notFound
    /// Found, but the file could not be opened/read (permissions, a busy writer, or journal access).
    case unreadable
    /// Readable, but no `cursorAuth/accessToken` row — not signed in.
    case missingToken
    /// Readable, but the encrypted credential needs explicit Keychain access.
    case needsKeychainAccess
    /// Unsupported encrypted format, missing encryption key, or decryption failure.
    case encryptedCredentialUnavailable
    /// Readable, but the token is not a usable JWT.
    case invalidToken
    /// Readable, but the session JWT is past its own expiry. Cursor must sign in again.
    case expiredToken
    /// Readable and a usable session JWT was resolved.
    case tokenPresent
}

/// Fixture-able facts for the Claude Code readiness evaluation.
public struct ClaudeReadinessInput: Sendable {
    /// `claude` resolvable on PATH.
    public var isCLIInstalled: Bool
    /// Raw keychain blob for the "Claude Code-credentials" item (nil if absent).
    /// This is the *legacy OAuth fallback* path only — the standard `claude
    /// login` CLI session stores credentials the app cannot read, so a nil
    /// blob must not by itself mean "not signed in".
    public var credentialsJSON: Data?
    /// Usage metrics for Claude Code were successfully fetched recently.
    /// Fetches run through the `claude` CLI session, so a recent success is
    /// direct proof of a working sign-in even when no keychain blob is
    /// readable (the standard CLI-login flow).
    public var hasRecentUsageFetch: Bool
    /// Pre-sanitized last-refresh error (safe to display), nil on success.
    public var refreshError: String?
    public var now: Date

    public init(
        isCLIInstalled: Bool,
        credentialsJSON: Data? = nil,
        hasRecentUsageFetch: Bool = false,
        refreshError: String? = nil,
        now: Date = Date()
    ) {
        self.isCLIInstalled = isCLIInstalled
        self.credentialsJSON = credentialsJSON
        self.hasRecentUsageFetch = hasRecentUsageFetch
        self.refreshError = refreshError
        self.now = now
    }
}

/// Fixture-able facts for the Codex CLI readiness evaluation.
public struct CodexReadinessInput: Sendable {
    /// `codex` resolvable on PATH.
    public var isCLIInstalled: Bool
    /// `CODEX_HOME/auth.json` exists on disk (`CODEX_HOME` defaults to `~/.codex`).
    public var authFileExists: Bool
    /// The auth file could be read (exists and permissions allow it).
    public var authFileReadable: Bool
    /// Raw `CODEX_HOME/auth.json` bytes when readable, else nil.
    public var authJSON: Data?
    /// Pre-sanitized last-refresh error (safe to display), nil on success.
    public var refreshError: String?
    public var now: Date

    public init(
        isCLIInstalled: Bool,
        authFileExists: Bool,
        authFileReadable: Bool,
        authJSON: Data? = nil,
        refreshError: String? = nil,
        now: Date = Date()
    ) {
        self.isCLIInstalled = isCLIInstalled
        self.authFileExists = authFileExists
        self.authFileReadable = authFileReadable
        self.authJSON = authJSON
        self.refreshError = refreshError
        self.now = now
    }
}

/// Fixture-able facts for the Cursor readiness evaluation.
public struct CursorReadinessInput: Sendable {
    /// Cursor is installed (its app bundle and/or state database are present).
    public var isInstalled: Bool
    /// Outcome of probing the Cursor state database for the session token.
    public var database: CursorDatabaseProbe
    /// Pre-sanitized last-refresh error (safe to display), nil on success.
    public var refreshError: String?
    /// False in the `meterbar` command. macOS grants Keychain access per program,
    /// so there a refusal says nothing about the app that reads the usage.
    public var isAppProcess: Bool
    public var now: Date

    public init(
        isInstalled: Bool,
        database: CursorDatabaseProbe,
        refreshError: String? = nil,
        isAppProcess: Bool = true,
        now: Date = Date()
    ) {
        self.isInstalled = isInstalled
        self.database = database
        self.refreshError = refreshError
        self.isAppProcess = isAppProcess
        self.now = now
    }
}

/// Fixture-able facts for the API-key-backed OpenRouter provider.
public struct OpenRouterReadinessInput: Sendable {
    public var hasAPIKey: Bool
    public var refreshError: String?

    public init(hasAPIKey: Bool, refreshError: String? = nil) {
        self.hasAPIKey = hasAPIKey
        self.refreshError = refreshError
    }
}

/// What MeterBar found at the official Kimi Code OAuth artifact
/// (`~/.kimi-code/credentials/kimi-code.json`). The probe reports the outcome
/// only — never a token, a path, or any part of the file.
public enum KimiCodeCredentialProbe: String, Codable, Sendable, Equatable {
    /// No credential file, or none in the default managed slot.
    case notFound
    /// A credential with an unexpired access token.
    case ready
    /// The access token has expired. Kimi Code owns refresh, so this needs a
    /// `/login` from the user rather than anything MeterBar can do.
    case expired
    /// The file exists but is not a credential MeterBar can read.
    case unreadable
}

/// What MeterBar found for the Muse CLI sign-in. The probe reports the
/// outcome only — never a token, a path, an email, or a Keychain secret.
public enum MuseCodeCredentialProbe: String, Codable, Sendable, Equatable {
    case disabled
    case notSignedIn
    case ready
    case rejectedToken
    case needsConnect
    case needsKeychainAccess
    case noSubscription
    case unreadable
}

/// Fixture-able facts for the Muse Code provider. Quota text stays on the
/// card; this input is only the sign-in outcome plus the last refresh error.
public struct MuseCodeReadinessInput: Sendable {
    public var probe: MuseCodeCredentialProbe
    public var refreshError: String?

    public init(probe: MuseCodeCredentialProbe, refreshError: String? = nil) {
        self.probe = probe
        self.refreshError = refreshError
    }
}

/// What MeterBar found for the Antigravity CLI. The probe reports the outcome
/// only — never a path, an account, or any `agy` output.
public enum AntigravityCLIProbe: String, Codable, Sendable, Equatable {
    case disabled
    /// No `agy` executable on `PATH` or in a known install directory.
    case notInstalled
    /// `agy` is installed. Whether it is signed in is learned by running it.
    case installed
}

/// Fixture-able facts for the Antigravity provider: whether `agy` exists, the
/// last refresh error (which carries any sign-in or version failure), and
/// whether a refresh has ever produced usage. Installation alone proves
/// nothing about sign-in, so only a real reading turns the checks green.
public struct AntigravityReadinessInput: Sendable {
    public var probe: AntigravityCLIProbe
    public var refreshError: String?
    public var hasUsage: Bool

    public init(probe: AntigravityCLIProbe, refreshError: String? = nil, hasUsage: Bool = false) {
        self.probe = probe
        self.refreshError = refreshError
        self.hasUsage = hasUsage
    }
}

/// Fixture-able facts for the Kimi Code provider, which reads either the
/// official OAuth artifact or a user-supplied API key from the Keychain.
public struct KimiCodeReadinessInput: Sendable {
    public var credential: KimiCodeCredentialProbe
    public var hasAPIKey: Bool
    public var refreshError: String?

    public init(credential: KimiCodeCredentialProbe, hasAPIKey: Bool, refreshError: String? = nil) {
        self.credential = credential
        self.hasAPIKey = hasAPIKey
        self.refreshError = refreshError
    }
}

/// Fixture-able facts for the GLM Coding Plan provider (API key only).
public struct ZaiCodingPlanReadinessInput: Sendable {
    public var hasAPIKey: Bool
    public var region: ZaiCodingPlanRegion
    public var refreshError: String?

    public init(hasAPIKey: Bool, region: ZaiCodingPlanRegion = .default, refreshError: String? = nil) {
        self.hasAPIKey = hasAPIKey
        self.region = region
        self.refreshError = refreshError
    }
}

/// Fixture-able facts for the Claude Console credit provider (session cookie).
public struct ClaudePlatformReadinessInput: Sendable {
    public var hasSessionKey: Bool
    /// The last classification the app persisted, or `nil` before the first refresh.
    public var support: ClaudePlatformAccountSupport?
    public var refreshError: String?

    public init(
        hasSessionKey: Bool,
        support: ClaudePlatformAccountSupport? = nil,
        refreshError: String? = nil
    ) {
        self.hasSessionKey = hasSessionKey
        self.support = support
        self.refreshError = refreshError
    }
}

/// Fixture-able facts for the Muse app provider (pasted muse.ai session).
public struct MuseAppReadinessInput: Sendable {
    public var hasCookie: Bool
    /// muse.ai refused the stored session on the last refresh.
    public var isRejected: Bool
    /// The last classification the app persisted, or `nil` before the first refresh.
    public var support: MuseAppAccountSupport?
    public var refreshError: String?

    public init(
        hasCookie: Bool,
        isRejected: Bool = false,
        support: MuseAppAccountSupport? = nil,
        refreshError: String? = nil
    ) {
        self.hasCookie = hasCookie
        self.isRejected = isRejected
        self.support = support
        self.refreshError = refreshError
    }
}

/// Fixture-able facts for the GitHub Copilot billing provider (fine-grained token).
public struct GitHubCopilotReadinessInput: Sendable {
    public var hasToken: Bool
    public var hasUsername: Bool
    public var scope: GitHubCopilotBillingScope
    public var hasOrganization: Bool
    /// The last classification the app persisted, or `nil` before the first refresh.
    public var support: GitHubCopilotAccountSupport?
    public var refreshError: String?

    public init(
        hasToken: Bool,
        hasUsername: Bool,
        scope: GitHubCopilotBillingScope = .personal,
        hasOrganization: Bool = false,
        support: GitHubCopilotAccountSupport? = nil,
        refreshError: String? = nil
    ) {
        self.hasToken = hasToken
        self.hasUsername = hasUsername
        self.scope = scope
        self.hasOrganization = hasOrganization
        self.support = support
        self.refreshError = refreshError
    }
}

/// Fixture-able facts for the Grok Build CLI-backed provider. The inspector
/// checks only file existence/readability; credential contents stay private to
/// the official CLI process.
public struct GrokReadinessInput: Sendable {
    public var isCLIInstalled: Bool
    /// Names a `grok` link whose target is gone, when that is why the CLI does
    /// not resolve. Shown in a shareable report, so it holds no private path.
    public var brokenCLILink: String?
    public var authFileExists: Bool
    public var authFileReadable: Bool
    public var refreshError: String?

    public init(
        isCLIInstalled: Bool,
        brokenCLILink: String? = nil,
        authFileExists: Bool,
        authFileReadable: Bool,
        refreshError: String? = nil
    ) {
        self.isCLIInstalled = isCLIInstalled
        self.brokenCLILink = brokenCLILink
        self.authFileExists = authFileExists
        self.authFileReadable = authFileReadable
        self.refreshError = refreshError
    }
}
