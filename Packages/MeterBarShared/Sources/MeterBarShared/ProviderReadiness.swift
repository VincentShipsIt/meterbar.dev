import Foundation

// Pure, testable provider-readiness check logic shared by the app and the CLI.
//
// This is the single core behind three surfaces: the `meterbar doctor` CLI
// subcommand, the app's Diagnostics view, and the first-run/empty-state
// checklist. Lives in `MeterBarShared` — mirroring how the wire-format metrics
// types were unified — so `MeterBarCLI` and `MeterBar` genuinely share it
// instead of each re-deriving the checks.
//
// The evaluators are pure functions of fixture-able inputs: the impure
// gathering (PATH scan, keychain, `CODEX_HOME/auth.json`, Cursor SQLite) is done
// by `ProviderReadinessInspector` in the app target. Every string produced here
// is safe to paste into a public GitHub issue — no token, account id, or raw
// file/response body is ever emitted.

// MARK: - Result types

/// Severity of a single readiness check.
public enum ReadinessLevel: String, Codable, Sendable, CaseIterable {
    case pass
    case warn
    case fail

    /// Ordering used to roll individual checks up into an overall status.
    public var severity: Int {
        switch self {
        case .pass: return 0
        case .warn: return 1
        case .fail: return 2
        }
    }
}

/// Stable identifiers for the ordered checks every provider reports, so surfaces
/// can look up a specific check without stringly-typed drift.
public enum ReadinessCheckID {
    public static let installed = "installed"
    public static let auth = "auth"
    public static let data = "data"
    public static let refresh = "refresh"
    public static let parseHealth = "parse-health"
}

/// One evaluated check: a pass/warn/fail plus a redacted, plain-language detail
/// and an optional recovery action the user can act on.
public struct ReadinessCheck: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let level: ReadinessLevel
    public let detail: String
    public let recovery: String?

    public init(id: String, title: String, level: ReadinessLevel, detail: String, recovery: String? = nil) {
        self.id = id
        self.title = title
        self.level = level
        self.detail = detail
        self.recovery = recovery
    }
}

/// Identifies a readiness report as provider-wide or account-scoped.
///
/// Account identity is MeterBar's local profile id plus the user-facing display
/// name — never a filesystem path, credential, or provider-side account id.
/// Cursor (under xAI) and OpenRouter stay provider-wide (`accountID == nil`).
public struct ReadinessIdentity: Codable, Sendable, Equatable, Hashable {
    public let provider: ServiceType
    public let accountID: UUID?
    public let accountName: String?

    public init(provider: ServiceType, accountID: UUID? = nil, accountName: String? = nil) {
        self.provider = provider
        self.accountID = accountID
        self.accountName = accountName
    }

    public static func provider(_ provider: ServiceType) -> Self {
        Self(provider: provider)
    }

    public static func account(_ provider: ServiceType, id: UUID, name: String) -> Self {
        Self(provider: provider, accountID: id, accountName: name)
    }

    public var isAccountScoped: Bool { accountID != nil }

    /// The Cursor sign-in xAI reads beside Grok's profiles. It is provider-wide
    /// (no account id) but named, so it stays distinct from the Grok aggregate.
    public static let cursorSubscription = Self(provider: .xai, accountID: nil, accountName: "Cursor")

    /// Header used by Diagnostics, the setup checklist, and `meterbar doctor`.
    public var displayTitle: String {
        if let accountName {
            let trimmed = accountName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return "\(provider.displayName) · \(trimmed)"
            }
        }
        return provider.displayName
    }

    enum CodingKeys: String, CodingKey {
        case provider
        case accountId
        case accountName
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        provider = try container.decode(ServiceType.self, forKey: .provider)
        accountID = try container.decodeIfPresent(UUID.self, forKey: .accountId)
        accountName = try container.decodeIfPresent(String.self, forKey: .accountName)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(provider, forKey: .provider)
        try container.encodeIfPresent(accountID, forKey: .accountId)
        try container.encodeIfPresent(accountName, forKey: .accountName)
    }
}

/// Flattened, paste-safe JSON for `meterbar doctor --json`. Account fields are
/// omitted on provider-wide reports so Cursor/OpenRouter stay path-free.
public struct ProviderReadinessExport: Encodable, Sendable, Equatable {
    public let provider: String
    public let accountId: String?
    public let accountName: String?
    public let overall: String
    public let healthy: Bool
    public let checks: [ReadinessCheck]

    public init(_ report: ProviderReadiness) {
        provider = report.provider.rawValue
        accountId = report.identity.accountID?.uuidString
        accountName = report.identity.accountName
        overall = report.overall.rawValue
        healthy = report.isHealthy
        checks = report.checks
    }

    enum CodingKeys: String, CodingKey {
        case provider
        case accountId
        case accountName
        case overall
        case healthy
        case checks
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(provider, forKey: .provider)
        try container.encodeIfPresent(accountId, forKey: .accountId)
        try container.encodeIfPresent(accountName, forKey: .accountName)
        try container.encode(overall, forKey: .overall)
        try container.encode(healthy, forKey: .healthy)
        try container.encode(checks, forKey: .checks)
    }
}

/// The full readiness report for one provider or one account: an ordered list of
/// checks (installed → auth → data → refresh) plus a rolled-up overall status.
public struct ProviderReadiness: Codable, Sendable, Equatable, Identifiable {
    public let identity: ReadinessIdentity
    public let checks: [ReadinessCheck]

    public var provider: ServiceType { identity.provider }

    public init(provider: ServiceType, checks: [ReadinessCheck]) {
        self.init(identity: .provider(provider), checks: checks)
    }

    public init(identity: ReadinessIdentity, checks: [ReadinessCheck]) {
        self.identity = identity
        self.checks = checks
    }

