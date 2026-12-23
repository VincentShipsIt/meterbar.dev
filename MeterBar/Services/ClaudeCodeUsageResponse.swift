import Foundation
import MeterBarShared

// MARK: - Response Models

nonisolated struct ClaudeCodeCredentials: Codable {
    let claudeAiOauth: ClaudeAiOAuth
}

nonisolated struct ClaudeAiOAuth: Codable {
    let accessToken: String
    let refreshToken: String
    let expiresAt: Int64
    let scopes: [String]
    let subscriptionType: String?
    let rateLimitTier: String?
}

/// `/api/oauth/usage` is an unofficial endpoint, so every window is optional and
/// an unreadable one is dropped on its own: a single `null` or renamed window
/// must not blank the windows that did decode (which also blanked their reset
/// times). `decodeUsageResponse` still rejects a payload with none at all.
nonisolated struct ClaudeCodeUsageResponse: Codable {
    let fiveHour: UsageWindow?
    let sevenDay: UsageWindow?
    let sevenDaySonnet: UsageWindow?
    let sevenDayFable: UsageWindow?
    let extraUsage: ClaudeExtraUsage?
    let spend: ClaudeSpend?
    let cedarEmber: ClaudeCedarEmberStatus?
    let juniperTide: ClaudeJuniperTideStatus?

    enum CodingKeys: String, CodingKey {
        case fiveHour = "five_hour"
        case sevenDay = "seven_day"
        case sevenDaySonnet = "seven_day_sonnet"
        case sevenDayFable = "seven_day_fable"
        case extraUsage = "extra_usage"
        case spend
        case cedarEmber = "cedar_ember"
        case juniperTide = "juniper_tide"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        fiveHour = try? container.decodeIfPresent(UsageWindow.self, forKey: .fiveHour)
        sevenDay = try? container.decodeIfPresent(UsageWindow.self, forKey: .sevenDay)
        sevenDaySonnet = try? container.decodeIfPresent(UsageWindow.self, forKey: .sevenDaySonnet)
        sevenDayFable = try? container.decodeIfPresent(UsageWindow.self, forKey: .sevenDayFable)
        extraUsage = try? container.decodeIfPresent(ClaudeExtraUsage.self, forKey: .extraUsage)
        spend = try? container.decodeIfPresent(ClaudeSpend.self, forKey: .spend)
        cedarEmber = try? container.decodeIfPresent(ClaudeCedarEmberStatus.self, forKey: .cedarEmber)
        juniperTide = try? container.decodeIfPresent(ClaudeJuniperTideStatus.self, forKey: .juniperTide)
    }

    var hasUsageWindow: Bool {
        fiveHour != nil || sevenDay != nil || sevenDaySonnet != nil || sevenDayFable != nil
    }

    /// Number of banked or weekly rate-limit resets available on this Claude
    /// account, or `nil` when neither `cedar_ember` nor `juniper_tide` decoded
    /// or their combined count does not fit in an `Int`.
    func resetCreditsAvailable(now: Date = Date()) -> Int? {
        let banked = cedarEmber?.availableCount(now: now) ?? .absent
        let weeklyFiveHour = ClaudeResetCount(juniperTide?.availableCount(now: now))
        // An overflowed total is discarded rather than clamped: the reset
        // count is optional metadata and must never cost the usage windows.
        return banked.adding(weeklyFiveHour).value
    }

    /// Maps the Claude `extra_usage`/`spend` payload onto the shared extra-usage status.
    ///
    /// Claude Code "extra usage" lets Max accounts keep working past their plan limits
    /// by billing overage to their payment method. The authoritative flag is
    /// `extra_usage.is_enabled`; `spend.enabled` is used as a fallback.
    var extraUsageStatus: ExtraUsageStatus {
        if let extraUsage {
            guard extraUsage.isEnabled else {
                return ExtraUsageStatus(state: .off, detail: nil)
            }
            return ExtraUsageStatus(state: .on, detail: enabledDetail)
        }

        // `spend.enabled` only positively confirms ON. A false value is not authoritative for
        // the extra-usage toggle (only `extra_usage.is_enabled` is), so treat it as unknown
        // rather than risk a false "Off".
        if spend?.enabled == true {
            return ExtraUsageStatus(state: .on, detail: enabledDetail)
        }

        return .unknown
    }

    private var enabledDetail: String? {
        var parts: [String] = []
        if let spend, let used = spend.used?.amount {
            parts.append("\(ExtraUsageStatus.formatAmount(used, currency: spend.used?.currency)) used")
        }
        if let limit = extraUsage?.monthlyLimit, limit > 0 {
            parts.append("cap \(ExtraUsageStatus.formatAmount(limit, currency: extraUsage?.currency))/mo")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// Claude `extra_usage` object from `/api/oauth/usage`.
nonisolated struct ClaudeExtraUsage: Codable {
    let isEnabled: Bool
    let monthlyLimit: Double?
    let usedCredits: Double?
    let utilization: Double?
    let currency: String?
    let disabledReason: String?

    enum CodingKeys: String, CodingKey {
        case isEnabled = "is_enabled"
        case monthlyLimit = "monthly_limit"
        case usedCredits = "used_credits"
        case utilization
        case currency
        case disabledReason = "disabled_reason"
    }
}

/// Claude `spend` object from `/api/oauth/usage`.
nonisolated struct ClaudeSpend: Codable {
    let used: ClaudeMoney?
    let limit: ClaudeMoney?
    let percent: Double?
    let enabled: Bool?
    let disabledReason: String?

    enum CodingKeys: String, CodingKey {
        case used
        case limit
        case percent
        case enabled
        case disabledReason = "disabled_reason"
    }
}

/// Minor-unit money amount (e.g. `amount_minor: 500, exponent: 2` → $5.00).
nonisolated struct ClaudeMoney: Codable {
    let amountMinor: Int?
    let currency: String?
    let exponent: Int?

    enum CodingKeys: String, CodingKey {
        case amountMinor = "amount_minor"
        case currency
        case exponent
    }

    /// Decoded major-unit amount, or nil when no minor amount is present.
    var amount: Double? {
        guard let amountMinor else { return nil }
        let exp = exponent ?? 2
        return Double(amountMinor) / pow(10, Double(exp))
    }
}

nonisolated struct UsageWindow: Codable {
    let utilization: Double
    /// `nil` when the API sends `null`, omits the key, or sends a format that is
    /// not recognised. The utilization still renders; only the reset is unknown.
    let resetsAt: Date?

    enum CodingKeys: String, CodingKey {
        case utilization
        case resetsAt = "resets_at"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let utilization = Self.number(container, .utilization) else {
            throw DecodingError.keyNotFound(
                CodingKeys.utilization,
                DecodingError.Context(codingPath: container.codingPath, debugDescription: "No utilization")
            )
        }
        self.utilization = utilization
        resetsAt = Self.date(container, .resetsAt)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(utilization, forKey: .utilization)
        try container.encodeIfPresent(resetsAt.map(FlexibleISO8601.fractional.string(from:)), forKey: .resetsAt)
    }

    private static func number(_ container: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> Double? {
        if let value = try? container.decode(Double.self, forKey: key) {
            return value
        }
        if let text = try? container.decode(String.self, forKey: key) {
            return Double(text)
        }
        return nil
    }

    /// ISO 8601 with or without fractional seconds and any offset, or a Unix
    /// timestamp in seconds or milliseconds (as a number or a numeric string).
    static func decodeFlexibleDate<Key: CodingKey>(
        _ container: KeyedDecodingContainer<Key>,
        _ key: Key
    ) -> Date? {
        if let text = try? container.decode(String.self, forKey: key) {
            if let date = FlexibleISO8601.date(from: text) {
                return date
            }
            return Double(text).flatMap(epoch)
        }
        return (try? container.decode(Double.self, forKey: key)).flatMap(epoch)
    }

    static func decodeFlexibleInt<Key: CodingKey>(
        _ container: KeyedDecodingContainer<Key>,
        _ key: Key
    ) -> Int? {
        if let value = try? container.decode(Int.self, forKey: key) {
            return value
        }
        if let text = try? container.decode(String.self, forKey: key) {
            return Int(text)
        }
        return nil
    }

    private static func date(_ container: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> Date? {
        decodeFlexibleDate(container, key)
    }

    private static func epoch(_ value: Double) -> Date? {
        guard value.isFinite, value > 0 else {
            return nil
        }
        return Date(timeIntervalSince1970: value > 100_000_000_000 ? value / 1000 : value)
    }
}

/// A reset count read from one Claude reset block, kept three-state so an
/// overflowed sum is never mistaken for a block that was simply not sent.
nonisolated enum ClaudeResetCount: Equatable {
    /// The block was missing or carried nothing countable.
    case absent
    case count(Int)
    /// Two valid counts summed past `Int.max`. Poisons every later sum.
    case invalid

    init(_ count: Int?) {
        self = count.map(ClaudeResetCount.count) ?? .absent
    }

    /// Checked addition. `.absent` is the identity and `.invalid` is absorbing,
    /// so the order blocks are folded in never changes the outcome.
    func adding(_ other: ClaudeResetCount) -> ClaudeResetCount {
        switch (self, other) {
        case (.invalid, _), (_, .invalid):
            return .invalid
        case (.absent, let rhs):
            return rhs
        case (let lhs, .absent):
            return lhs
        case let (.count(lhs), .count(rhs)):
            let (sum, overflowed) = lhs.addingReportingOverflow(rhs)
            return overflowed ? .invalid : .count(sum)
        }
    }

    /// The exact count, or `nil` when absent or invalid.
    var value: Int? {
        if case let .count(count) = self { return count }
        return nil
    }
}

/// Claude `cedar_ember` banked rate-limit reset block from
/// `/api/oauth/usage?cedar_ember=1`. Decodes leniently so unknown or retyped
/// fields never cost the usage windows alongside it.
nonisolated struct ClaudeCedarEmberStatus: Codable {
    let resetsLeftTotal: Int?
    let resetsLeft: Int?
    let persistentGrants: [ClaudeResetGrant]?
    let grants: [ClaudeResetGrant]?

    enum CodingKeys: String, CodingKey {
        case resetsLeftTotal = "resets_left_total"
        case resetsLeft = "resets_left"
        case persistentGrants = "persistent_grants"
        case grants
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        resetsLeftTotal = UsageWindow.decodeFlexibleInt(container, .resetsLeftTotal)
        resetsLeft = UsageWindow.decodeFlexibleInt(container, .resetsLeft)
        persistentGrants = Self.decodeLossyGrants(container, .persistentGrants)
        grants = Self.decodeLossyGrants(container, .grants)
    }

    func availableCount(now: Date) -> ClaudeResetCount {
        if let total = resetsLeftTotal {
            return .count(max(0, total))
        }
        if let left = resetsLeft {
            return .count(max(0, left))
        }
        if let activeGrants = persistentGrants ?? grants {
            return activeGrants.reduce(ClaudeResetCount.count(0)) { sum, grant in
                sum.adding(.count(grant.availableCount(now: now)))
            }
        }
        return .absent
    }

    private static func decodeLossyGrants(
        _ container: KeyedDecodingContainer<CodingKeys>,
        _ key: CodingKeys
    ) -> [ClaudeResetGrant]? {
        guard container.contains(key),
              let items = try? container.decode([LossyClaudeGrant].self, forKey: key) else {
            return nil
        }
        return items.compactMap(\.value)
    }
}

nonisolated private struct LossyClaudeGrant: Decodable {
    let value: ClaudeResetGrant?

    init(from decoder: Decoder) throws {
        value = try? ClaudeResetGrant(from: decoder)
    }
}

/// One grant inside Claude's `cedar_ember.persistent_grants` array.
nonisolated struct ClaudeResetGrant: Codable {
    let resetsLeftTotal: Int?
    let resetsLeft: Int?
    let usableNow: Bool?
    let startsAt: Date?
    let endsAt: Date?

    enum CodingKeys: String, CodingKey {
        case resetsLeftTotal = "resets_left_total"
        case resetsLeft = "resets_left"
        case usableNow = "usable_now"
        case startsAt = "starts_at"
        case endsAt = "ends_at"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        resetsLeftTotal = UsageWindow.decodeFlexibleInt(container, .resetsLeftTotal)
        resetsLeft = UsageWindow.decodeFlexibleInt(container, .resetsLeft)
        usableNow = try? container.decodeIfPresent(Bool.self, forKey: .usableNow)
        startsAt = UsageWindow.decodeFlexibleDate(container, .startsAt)
        endsAt = UsageWindow.decodeFlexibleDate(container, .endsAt)
    }

    func availableCount(now: Date) -> Int {
        if let startsAt, startsAt > now { return 0 }
        if let endsAt, endsAt <= now { return 0 }
        if let total = resetsLeftTotal { return max(0, total) }
        if let left = resetsLeft { return max(0, left) }
        return usableNow == true ? 1 : 0
    }
}

/// Claude `juniper_tide` weekly 5-hour limit reset block, when present on
/// `/api/oauth/usage`.
nonisolated struct ClaudeJuniperTideStatus: Codable {
    let inExperiment: Bool?
    let usableNow: Bool?
    let useRequiresLimit: Bool?
    let nextAvailableAt: Date?
    let cooldownUntil: Date?

    enum CodingKeys: String, CodingKey {
        case inExperiment = "in_experiment"
        case usableNow = "usable_now"
        case useRequiresLimit = "use_requires_limit"
        case nextAvailableAt = "next_available_at"
        case cooldownUntil = "cooldown_until"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        inExperiment = try? container.decodeIfPresent(Bool.self, forKey: .inExperiment)
        usableNow = try? container.decodeIfPresent(Bool.self, forKey: .usableNow)
        useRequiresLimit = try? container.decodeIfPresent(Bool.self, forKey: .useRequiresLimit)
        nextAvailableAt = UsageWindow.decodeFlexibleDate(container, .nextAvailableAt)
        cooldownUntil = UsageWindow.decodeFlexibleDate(container, .cooldownUntil)
    }

    func availableCount(now: Date) -> Int? {
        if inExperiment == false { return 0 }
        if usableNow == true { return 1 }
        if let nextAvailableAt, nextAvailableAt > now { return 0 }
        if let cooldownUntil, cooldownUntil > now { return 0 }
        if inExperiment == true, useRequiresLimit == true { return 1 }
        if usableNow == false { return 0 }
        return nil
    }
}
