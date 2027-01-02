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
    /// Nothing on this Mac shows the user ever chose this source, as opposed to
    /// one that broke. Only used while gathering, so it is not encoded.
    public let neverSetUp: Bool

    public var provider: ServiceType { identity.provider }

    public init(provider: ServiceType, checks: [ReadinessCheck]) {
        self.init(identity: .provider(provider), checks: checks)
    }

    public init(identity: ReadinessIdentity, checks: [ReadinessCheck], neverSetUp: Bool = false) {
        self.identity = identity
        self.checks = checks
        self.neverSetUp = neverSetUp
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
        ProviderReadiness(identity: identity, checks: checks, neverSetUp: neverSetUp)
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
        neverSetUp = false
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
            checks: rolled + [parseHealth],
            neverSetUp: accountReports.allSatisfy(\.neverSetUp)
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