    public var id: String {
        if let accountID = identity.accountID {
            return "\(identity.provider.rawValue):\(accountID.uuidString)"
        }
        if let accountName = identity.accountName {
            return "\(identity.provider.rawValue):\(accountName)"
        }
        return identity.provider.rawValue
    }

    public func withIdentity(_ identity: ReadinessIdentity) -> ProviderReadiness {
        ProviderReadiness(identity: identity, checks: checks)
    }

    /// The worst level across all checks (fail > warn > pass).
    public var overall: ReadinessLevel {
        checks.map(\.level).max(by: { $0.severity < $1.severity }) ?? .pass
    }

    public var isHealthy: Bool { overall == .pass }

    /// True only when a genuine SETUP check (installed, auth, or data) is at
    /// `.fail`. Excludes `refresh` and `parseHealth` — a working provider whose
    /// only issue is a format-health warning must not keep the "Finish setup"
    /// checklist pinned open.
    public var needsSetup: Bool {
        let setupIDs = [ReadinessCheckID.installed, ReadinessCheckID.auth, ReadinessCheckID.data]
        return checks.contains { setupIDs.contains($0.id) && $0.level == .fail }
    }

    public func check(_ id: String) -> ReadinessCheck? {
        checks.first { $0.id == id }
    }

    enum CodingKeys: String, CodingKey {
        case provider
        case identity
        case checks
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        checks = try container.decode([ReadinessCheck].self, forKey: .checks)
        if let identity = try container.decodeIfPresent(ReadinessIdentity.self, forKey: .identity) {
            self.identity = identity
        } else {
            let provider = try container.decode(ServiceType.self, forKey: .provider)
            identity = .provider(provider)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(provider, forKey: .provider)
        try container.encode(identity, forKey: .identity)
        try container.encode(checks, forKey: .checks)
    }

    /// Rolls independently evaluated account reports into one provider-wide
    /// summary. Mixed pass/fail on the same check stays visible instead of
    /// collapsing to the last account that finished.
    public static func aggregate(
        provider: ServiceType,
        accountReports: [ProviderReadiness],
        parseHealth: ReadinessCheck
    ) -> ProviderReadiness {
        let checkIDs = [
            ReadinessCheckID.installed,
            ReadinessCheckID.auth,
            ReadinessCheckID.data,
            ReadinessCheckID.refresh,
        ]
        let rolled = checkIDs.compactMap { id -> ReadinessCheck? in
            rollup(id: id, from: accountReports)
        }
        return ProviderReadiness(
            identity: .provider(provider),
            checks: rolled + [parseHealth]
        )
    }

    /// Provider-level parse-health: a format success on one account must not
    /// hide a failure on another, and a single healthy sibling must not make
    /// the provider look fully broken.
    public static func aggregatedParseHealth(_ accountChecks: [ReadinessCheck]) -> ReadinessCheck {
        let title = "Usage data"
        let threshold = "Data is considered stale after 2 hours."
        guard !accountChecks.isEmpty else {
            return ReadinessCheck(
                id: ReadinessCheckID.parseHealth,
                title: title,
                level: .warn,
                detail: "No refresh outcome has been recorded yet. \(threshold)"
            )
        }

        let hasPass = accountChecks.contains { $0.level == .pass }
        let hasFail = accountChecks.contains { $0.level == .fail }
        let hasWarn = accountChecks.contains { $0.level == .warn }

        if hasPass && hasFail {
            return ReadinessCheck(
                id: ReadinessCheckID.parseHealth,
                title: title,
                level: .warn,
                detail: "Some accounts refreshed successfully; others failed. \(threshold)",
                recovery: "Refresh the failing account and review its Usage data check."
            )
        }
        if hasFail {
            let worst = accountChecks.first { $0.level == .fail }
            return ReadinessCheck(
                id: ReadinessCheckID.parseHealth,
                title: title,
                level: .fail,
                detail: worst?.detail ?? "MeterBar couldn't read the latest usage. \(threshold)",
                recovery: worst?.recovery
            )
        }
        if hasWarn {
            return ReadinessCheck(
                id: ReadinessCheckID.parseHealth,
                title: title,
                level: .warn,
                detail: "Usage data is older than the 2-hour freshness window on at least one account.",
                recovery: "Refresh the provider and review any new error."
            )
        }
        return ReadinessCheck(
            id: ReadinessCheckID.parseHealth,
            title: title,
            level: .pass,
            detail: "Showing usage from a recent successful refresh. \(threshold)"
        )
    }

    /// Setup checklist prefers account-scoped failures so a broken profile is
    /// named once instead of repeating the provider aggregate.
    public static func setupChecklistReports(from reports: [ProviderReadiness]) -> [ProviderReadiness] {
        let needing = reports.filter(\.needsSetup)
        let accountScoped = needing.filter(\.identity.isAccountScoped)
        guard !accountScoped.isEmpty else { return needing }
        let accountProviders = Set(accountScoped.map(\.provider))
        return needing.filter { report in
            report.identity.isAccountScoped
                || report.identity == .cursorSubscription
                || !accountProviders.contains(report.provider)
        }
    }

    private static func rollup(id: String, from reports: [ProviderReadiness]) -> ReadinessCheck? {
        let matching = reports.compactMap { $0.check(id) }
        guard let representative = matching.max(by: { $0.level.severity < $1.level.severity }) else {
            return nil
        }
        let passCount = matching.filter { $0.level == .pass }.count
        let failCount = matching.filter { $0.level == .fail }.count
        let total = matching.count
        let detail: String
        if failCount > 0, passCount > 0 {
            detail = mixedDetail(id: id, failing: failCount, total: total)
        } else {
            detail = representative.detail
        }
        return ReadinessCheck(
            id: id,
            title: representative.title,
            level: representative.level,
            detail: detail,
            recovery: representative.recovery
        )
    }

