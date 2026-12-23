import Foundation
import MeterBarShared

// MARK: - Response wire models

// Nested payload types decoded from the Codex usage API. Tolerant decoding
// (lossy arrays, flexible numerics) lives here beside the shapes it protects.

/// Optional per-account spending cap returned by the Codex usage API.
///
/// `individual_limit` is either a scalar dollar cap or a nested workspace
/// allowance. The scalar stays on `individualLimit` for the extra-usage
/// tooltip. The object stays on `creditAllowance` and is never copied into
/// the dollar cap.
nonisolated struct SpendControl: Codable {
    let reached: Bool
    let individualLimit: Double?
    let creditAllowance: CreditAllowance?

    enum CodingKeys: String, CodingKey {
        case reached
        case individualLimit = "individual_limit"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        reached = (try? container.decode(Bool.self, forKey: .reached)) ?? false

        if let doubleLimit = try? container.decode(Double.self, forKey: .individualLimit) {
            individualLimit = doubleLimit
            creditAllowance = nil
        } else if let stringLimit = try? container.decode(String.self, forKey: .individualLimit) {
            individualLimit = Double(stringLimit).flatMap { $0.isFinite ? $0 : nil }
            creditAllowance = nil
        } else if let allowance = try? container.decode(CreditAllowance.self, forKey: .individualLimit) {
            individualLimit = nil
            creditAllowance = allowance
        } else {
            individualLimit = nil
            creditAllowance = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(reached, forKey: .reached)
        try container.encodeIfPresent(individualLimit, forKey: .individualLimit)
    }
}

/// Nested `spend_control.individual_limit` from a workspace spend pool.
/// A malformed object fails this decode alone; `SpendControl` then drops it.
nonisolated struct CreditAllowance: Codable, Equatable {
    let limit: Double
    let used: Double
    let resetAt: Date?

    enum CodingKeys: String, CodingKey {
        case limit
        case used
        case remaining
        case usedPercent = "used_percent"
        case resetAt = "reset_at"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let limit = Self.flexibleDouble(container, .limit), limit > 0, limit.isFinite else {
            throw DecodingError.dataCorruptedError(
                forKey: .limit,
                in: container,
                debugDescription: "Credit allowance needs a finite limit."
            )
        }
        let remaining = Self.flexibleDouble(container, .remaining)
        let reportedUsed = Self.flexibleDouble(container, .used)
        let usedPercent = Self.flexibleDouble(container, .usedPercent)
        let used: Double
        if let reportedUsed, reportedUsed.isFinite {
            used = min(limit, max(0, reportedUsed))
        } else if let remaining, remaining.isFinite {
            used = min(limit, max(0, limit - remaining))
        } else if let usedPercent, usedPercent.isFinite {
            used = min(limit, max(0, usedPercent * limit / 100))
        } else {
            throw DecodingError.dataCorruptedError(
                forKey: .used,
                in: container,
                debugDescription: "Credit allowance needs used, remaining, or used_percent."
            )
        }
        if let resetAt = Self.flexibleDouble(container, .resetAt), resetAt.isFinite {
            self.resetAt = Date(timeIntervalSince1970: resetAt)
        } else {
            self.resetAt = nil
        }
        self.limit = limit
        self.used = used
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(limit, forKey: .limit)
        try container.encode(used, forKey: .used)
        if let resetAt {
            try container.encode(resetAt.timeIntervalSince1970, forKey: .resetAt)
        }
    }

    private static func flexibleDouble<Key: CodingKey>(
        _ container: KeyedDecodingContainer<Key>,
        _ key: Key
    ) -> Double? {
        if let value = try? container.decode(Double.self, forKey: key), value.isFinite {
            return value
        }
        if let text = try? container.decode(String.self, forKey: key) {
            return Double(text)
        }
        return nil
    }
}

/// The Codex usage API's `additional_rate_limits`, decoded pool by pool.
///
/// The array is undocumented and MeterBar reads exactly one entry out of it. A
/// renamed key on a pool it ignores — the deprecated Codex Spark today — would
/// otherwise fail the whole usage decode and blank the Codex card, which is
/// strictly worse than the behaviour before the field was read at all. An
/// unreadable pool costs its own entry and nothing else.
nonisolated struct CodexAdditionalRateLimits: Codable {
    let pools: [CodexAdditionalRateLimit]

    init(pools: [CodexAdditionalRateLimit]) {
        self.pools = pools
    }

    /// Never throws. A value that is not an array at all — the shape change
    /// this guard exists for — decodes as no pools.
    init(from decoder: Decoder) throws {
        let elements = try? [LossyDecoded<CodexAdditionalRateLimit>](from: decoder)
        pools = elements?.compactMap(\.value) ?? []
    }

    func encode(to encoder: Encoder) throws {
        try pools.encode(to: encoder)
    }
}

/// One array element that decodes to `nil` instead of failing its whole array.
///
/// The initializer itself never throws, so the unkeyed container always
/// advances — the reason this wraps each element rather than catching a throw
/// mid-array, where a failed `decode` leaves the index where it was.
nonisolated private struct LossyDecoded<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}