    private static func mixedDetail(id: String, failing: Int, total: Int) -> String {
        switch id {
        case ReadinessCheckID.auth:
            return "\(failing) of \(total) accounts are not signed in."
        case ReadinessCheckID.data:
            return "\(failing) of \(total) accounts cannot read usage."
        case ReadinessCheckID.refresh:
            return "\(failing) of \(total) accounts failed their last refresh."
        case ReadinessCheckID.installed:
            return "\(failing) of \(total) accounts reported an install problem."
        default:
            return "\(failing) of \(total) accounts need attention."
        }
    }
}

/// Rolled-up provider counts shared by dashboard diagnostics and tests.
public struct ProviderReadinessSummary: Sendable, Equatable {
    public let ready: Int
    public let warning: Int
    public let attention: Int

    public init(reports: [ProviderReadiness]) {
        ready = reports.filter { $0.overall == .pass }.count
        warning = reports.filter { $0.overall == .warn }.count
        attention = reports.filter { $0.overall == .fail }.count
    }

    public var displayText: String {
        "\(ready) ready · \(warning) \(warning == 1 ? "warning" : "warnings") · " +
            "\(attention) \(attention == 1 ? "needs attention" : "need attention")"
    }
}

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
    public var now: Date

    public init(
        isInstalled: Bool,
        database: CursorDatabaseProbe,
        refreshError: String? = nil,
        now: Date = Date()
    ) {
        self.isInstalled = isInstalled
        self.database = database
        self.refreshError = refreshError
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

/// Fixture-able facts for the Z.ai GLM Coding Plan provider (API key only).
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
    public var authFileExists: Bool
    public var authFileReadable: Bool
    public var refreshError: String?

    public init(
        isCLIInstalled: Bool,
        authFileExists: Bool,
        authFileReadable: Bool,
        refreshError: String? = nil
    ) {
        self.isCLIInstalled = isCLIInstalled
        self.authFileExists = authFileExists
        self.authFileReadable = authFileReadable
        self.refreshError = refreshError
    }
}

// MARK: - Evaluator

public enum ProviderReadinessEvaluator {
    // MARK: Claude Code

    public static func claudeCode(_ input: ClaudeReadinessInput) -> ProviderReadiness {
        let installed = ReadinessCheck(
            id: ReadinessCheckID.installed,
            title: "CLI installed",
            level: input.isCLIInstalled ? .pass : .fail,
            detail: input.isCLIInstalled
                ? "Claude Code CLI found on PATH."
                : "Claude Code CLI not found on PATH.",
            recovery: input.isCLIInstalled ? nil : "Install Claude Code, then run `claude login`."
        )

        let auth = claudeAuthCheck(input)

        let dataReady = input.isCLIInstalled && auth.level == .pass
        let data = ReadinessCheck(
            id: ReadinessCheckID.data,
            title: "Usage readable",
            level: dataReady ? .pass : .warn,
            detail: dataReady
                ? "Usage is readable via the Claude CLI."
                : "Usage becomes readable once the CLI is installed and signed in."
        )

        return ProviderReadiness(
            provider: .claudeCode,
            checks: [installed, auth, data, refreshCheck(input.refreshError)]
        )
    }

    private static func claudeAuthCheck(_ input: ClaudeReadinessInput) -> ReadinessCheck {
        let loginRecovery = "Run `claude login`."

        // Direct proof beats credential inspection: usage fetches run through
        // the `claude` CLI session, so a recent success means the sign-in
        // works — regardless of whether the legacy keychain blob is readable
        // (it usually isn't for the standard CLI-login flow).
        if input.hasRecentUsageFetch {
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: "Signed in",
                level: .pass,
                detail: "Signed in — usage was recently read through the Claude CLI session."
            )
        }

        if let data = input.credentialsJSON,
           let credentials = try? JSONDecoder().decode(ClaudeCredentialsFixture.self, from: data) {
            guard let accessToken = credentials.claudeAiOauth.accessToken?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !accessToken.isEmpty else {
                return ReadinessCheck(
                    id: ReadinessCheckID.auth,
                    title: "Signed in",
                    level: .fail,
                    detail: "Claude Code credentials do not contain a usable access token.",
                    recovery: loginRecovery
                )
            }

            if let expiresAt = credentials.claudeAiOauth.expiresAt,
               OAuthTokenExpiry.isExpired(unixTimestamp: expiresAt, now: input.now) {
                return ReadinessCheck(
                    id: ReadinessCheckID.auth,
                    title: "Signed in",
                    level: .fail,
                    detail: "Claude Code session has expired.",
                    recovery: loginRecovery
                )
            }

            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: "Signed in",
                level: .pass,
                detail: "Signed in to Claude Code."
            )
        }