/// One separately metered pool from the Codex usage API's `additional_rate_limits`.
///
/// Every field is optional and decoded with `try?`: the entries change as
/// OpenAI ships models, and a retyped key MeterBar does not read must not cost
/// the pool it appears on. Same "give up, don't guess" shape as
/// `Credits.decodeBool`.
nonisolated struct CodexAdditionalRateLimit: Codable {
    /// OpenAI's internal name for the pool, e.g. `gpt-reserve`.
    let limitName: String?
    /// What the pool meters. `base_model_inference` is the reserve that serves
    /// requests once a plan's own quota is spent — the stable identity, unlike
    /// `limitName` or array position.
    let meteredFeature: String?
    let rateLimit: RateLimit?
    /// The model served from this pool, e.g. `gpt-5.6-luna`. Names the reserve
    /// so a model rename follows the provider instead of shipping stale copy.
    let normalModelSlug: String?

    enum CodingKeys: String, CodingKey {
        case limitName = "limit_name"
        case meteredFeature = "metered_feature"
        case rateLimit = "rate_limit"
        case normalModelSlug = "normal_model_slug"
    }

    init(
        limitName: String?,
        meteredFeature: String?,
        rateLimit: RateLimit?,
        normalModelSlug: String?
    ) {
        self.limitName = limitName
        self.meteredFeature = meteredFeature
        self.rateLimit = rateLimit
        self.normalModelSlug = normalModelSlug
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        limitName = try? container.decodeIfPresent(String.self, forKey: .limitName)
        meteredFeature = try? container.decodeIfPresent(String.self, forKey: .meteredFeature)
        rateLimit = try? container.decodeIfPresent(RateLimit.self, forKey: .rateLimit)
        normalModelSlug = try? container.decodeIfPresent(String.self, forKey: .normalModelSlug)
    }

    /// Metered feature of the pool that serves requests after a plan's quota is
    /// exhausted.
    static let reserveMeteredFeature = "base_model_inference"

    var isReserve: Bool {
        meteredFeature == Self.reserveMeteredFeature
    }
}

/// The upsell banner OpenAI attaches once a plan's quota is spent.
///
/// MeterBar reads only the discriminator. The banner's own copy is marketing
/// ("Add credits to continue…") and its `reset_at` repeats the plan window's,
/// which the weekly row already shows.
nonisolated struct CodexRateLimitUpsell: Codable {
    let bannerType: String?

    enum CodingKeys: String, CodingKey {
        case bannerType = "banner_type"
    }

    init(bannerType: String?) {
        self.bannerType = bannerType
    }

    /// A retyped discriminator costs the gate its leading signal, not the whole
    /// usage decode — `limit_reached` still answers the same question. That
    /// holds for the banner arriving as something other than an object at all,
    /// not just for a retyped `banner_type`: this is a marketing surface, so
    /// the keyed container is itself only one shape it may show up as.
    init(from decoder: Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        bannerType = try? container?.decodeIfPresent(String.self, forKey: .bannerType)
    }

    /// Banner shown while requests are being served from the Luna reserve.
    static let lunaReserveBannerType = "luna_reserve"
}

/// Banked rate-limit resets the account can trigger on demand, from the Codex usage API.
nonisolated struct RateLimitResetCredits: Codable {
    /// Total resets currently banked, regardless of which limit type they
    /// apply to. `nil` if absent, null, or undecodable — never `0`, matching
    /// the "give up, don't guess" shape `Credits.decodeBool` established for
    /// this file after #536/#553.
    let availableCount: Int?

    /// Of those banked resets, how many apply to the limit type the account
    /// actually reached. Added by OpenAI alongside `availableCount` (#580):
    /// `consumeResetCredit` filters to `status == "available" && reset_type
    /// == "codex_rate_limits"` before POSTing, so this — not the raw total —
    /// is what predicts whether a redemption will succeed. `nil` if absent,
    /// null, or undecodable.
    let applicableAvailableCount: Int?

    enum CodingKeys: String, CodingKey {
        case availableCount = "available_count"
        case applicableAvailableCount = "applicable_available_count"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        availableCount = Self.decodeCount(container, forKey: .availableCount)
        applicableAvailableCount = Self.decodeCount(container, forKey: .applicableAvailableCount)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(availableCount, forKey: .availableCount)
        try container.encodeIfPresent(applicableAvailableCount, forKey: .applicableAvailableCount)
    }

    /// The count eligibility and the displayed badge should use.
    ///
    /// - When a limit is currently reached (`isLimitReached == true`), prefers
    ///   `applicable_available_count` — the number that predicts whether
    ///   redemption will actually clear that limit (#580) — falling back to
    ///   `available_count` on older payloads that omit the newer field.
    /// - When unblocked (`isLimitReached == false`), OpenAI reports
    ///   `applicable_available_count: 0` even while resets are banked (verified
    ///   live 2026-12-17), so `available_count` leads.
    /// - If neither field decodes, resolves to `nil` (never `0`).
    func resolvedAvailableCount(isLimitReached: Bool) -> Int? {
        if isLimitReached {
            return applicableAvailableCount ?? availableCount
        }
        return availableCount ?? applicableAvailableCount
    }

    var resolvedAvailableCount: Int? {
        resolvedAvailableCount(isLimitReached: false)
    }

    private static func decodeCount(
        _ container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) -> Int? {
        if let value = try? container.decode(Int.self, forKey: key) {
            return value
        }
        if let value = try? container.decode(String.self, forKey: key) {
            return Int(value)
        }
        return nil
    }
}

nonisolated struct RateLimit: Codable {
    let allowed: Bool
    let limitReached: Bool
    let primaryWindow: LimitWindow
    let secondaryWindow: LimitWindow?

    enum CodingKeys: String, CodingKey {
        case allowed
        case limitReached = "limit_reached"
        case primaryWindow = "primary_window"
        case secondaryWindow = "secondary_window"
    }
}

typealias CodeReviewRateLimit = RateLimit