        // No working fetch and no readable credentials. If the CLI is
        // installed this is inconclusive rather than a proven logout — the
        // CLI-login session isn't inspectable from here — so warn instead of
        // reporting a hard failure for a setup that may be perfectly healthy.
        if input.isCLIInstalled {
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: "Signed in",
                level: .warn,
                detail: "Sign-in not verified yet — no recent usage fetch and no readable credentials.",
                recovery: "Open MeterBar to trigger a refresh, or run `claude login` if usage stays empty."
            )
        }

        return ReadinessCheck(
            id: ReadinessCheckID.auth,
            title: "Signed in",
            level: .fail,
            detail: "Not signed in — no Claude Code credentials found.",
            recovery: loginRecovery
        )
    }

    // MARK: Codex CLI

    public static func codexCli(_ input: CodexReadinessInput) -> ProviderReadiness {
        // The app reads CODEX_HOME/auth.json directly and never execs `codex`, so a
        // missing binary is a soft warning rather than a hard failure.
        let installed = ReadinessCheck(
            id: ReadinessCheckID.installed,
            title: "CLI installed",
            level: input.isCLIInstalled ? .pass : .warn,
            detail: input.isCLIInstalled
                ? "Codex CLI found on PATH."
                : "Codex CLI not found on PATH (usage is still read from CODEX_HOME/auth.json).",
            recovery: input.isCLIInstalled
                ? nil
                : "Install the Codex CLI (`npm i -g @openai/codex`) to use `codex login`."
        )

        let auth = codexAuthCheck(input)

        let dataReady = input.authFileReadable && auth.level == .pass
        let data = ReadinessCheck(
            id: ReadinessCheckID.data,
            title: "Usage readable",
            level: dataReady ? .pass : .warn,
            detail: dataReady
                ? "Subscription usage is readable from CODEX_HOME/auth.json."
                : "Subscription usage requires a readable Codex OAuth login."
        )

        return ProviderReadiness(
            provider: .codexCli,
            checks: [installed, auth, data, refreshCheck(input.refreshError)]
        )
    }

    private static func codexAuthCheck(_ input: CodexReadinessInput) -> ReadinessCheck {
        let loginRecovery = "Run `codex login`."
        let title = "Signed in"

        guard input.authFileExists else {
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .fail,
                detail: "Not signed in — no CODEX_HOME/auth.json found.",
                recovery: loginRecovery
            )
        }

        guard input.authFileReadable, let data = input.authJSON else {
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .fail,
                detail: "CODEX_HOME/auth.json exists but could not be read.",
                recovery: "Check the permissions on CODEX_HOME/auth.json, then run `codex login`."
            )
        }

        guard let auth = try? JSONDecoder().decode(CodexAuthFixture.self, from: data) else {
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .fail,
                detail: "CODEX_HOME/auth.json could not be parsed.",
                recovery: loginRecovery
            )
        }

        guard let token = auth.tokens?.accessToken, !token.isEmpty else {
            if let apiKey = auth.openaiApiKey, !apiKey.isEmpty {
                return ReadinessCheck(
                    id: ReadinessCheckID.auth,
                    title: title,
                    level: .fail,
                    detail: "An OpenAI API key is present, but subscription quota requires a Codex OAuth login.",
                    recovery: loginRecovery
                )
            }
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .fail,
                detail: "Not signed in — no OAuth token in CODEX_HOME/auth.json.",
                recovery: loginRecovery
            )
        }

        if OAuthTokenExpiry.isExpired(jwt: token, now: input.now) {
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .fail,
                detail: "Codex access token has expired.",
                recovery: loginRecovery
            )
        }

        return ReadinessCheck(
            id: ReadinessCheckID.auth,
            title: title,
            level: .pass,
            detail: "Signed in to Codex."
        )
    }

    // MARK: Cursor

    public static func cursor(_ input: CursorReadinessInput) -> ProviderReadiness {
        let installed = ReadinessCheck(
            id: ReadinessCheckID.installed,
            title: "Installed",
            level: input.isInstalled ? .pass : .fail,
            detail: input.isInstalled
                ? "Cursor is installed."
                : "Cursor was not found on this Mac.",
            recovery: input.isInstalled ? nil : "Install Cursor and sign in."
        )

        let auth = cursorAuthCheck(input.database)

        let dataReadable = input.database != .notFound && input.database != .unreadable
        let data = ReadinessCheck(
            id: ReadinessCheckID.data,
            title: "Data readable",
            level: dataReadable ? .pass : .fail,
            detail: dataReadable
                ? "Cursor's local database is readable."
                : "Cursor's local database could not be read."
        )

        // Cursor's report is provider-wide and sits beside Grok's account-scoped
        // ones under xAI; the name keeps the two apart in titles and ids.
        return ProviderReadiness(
            identity: .cursorSubscription,
            checks: [installed, auth, data, refreshCheck(input.refreshError)]
        )
    }

    private static func cursorAuthCheck(_ probe: CursorDatabaseProbe) -> ReadinessCheck {
        let title = "Signed in"
        switch probe {
        case .tokenPresent:
            return ReadinessCheck(id: ReadinessCheckID.auth, title: title, level: .pass, detail: "Signed in to Cursor.")
        case .missingToken:
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .fail,
                detail: "Not signed in to Cursor.",
                recovery: "Open Cursor and sign in."
            )
        case .notFound:
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .fail,
                detail: "Cursor's local database was not found.",
                recovery: "Open Cursor and sign in."
            )
        case .unreadable:
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .fail,
                detail: "Cursor's local database could not be read.",
                recovery: "Check access to Cursor's local database, then rescan. "
                    + "If the problem persists, restart Cursor."
            )
        case .needsKeychainAccess:
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .fail,
                detail: "Cursor's encrypted sign-in needs Keychain access.",
                recovery: "Open xAI settings and choose Connect Cursor to allow access. "
                    + "Background refresh never prompts."
            )
        case .encryptedCredentialUnavailable:
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .fail,
                detail: "Cursor's encrypted sign-in could not be decrypted.",
                recovery: "Open Cursor and sign in again, then choose Connect Cursor in xAI settings."
            )
        case .invalidToken:
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .fail,
                detail: "Cursor's stored sign-in is invalid.",
                recovery: "Open Cursor and sign in again."
            )
        }
    }

    // MARK: OpenRouter

    public static func openRouter(_ input: OpenRouterReadinessInput) -> ProviderReadiness {
        let installed = ReadinessCheck(
            id: ReadinessCheckID.installed,
            title: "App required",
            level: .pass,
            detail: "No local OpenRouter app or CLI is required."
        )
        let auth = ReadinessCheck(
            id: ReadinessCheckID.auth,
            title: "API key",
            level: input.hasAPIKey ? .pass : .fail,
            detail: input.hasAPIKey ? "OpenRouter API key is configured." : "OpenRouter API key is missing.",
            recovery: input.hasAPIKey ? nil : "Add an API key in MeterBar Settings."
        )
        let data = ReadinessCheck(
            id: ReadinessCheckID.data,
            title: "Usage readable",
            level: input.hasAPIKey ? .pass : .warn,
            detail: input.hasAPIKey
                ? "Credits and per-key limits can be fetched from OpenRouter."
                : "Usage becomes readable after an API key is configured."
        )
        return ProviderReadiness(
            provider: .openRouter,
            checks: [installed, auth, data, refreshCheck(input.refreshError)]
        )
    }

    // MARK: GitHub Copilot

    public static func githubCopilot(_ input: GitHubCopilotReadinessInput) -> ProviderReadiness {
        let installed = ReadinessCheck(
            id: ReadinessCheckID.installed,
            title: "App required",
            level: .pass,
            detail: "No local Copilot app or CLI is read; only GitHub's documented billing API is used."
        )

        let configured = input.hasToken && input.hasUsername
            && (input.scope == .personal || input.hasOrganization)
        let auth: ReadinessCheck
        if configured {
            auth = ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: "Token and account",
                level: .pass,
                detail: "A fine-grained token and the billing account are configured (\(input.scope.displayName))."
            )
        } else {
            let missing = [
                input.hasToken ? nil : "token",
                input.hasUsername ? nil : "GitHub username",
                input.scope == .organization && !input.hasOrganization ? "organization" : nil
            ].compactMap { $0 }.joined(separator: ", ")
            auth = ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: "Token and account",
                level: .fail,
                detail: "Missing: \(missing).",
                recovery: "Add a fine-grained token with the Plan (user) read permission and your GitHub "
                    + "username in MeterBar Settings."
            )
        }

        let data: ReadinessCheck
        switch (configured, input.support) {
        case (false, _):
            data = ReadinessCheck(
                id: ReadinessCheckID.data,
                title: "Usage readable",
                level: .warn,
                detail: "Usage becomes readable once a token and account are configured."
            )
        case (true, nil):
            data = ReadinessCheck(
                id: ReadinessCheckID.data,
                title: "Usage readable",
                level: .warn,
                detail: "The account has not been checked yet.",
                recovery: "Run `meterbar refresh`, or refresh in the app."
            )
        case let (true, support?) where support.isQuota:
            data = ReadinessCheck(
                id: ReadinessCheckID.data,
                title: "Usage readable",
                level: .pass,
                detail: support.message
            )
        case let (true, support?):
            data = ReadinessCheck(
                id: ReadinessCheckID.data,
                title: "Usage readable",
                level: .warn,
                detail: support.message,
                recovery: "MeterBar does not guess an allowance for this account shape."
            )
        }
        return ProviderReadiness(
            provider: .githubCopilot,
            checks: [installed, auth, data, refreshCheck(input.refreshError)]
        )
    }

    // MARK: Claude Platform

    public static func claudePlatform(_ input: ClaudePlatformReadinessInput) -> ProviderReadiness {
        let installed = ReadinessCheck(
            id: ReadinessCheckID.installed,
            title: "App required",
            level: .pass,
            detail: "No local app or CLI is read; only the Claude Console billing endpoints are used."
        )
        let auth = ReadinessCheck(
            id: ReadinessCheckID.auth,
            title: "Console session",
            level: input.hasSessionKey ? .pass : .fail,
            detail: input.hasSessionKey
                ? "A platform.claude.com session cookie is configured."
                : "The platform.claude.com session cookie is missing.",
            recovery: input.hasSessionKey
                ? nil
                : "Paste the Cookie header from a signed-in platform.claude.com request in MeterBar Settings."
        )
        let data: ReadinessCheck
        switch (input.hasSessionKey, input.support) {
        case (false, _):
            data = ReadinessCheck(
                id: ReadinessCheckID.data,
                title: "Credit readable",
                level: .warn,
                detail: "API credit becomes readable once a Console session is configured."
            )
        case (true, nil):
            data = ReadinessCheck(
                id: ReadinessCheckID.data,
                title: "Credit readable",
                level: .warn,
                detail: "The account has not been checked yet.",
                recovery: "Run `meterbar refresh`, or refresh in the app."
            )
        case let (true, support?) where support.isReadable:
            data = ReadinessCheck(
                id: ReadinessCheckID.data,
                title: "Credit readable",
                level: .pass,
                detail: support.message
            )
        case let (true, support?):
            data = ReadinessCheck(
                id: ReadinessCheckID.data,
                title: "Credit readable",
                level: .warn,
                detail: support.message,
                recovery: "MeterBar does not guess a balance for this account shape."
            )
        }
        return ProviderReadiness(
            provider: .claudePlatform,
            checks: [installed, auth, data, refreshCheck(input.refreshError)]
        )
    }

    // MARK: Z.ai Coding Plan

    public static func zaiCodingPlan(_ input: ZaiCodingPlanReadinessInput) -> ProviderReadiness {
        let installed = ReadinessCheck(
            id: ReadinessCheckID.installed,
            title: "App required",
            level: .pass,
            detail: "No local Z.ai app or CLI is required."
        )
        let auth = ReadinessCheck(
            id: ReadinessCheckID.auth,
            title: "API key",
            level: input.hasAPIKey ? .pass : .fail,
            detail: input.hasAPIKey ? "Coding Plan API key is configured." : "Coding Plan API key is missing.",
            recovery: input.hasAPIKey ? nil : "Add your GLM Coding Plan API key in MeterBar Settings."
        )
        let data = ReadinessCheck(
            id: ReadinessCheckID.data,
            title: "Usage readable",
            level: input.hasAPIKey ? .pass : .warn,
            detail: input.hasAPIKey
                ? "Quota windows can be fetched from \(input.region.host)."
                : "Usage becomes readable after a Coding Plan API key is configured."
        )
        return ProviderReadiness(
            provider: .zaiCodingPlan,
            checks: [installed, auth, data, refreshCheck(input.refreshError)]
        )
    }

    // MARK: Kimi Code

    public static func kimiCode(_ input: KimiCodeReadinessInput) -> ProviderReadiness {
        let oauthUsable = input.credential == .ready
        let usable = oauthUsable || input.hasAPIKey

        let installed = ReadinessCheck(
            id: ReadinessCheckID.installed,
            title: "Sign-in source",
            level: input.credential == .notFound && !input.hasAPIKey ? .fail : .pass,
            detail: kimiSourceDetail(input),
            recovery: input.credential == .notFound && !input.hasAPIKey
                ? "Sign in with Kimi Code (`/login`), or add an API key in MeterBar Settings."
                : nil
        )

        let auth: ReadinessCheck
        if usable {
            auth = ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: "Credentials",
                level: .pass,
                detail: oauthUsable
                    ? "Kimi Code sign-in is readable."
                    : "Kimi Code API key is configured."
            )
        } else {
            switch input.credential {
            case .expired:
                auth = ReadinessCheck(
                    id: ReadinessCheckID.auth,
                    title: "Credentials",
                    level: .fail,
                    detail: "The Kimi Code sign-in has expired.",
                    recovery: "Open Kimi Code and run `/login`, or add an API key in MeterBar Settings."
                )
            case .unreadable:
                auth = ReadinessCheck(
                    id: ReadinessCheckID.auth,
                    title: "Credentials",
                    level: .fail,
                    detail: "The Kimi Code credential file could not be read.",
                    recovery: "Run `/login` in Kimi Code to write a fresh credential."
                )
            case .notFound, .ready:
                auth = ReadinessCheck(
                    id: ReadinessCheckID.auth,
                    title: "Credentials",
                    level: .fail,
                    detail: "No Kimi Code sign-in or API key was found.",
                    recovery: "Sign in with Kimi Code (`/login`), or add an API key in MeterBar Settings."
                )
            }
        }

        let data = ReadinessCheck(
            id: ReadinessCheckID.data,
            title: "Usage readable",
            level: usable ? .pass : .warn,
            detail: usable
                ? "The 5-hour and weekly windows can be fetched from Kimi Code."
                : "Usage becomes readable once Kimi Code is signed in or an API key is set."
        )
        return ProviderReadiness(
            provider: .kimiCode,
            checks: [installed, auth, data, refreshCheck(input.refreshError)]
        )
    }

    private static func kimiSourceDetail(_ input: KimiCodeReadinessInput) -> String {
        switch (input.credential, input.hasAPIKey) {
        case (.notFound, false):
            return "No Kimi Code credential was found on this Mac."
        case (.notFound, true):
            return "Using an API key; no local Kimi Code sign-in is required."
        case (.ready, _):
            return "Kimi Code's official OAuth credential was found."
        case (.expired, _):
            return "Kimi Code's OAuth credential was found but has expired."
        case (.unreadable, _):
            return "A Kimi Code credential file exists but is not readable."
        }
    }

    // MARK: Muse Code

    public static func museCode(_ input: MuseCodeReadinessInput) -> ProviderReadiness {
        let installed = ReadinessCheck(
            id: ReadinessCheckID.installed,
            title: "Sign-in source",
            level: input.probe == .notSignedIn || input.probe == .disabled ? .fail : .pass,
            detail: museSourceDetail(input.probe),
            recovery: input.probe == .notSignedIn ? "Run `muse login`." : nil
        )
        let auth = ReadinessCheck(
            id: ReadinessCheckID.auth,
            title: "Credentials",
            level: input.probe == .ready || input.probe == .noSubscription ? .pass : .fail,
            detail: museAuthDetail(input.probe),
            recovery: museAuthRecovery(input.probe)
        )
        let readable = input.probe == .ready
        let data = ReadinessCheck(
            id: ReadinessCheckID.data,
            title: "Usage readable",
            level: readable ? .pass : .warn,
            detail: readable
                ? "Quota is read from the Muse account endpoint when the window reports usage."
                : museDataDetail(input.probe)
        )
        return ProviderReadiness(
            provider: .museCode,
            checks: [installed, auth, data, refreshCheck(input.refreshError)]
        )
    }

    private static func museSourceDetail(_ probe: MuseCodeCredentialProbe) -> String {
        switch probe {
        case .disabled:
            return "Muse Code is off."
        case .notSignedIn:
            return MuseCodeCopy.notSignedIn
        case .unreadable:
            return MuseCodeCopy.unreadable
        case .rejectedToken:
            return MuseCodeCopy.rejectedToken
        case .ready, .noSubscription, .needsConnect, .needsKeychainAccess:
            return "Muse CLI OAuth sign-in was found."
        }
    }

    private static func museAuthDetail(_ probe: MuseCodeCredentialProbe) -> String {
        switch probe {
        case .ready:
            return "Muse Code sign-in is readable."
        case .noSubscription:
            return MuseCodeCopy.noSubscription
        case .needsKeychainAccess:
            return MuseCodeCopy.needsKeychainAccess
        case .needsConnect:
            return MuseCodeCopy.needsConnect
        case .rejectedToken:
            return MuseCodeCopy.rejectedToken
        case .unreadable:
            return MuseCodeCopy.unreadable
        case .notSignedIn:
            return MuseCodeCopy.notSignedIn
        case .disabled:
            return "Muse Code is off."
        }
    }

    private static func museAuthRecovery(_ probe: MuseCodeCredentialProbe) -> String? {
        switch probe {
        case .ready, .noSubscription:
            return nil
        case .notSignedIn, .rejectedToken, .unreadable:
            return "Run `muse login`."
        case .needsKeychainAccess, .needsConnect:
            return "Choose Connect Muse Code and select Always Allow."
        case .disabled:
            return "Turn on Muse Code in Providers settings."
        }
    }

    private static func museDataDetail(_ probe: MuseCodeCredentialProbe) -> String {
        switch probe {
        case .noSubscription:
            return MuseCodeCopy.noSubscription
        case .needsKeychainAccess:
            return MuseCodeCopy.needsKeychainAccess
        case .needsConnect:
            return MuseCodeCopy.needsConnect
        case .ready:
            return "Quota is read from the Muse account endpoint when the window reports usage."
        case .notSignedIn, .rejectedToken, .unreadable, .disabled:
            return "Usage becomes readable once Muse Code is signed in and the token can be read."
        }
    }

    // MARK: Antigravity

    public static func antigravity(_ input: AntigravityReadinessInput) -> ProviderReadiness {
        let installed = ReadinessCheck(
            id: ReadinessCheckID.installed,
            title: "Antigravity CLI",
            level: input.probe == .installed ? .pass : .fail,
            detail: antigravityInstalledDetail(input.probe),
            recovery: input.probe == .notInstalled ? "Install the Antigravity CLI (`agy`)." : nil
        )
        let (auth, data) = antigravitySignInAndData(input)
        return ProviderReadiness(
            provider: .antigravity,
            checks: [installed, auth, data, refreshCheck(input.refreshError)]
        )
    }

    /// Sign-in and usage rows. A sign-in rejection fails the setup check so the
    /// provider lands in the "Finish setup" list; any other refresh failure
    /// fails the usage row; without a reading, neither row claims a pass.
    private static func antigravitySignInAndData(
        _ input: AntigravityReadinessInput
    ) -> (auth: ReadinessCheck, data: ReadinessCheck) {
        let authTitle = "Sign-in"
        let dataTitle = "Usage readable"
        let waiting = "Usage becomes readable once the Antigravity CLI is installed and signed in."
        guard input.probe == .installed else {
            return (
                ReadinessCheck(
                    id: ReadinessCheckID.auth, title: authTitle, level: .warn,
                    detail: "Sign-in is checked once the Antigravity CLI is installed.", recovery: nil
                ),
                ReadinessCheck(id: ReadinessCheckID.data, title: dataTitle, level: .warn, detail: waiting)
            )
        }
        let minimum = "which needs agy \(AntigravityCopy.minimumVersion) or later."
        let usageDetail = "Quota is read from `agy -p /usage --output-format json`, " + minimum
        if let error = input.refreshError, !error.isEmpty {
            if error.lowercased().contains("not authenticated") {
                return (
                    ReadinessCheck(
                        id: ReadinessCheckID.auth, title: authTitle, level: .fail,
                        detail: AntigravityCopy.notSignedIn,
                        recovery: "Run `agy` once to sign in, then refresh."
                    ),
                    ReadinessCheck(id: ReadinessCheckID.data, title: dataTitle, level: .warn, detail: waiting)
                )
            }
            return (
                ReadinessCheck(
                    id: ReadinessCheckID.auth, title: authTitle, level: .warn,
                    detail: "Sign-in is not confirmed: the last `agy` run did not return usage.", recovery: nil
                ),
                ReadinessCheck(
                    id: ReadinessCheckID.data, title: dataTitle, level: .fail,
                    detail: "Usage could not be read. " + usageDetail,
                    recovery: "Update `agy` to \(AntigravityCopy.minimumVersion) or later, then refresh."
                )
            )
        }
        guard input.hasUsage else {
            return (
                ReadinessCheck(
                    id: ReadinessCheckID.auth, title: authTitle, level: .warn,
                    detail: "Sign-in is confirmed by the first successful refresh. "
                        + "MeterBar never reads Antigravity credentials.",
                    recovery: nil
                ),
                ReadinessCheck(id: ReadinessCheckID.data, title: dataTitle, level: .warn, detail: usageDetail)
            )
        }
        return (
            ReadinessCheck(
                id: ReadinessCheckID.auth, title: authTitle, level: .pass,
                detail: "MeterBar never reads Antigravity credentials. `agy` uses its own sign-in.",
                recovery: nil
            ),
            ReadinessCheck(id: ReadinessCheckID.data, title: dataTitle, level: .pass, detail: usageDetail)
        )
    }

    private static func antigravityInstalledDetail(_ probe: AntigravityCLIProbe) -> String {
        switch probe {
        case .disabled: return "Antigravity is off."
        case .notInstalled: return AntigravityCopy.notInstalled
        case .installed: return "The Antigravity CLI (`agy`) was found."
        }
    }

    // MARK: Grok

    /// Grok is read by driving a subprocess, so "installed and signed in" is not
    /// the whole story: the agent can start and still refuse, hang, or answer in
    /// a shape MeterBar cannot read. The last refresh failure therefore feeds the
    /// setup checks too, so the row that is actually wrong is the row that
    /// carries the advice.
    public static func grok(_ input: GrokReadinessInput) -> ProviderReadiness {
        let failure = input.refreshError.flatMap(GrokRefreshFailure.init(message:))
        return ProviderReadiness(
            provider: .xai,
            checks: [
                grokInstalledCheck(input, failure: failure),
                grokAuthCheck(input, failure: failure),
                grokDataCheck(input, failure: failure),
                refreshCheck(input.refreshError, recovery: failure?.recovery)
            ]
        )
    }

    private static func grokInstalledCheck(
        _ input: GrokReadinessInput,
        failure: GrokRefreshFailure?
    ) -> ReadinessCheck {
        let title = "CLI installed"
        guard input.isCLIInstalled else {
            return ReadinessCheck(
                id: ReadinessCheckID.installed,
                title: title,
                level: .fail,
                detail: "Grok Build CLI not found on PATH or in the usual install directories.",
                // Everyone who reaches this row while signed in has already
                // installed Grok Build — the binary just landed somewhere
                // launchd's PATH cannot see. Lead with "install it" for the
                // genuinely-missing case, but name the link that fixes the
                // custom-directory one rather than making them guess. (#586)
                recovery: "Install Grok Build, then run `grok login`. "
                    + "Already installed elsewhere? Link it: "
                    + "`ln -s <path>/grok ~/.local/bin/grok`."
            )
        }

        // Found on PATH but unusable as an agent: report it here rather than
        // letting a bare "installed ✓" sit above a failing usage row.
        switch failure {
        case .agentStartFailed:
            return ReadinessCheck(
                id: ReadinessCheckID.installed,
                title: title,
                level: .fail,
                detail: "Grok Build CLI was found, but the agent could not be started.",
                recovery: failure?.recovery
            )
        case .unsupportedVersion:
            return ReadinessCheck(
                id: ReadinessCheckID.installed,
                title: title,
                level: .fail,
                detail: "This Grok Build is too old to report billing.",
                recovery: failure?.recovery
            )
        default:
            return ReadinessCheck(
                id: ReadinessCheckID.installed,
                title: title,
                level: .pass,
                detail: "Grok Build CLI found on PATH."
            )
        }
    }

    private static func grokAuthCheck(
        _ input: GrokReadinessInput,
        failure: GrokRefreshFailure?
    ) -> ReadinessCheck {
        let title = "Signed in"
        let loginRecovery = "Run `grok login`."

        guard input.authFileReadable else {
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .fail,
                detail: input.authFileExists
                    ? "Grok Build cached login exists but could not be read."
                    : "Not signed in — no Grok Build cached login found.",
                recovery: loginRecovery
            )
        }

        // The cached login file is present, but the agent itself rejected it —
        // the file's existence is only ever a hint, never proof of a session.
        if failure == .notSignedIn {
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .fail,
                detail: "Grok Build rejected the cached login.",
                recovery: loginRecovery
            )
        }

        return ReadinessCheck(
            id: ReadinessCheckID.auth,
            title: title,
            level: .pass,
            detail: "A readable Grok Build cached login is available."
        )
    }

    private static func grokDataCheck(
        _ input: GrokReadinessInput,
        failure: GrokRefreshFailure?
    ) -> ReadinessCheck {
        let title = "Usage readable"
        guard input.isCLIInstalled, input.authFileReadable else {
            return ReadinessCheck(
                id: ReadinessCheckID.data,
                title: title,
                level: .warn,
                detail: "Usage becomes readable once Grok Build is installed and signed in."
            )
        }

        switch failure {
        case .unparseableResponse:
            return ReadinessCheck(
                id: ReadinessCheckID.data,
                title: title,
                level: .fail,
                detail: "Grok Build answered in a format MeterBar could not read.",
                recovery: failure?.recovery
            )
        case .agentTimedOut:
            return ReadinessCheck(
                id: ReadinessCheckID.data,
                title: title,
                level: .warn,
                detail: "Grok Build did not answer the billing request in time.",
                recovery: failure?.recovery
            )
        case .agentStartFailed, .unsupportedVersion, .notSignedIn, .requestFailed:
            return ReadinessCheck(
                id: ReadinessCheckID.data,
                title: title,
                level: .warn,
                detail: "Usage could not be read on the last refresh.",
                recovery: failure?.recovery
            )
        case nil:
            return ReadinessCheck(
                id: ReadinessCheckID.data,
                title: title,
                level: .pass,
                detail: "Session and weekly usage are readable through the Grok Build ACP billing method."
            )
        }
    }

    // MARK: Shared

    private static func refreshCheck(_ error: String?, recovery: String? = nil) -> ReadinessCheck {
        guard let error, !error.isEmpty else {
            return ReadinessCheck(
                id: ReadinessCheckID.refresh,
                title: "Last refresh",
                level: .pass,
                detail: "No recent refresh errors."
            )
        }
        return ReadinessCheck(
            id: ReadinessCheckID.refresh,
            title: "Last refresh",
            level: .fail,
            detail: "Last refresh failed: \(error)",
            recovery: recovery
        )
    }
}

// MARK: - Minimal auth-file decoders

// Purpose-built decoders for just the fields readiness needs. The authoritative
// decoders live in the provider services (ClaudeCodeCredentials / CodexAuthFile);
// these read a couple of fields each so the pure core can be fixture-tested
// without linking the app-only models. Keep field mappings in sync if the auth
// file formats change.

private struct ClaudeCredentialsFixture: Decodable {
    struct OAuth: Decodable {
        let accessToken: String?
        let expiresAt: Int64?
    }
    let claudeAiOauth: OAuth
}

private struct CodexAuthFixture: Decodable {
    struct Tokens: Decodable {
        let accessToken: String?
        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
        }
    }
    let openaiApiKey: String?
    let tokens: Tokens?

    enum CodingKeys: String, CodingKey {
        case openaiApiKey = "OPENAI_API_KEY"
        case tokens
    }
}