nonisolated struct LimitWindow: Codable {
    private static let longWindowThresholdSeconds = 24 * 60 * 60

    let usedPercent: Double
    let limitWindowSeconds: Int
    let resetAfterSeconds: Int
    let resetAt: Int64

    var isSessionWindow: Bool {
        limitWindowSeconds < Self.longWindowThresholdSeconds
    }

    var isWeeklyWindow: Bool {
        !isSessionWindow
    }

    var usageLimit: UsageLimit {
        UsageLimit(
            used: usedPercent,
            total: 100.0,
            resetTime: Date(timeIntervalSince1970: Double(resetAt)),
            windowSeconds: TimeInterval(limitWindowSeconds)
        )
    }

    /// The same window, carrying the cadence and name an extra pool needs.
    ///
    /// Separate from `usageLimit` so the plan's own session and weekly slots
    /// keep the shape they have always cached: those two are identified by the
    /// slot they occupy, and back-filling `periodKind` on them would change
    /// what `cliWindowKind` and the quota-guard filters report for windows this
    /// change is not about.
    func usageLimit(periodKind: UsageLimit.PeriodKind, label: String?) -> UsageLimit {
        UsageLimit(
            used: usedPercent,
            total: 100.0,
            resetTime: Date(timeIntervalSince1970: Double(resetAt)),
            windowSeconds: TimeInterval(limitWindowSeconds),
            periodKind: periodKind,
            label: label
        )
    }

    enum CodingKeys: String, CodingKey {
        case usedPercent = "used_percent"
        case limitWindowSeconds = "limit_window_seconds"
        case resetAfterSeconds = "reset_after_seconds"
        case resetAt = "reset_at"
    }
}

nonisolated struct Credits: Codable {
    /// `nil` when the key is absent from the payload *or* its value cannot be
    /// decoded as `Bool` (renamed field, retyped to a string/number). Neither
    /// case is evidence of `false` — collapsing them to `false` is exactly what
    /// made a decode failure read as "Extra usage: Off" (issue #536). Only an
    /// explicitly decoded `true`/`false` may answer these three questions.
    let hasCredits: Bool?
    let unlimited: Bool?
    let overageLimitReached: Bool?
    let balance: Double?
    let approxLocalMessages: Int?
    let approxCloudMessages: Int?

    enum CodingKeys: String, CodingKey {
        case hasCredits = "has_credits"
        case unlimited
        case overageLimitReached = "overage_limit_reached"
        case balance
        case approxLocalMessages = "approx_local_messages"
        case approxCloudMessages = "approx_cloud_messages"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        hasCredits = Self.decodeBool(container, forKey: .hasCredits)
        unlimited = Self.decodeBool(container, forKey: .unlimited)
        overageLimitReached = Self.decodeBool(container, forKey: .overageLimitReached)

        if let doubleBalance = try? container.decode(Double.self, forKey: .balance) {
            balance = doubleBalance
        } else if let stringBalance = try? container.decode(String.self, forKey: .balance) {
            // `Double("inf")` parses; a non-finite balance is no balance.
            balance = Double(stringBalance).flatMap { $0.isFinite ? $0 : nil }
        } else {
            balance = nil
        }

        approxLocalMessages = Self.decodeMessageEstimate(container, forKey: .approxLocalMessages)
        approxCloudMessages = Self.decodeMessageEstimate(container, forKey: .approxCloudMessages)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(hasCredits, forKey: .hasCredits)
        try container.encodeIfPresent(unlimited, forKey: .unlimited)
        try container.encodeIfPresent(overageLimitReached, forKey: .overageLimitReached)
        try container.encodeIfPresent(balance, forKey: .balance)
        try container.encodeIfPresent(approxLocalMessages, forKey: .approxLocalMessages)
        try container.encodeIfPresent(approxCloudMessages, forKey: .approxCloudMessages)
    }

    /// Decodes a boolean flag, returning `nil` — never `false` — when the key
    /// is absent or its value isn't a `Bool`. Mirrors `decodeMessageEstimate`'s
    /// "give up, don't guess" shape below.
    private static func decodeBool(
        _ container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) -> Bool? {
        try? container.decodeIfPresent(Bool.self, forKey: key)
    }

    private static func decodeMessageEstimate(
        _ container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) -> Int? {
        if let value = try? container.decode(Int.self, forKey: key) {
            return value
        }
        if let values = try? container.decode([Int].self, forKey: key) {
            return values.last ?? values.first
        }
        return nil
    }
}
