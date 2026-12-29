import Foundation
import MeterBarShared

// Public: part of the MeterBar library's API surface consumed by the
// meterbar CLI (`meterbar cost` reads the app's cached CostSummary).
nonisolated public struct TokenCost: Codable, Equatable, Identifiable, Sendable {
    public var id: String { provider.rawValue }

    public let provider: ServiceType
    public let inputTokens: Int
    public let outputTokens: Int
    public let cacheCreationTokens: Int
    public let cacheReadTokens: Int
    public let estimatedCostUSD: Double
    public let sessionCount: Int
    public let periodStart: Date
    public let periodEnd: Date
    public var modelBreakdowns: [TokenUsageBreakdown]
    public var originBreakdowns: [TokenUsageBreakdown]
    /// Per-project/worktree rollup (issue #270), derived from scanned session
    /// paths. Defaults to `[]` so existing call sites that don't group by
    /// project — and the CLI JSON fixture tests — see no shape change.
    public var projectBreakdowns: [TokenUsageBreakdown]
    /// Per-session rollup (issue #391). Additive: omitted from older caches.
    public var sessionBreakdowns: [TokenUsageBreakdown]

    public init(
        provider: ServiceType,
        inputTokens: Int,
        outputTokens: Int,
        cacheCreationTokens: Int,
        cacheReadTokens: Int,
        estimatedCostUSD: Double,
        sessionCount: Int,
        periodStart: Date,
        periodEnd: Date,
        modelBreakdowns: [TokenUsageBreakdown] = [],
        originBreakdowns: [TokenUsageBreakdown] = [],
        projectBreakdowns: [TokenUsageBreakdown] = [],
        sessionBreakdowns: [TokenUsageBreakdown] = []
    ) {
        self.provider = provider
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheCreationTokens = cacheCreationTokens
        self.cacheReadTokens = cacheReadTokens
        self.estimatedCostUSD = estimatedCostUSD
        self.sessionCount = sessionCount
        self.periodStart = periodStart
        self.periodEnd = periodEnd
        self.modelBreakdowns = modelBreakdowns
        self.originBreakdowns = originBreakdowns
        self.projectBreakdowns = projectBreakdowns
        self.sessionBreakdowns = sessionBreakdowns
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        provider = try container.decode(ServiceType.self, forKey: .provider)
        inputTokens = try container.decode(Int.self, forKey: .inputTokens)
        outputTokens = try container.decode(Int.self, forKey: .outputTokens)
        cacheCreationTokens = try container.decode(Int.self, forKey: .cacheCreationTokens)
        cacheReadTokens = try container.decode(Int.self, forKey: .cacheReadTokens)
        estimatedCostUSD = try container.decode(Double.self, forKey: .estimatedCostUSD)
        sessionCount = try container.decode(Int.self, forKey: .sessionCount)
        periodStart = try container.decode(Date.self, forKey: .periodStart)
        periodEnd = try container.decode(Date.self, forKey: .periodEnd)
        modelBreakdowns = try container.decodeIfPresent(
            [TokenUsageBreakdown].self,
            forKey: .modelBreakdowns
        ) ?? []
        originBreakdowns = try container.decodeIfPresent(
            [TokenUsageBreakdown].self,
            forKey: .originBreakdowns
        ) ?? []
        projectBreakdowns = try container.decodeIfPresent(
            [TokenUsageBreakdown].self,
            forKey: .projectBreakdowns
        ) ?? []
        sessionBreakdowns = try container.decodeIfPresent(
            [TokenUsageBreakdown].self,
            forKey: .sessionBreakdowns
        ) ?? []
    }

    // Saturating (issue #541): a persisted row can already carry a saturated
    // field from a corrupt scan (see `SafeAccumulate`) — a plain `+` here
    // would move the trap from log parsing to opening the Costs page, the
    // heatmap, or `meterbar cost --json`, every time the poisoned cache is
    // read back.
    public var totalTokens: Int {
        SafeAccumulate.sum([inputTokens, outputTokens, cacheCreationTokens, cacheReadTokens])
    }

    public var formattedCost: String {
        UsageFormat.cost(estimatedCostUSD)
    }

    public var formattedTokens: String {
        UsageFormat.groupedTokens(totalTokens)
    }
}

nonisolated public struct TokenUsageBreakdown: Codable, Equatable, Identifiable, Sendable {
    public var id: String { "\(provider.rawValue)-\(name)" }

    public let provider: ServiceType
    public let name: String
    public let inputTokens: Int
    public let outputTokens: Int
    public let cacheCreationTokens: Int
    public let cacheReadTokens: Int
    public let estimatedCostUSD: Double
    public let sessionCount: Int
    /// Nested per-model slice of this row's spend (issue #270). Populated
    /// only for project rollup rows, via `TokenUsageAggregator.makeProjectBreakdowns`;
    /// every other breakdown (model, origin) defaults to `[]` so existing
    /// call sites and the CLI JSON fixtures are unaffected.
    public let modelBreakdowns: [TokenUsageBreakdown]
    /// Nested per-session slice of this row's spend (issue #391). Populated
    /// for project rollup rows; session rows themselves leave this empty and
    /// put their models in `modelBreakdowns`.
    public let sessionBreakdowns: [TokenUsageBreakdown]

    public init(
        provider: ServiceType,
        name: String,
        inputTokens: Int,
        outputTokens: Int,
        cacheCreationTokens: Int,
        cacheReadTokens: Int,
        estimatedCostUSD: Double,
        sessionCount: Int,
        modelBreakdowns: [TokenUsageBreakdown] = [],
        sessionBreakdowns: [TokenUsageBreakdown] = []
    ) {
        self.provider = provider
        self.name = name
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheCreationTokens = cacheCreationTokens
        self.cacheReadTokens = cacheReadTokens
        self.estimatedCostUSD = estimatedCostUSD
        self.sessionCount = sessionCount
        self.modelBreakdowns = modelBreakdowns
        self.sessionBreakdowns = sessionBreakdowns
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        provider = try container.decode(ServiceType.self, forKey: .provider)
        name = try container.decode(String.self, forKey: .name)
        inputTokens = try container.decode(Int.self, forKey: .inputTokens)
        outputTokens = try container.decode(Int.self, forKey: .outputTokens)
        cacheCreationTokens = try container.decode(Int.self, forKey: .cacheCreationTokens)
        cacheReadTokens = try container.decode(Int.self, forKey: .cacheReadTokens)
        estimatedCostUSD = try container.decode(Double.self, forKey: .estimatedCostUSD)
        sessionCount = try container.decode(Int.self, forKey: .sessionCount)
        modelBreakdowns = try container.decodeIfPresent(
            [TokenUsageBreakdown].self,
            forKey: .modelBreakdowns
        ) ?? []
        sessionBreakdowns = try container.decodeIfPresent(
            [TokenUsageBreakdown].self,
            forKey: .sessionBreakdowns
        ) ?? []
    }

    // Saturating (issue #541) — see `TokenCost.totalTokens`.
    public var totalTokens: Int {
        SafeAccumulate.sum([inputTokens, outputTokens, cacheCreationTokens, cacheReadTokens])
    }

    /// Sum of the raw components as `Double`, for layout and ratio math only
    /// (issue #591). `totalTokens` saturates at `Int.max`, so rows whose
    /// components overflow by different amounts read back identical; this
    /// keeps their real relative size. Never display it.
    var rawTotalTokens: Double {
        SafeAccumulate.sumAsDouble([inputTokens, outputTokens, cacheCreationTokens, cacheReadTokens])
    }

    public var formattedCost: String {
        UsageFormat.cost(estimatedCostUSD)
    }

    public var formattedTokens: String {
        UsageFormat.groupedTokens(totalTokens)
    }
}

nonisolated public struct DailyTokenUsage: Codable, Equatable, Identifiable, Sendable {
    public var id: String { "\(provider.rawValue)-\(Self.dayFormatter.string(from: date))" }

    public let date: Date
    public let provider: ServiceType
    public let inputTokens: Int
    public let outputTokens: Int
    public let cacheCreationTokens: Int
    /// `false` only for cache rows decoded from a schema that did not persist
    /// daily cache-creation tokens. The zero value on such a row is a decoding
    /// fallback, not an observed zero, and must never be published to iCloud.
    public let cacheCreationTokensAreAuthoritative: Bool
    public let cacheReadTokens: Int
    public let estimatedCostUSD: Double
    /// Day × model attribution from the v2 cost cache. `nil` means the row
    /// came from a v1 cache that predates attribution; an empty array means a
    /// v2 scan ran but had no model rows.
    public let modelBreakdowns: [TokenUsageBreakdown]?
    /// Day × project attribution, including each project's model slice.
    /// Project names have already passed through `CostProjectAttribution`;
    /// raw paths are never persisted here.
    public let projectBreakdowns: [TokenUsageBreakdown]?
    /// Day × session attribution nested under each project (issue #391).
    /// `nil` means the row predates session rows; an empty array means a
    /// scan ran but found none.
    public let sessionBreakdowns: [TokenUsageBreakdown]?

    /// Whether the row carries every field current scans write. Rows from older
    /// caches do not, and need a rescan to be backfilled.
    var hasCurrentFormat: Bool {
        cacheCreationTokensAreAuthoritative
            && modelBreakdowns != nil
            && projectBreakdowns != nil
            && sessionBreakdowns != nil
    }

    public init(
        date: Date,
        provider: ServiceType,
        inputTokens: Int,
        outputTokens: Int,
        cacheCreationTokens: Int = 0,
        cacheCreationTokensAreAuthoritative: Bool = true,
        cacheReadTokens: Int,
        estimatedCostUSD: Double,
        modelBreakdowns: [TokenUsageBreakdown]? = nil,
        projectBreakdowns: [TokenUsageBreakdown]? = nil,
        sessionBreakdowns: [TokenUsageBreakdown]? = nil
    ) {
        self.date = date
        self.provider = provider
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheCreationTokens = cacheCreationTokens
        self.cacheCreationTokensAreAuthoritative = cacheCreationTokensAreAuthoritative
        self.cacheReadTokens = cacheReadTokens
        self.estimatedCostUSD = estimatedCostUSD
        self.modelBreakdowns = modelBreakdowns
        self.projectBreakdowns = projectBreakdowns
        self.sessionBreakdowns = sessionBreakdowns
    }

    // Saturating (issue #541) — see `TokenCost.totalTokens`.
    public var totalTokens: Int {
        SafeAccumulate.sum([inputTokens, outputTokens, cacheCreationTokens, cacheReadTokens])
    }

    /// Sum of the raw components as `Double`, for layout and ratio math only
    /// (issue #591). `totalTokens` saturates at `Int.max`, so rows whose
    /// components overflow by different amounts read back identical; this
    /// keeps their real relative size. Never display it.
    var rawTotalTokens: Double {
        SafeAccumulate.sumAsDouble([inputTokens, outputTokens, cacheCreationTokens, cacheReadTokens])
    }

    private enum CodingKeys: String, CodingKey {
        case date
        case provider
        case inputTokens
        case outputTokens
        case cacheCreationTokens
        case cacheCreationTokensAreAuthoritative
        case cacheReadTokens
        case estimatedCostUSD
        case modelBreakdowns
        case projectBreakdowns
        case sessionBreakdowns
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        date = try container.decode(Date.self, forKey: .date)
        provider = try container.decode(ServiceType.self, forKey: .provider)
        inputTokens = try container.decode(Int.self, forKey: .inputTokens)
        outputTokens = try container.decode(Int.self, forKey: .outputTokens)
        let containsCacheCreationTokens = container.contains(.cacheCreationTokens)
        cacheCreationTokens = try container.decodeIfPresent(Int.self, forKey: .cacheCreationTokens) ?? 0
        let explicitCacheCreationAuthority = try container.decodeIfPresent(
            Bool.self,
            forKey: .cacheCreationTokensAreAuthoritative
        )
        cacheCreationTokensAreAuthoritative = containsCacheCreationTokens
            && (explicitCacheCreationAuthority ?? true)
        cacheReadTokens = try container.decode(Int.self, forKey: .cacheReadTokens)
        estimatedCostUSD = try container.decode(Double.self, forKey: .estimatedCostUSD)
        modelBreakdowns = try container.decodeIfPresent(
            [TokenUsageBreakdown].self,
            forKey: .modelBreakdowns
        )
        projectBreakdowns = try container.decodeIfPresent(
            [TokenUsageBreakdown].self,
            forKey: .projectBreakdowns
        )
        sessionBreakdowns = try container.decodeIfPresent(
            [TokenUsageBreakdown].self,
            forKey: .sessionBreakdowns
        )
    }

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
}

nonisolated extension DailyTokenUsage {
    /// The row's calendar day expressed on `calendar`: the same year, month and
    /// day *as its provider dated it*, placed at local midnight. A UTC-keyed
    /// OpenRouter row for the 29th stays on the 29th for a viewer in Los
    /// Angeles instead of sliding onto the evening of the 28th, which is what
    /// `calendar.startOfDay(for: date)` would do to it.
    func day(on calendar: Calendar) -> Date {
        let boundary = provider.dailyUsageDayBoundary.calendar(local: calendar)
        guard boundary.timeZone != calendar.timeZone else { return calendar.startOfDay(for: date) }
        let parts = boundary.dateComponents([.year, .month, .day], from: date)
        guard let placed = calendar.date(from: parts) else { return calendar.startOfDay(for: date) }
        return calendar.startOfDay(for: placed)
    }
}

/// One provider's token usage inside a local calendar-hour bucket.
///
/// Hourly rows intentionally stop at the same aggregate shape as daily rows:
/// the seven-day activity heatmap needs provider totals, not model or project
/// attribution. `date` is always the start of the represented local hour.
nonisolated public struct HourlyTokenUsage: Codable, Equatable, Identifiable, Sendable {
    public var id: String { "\(provider.rawValue)-\(date.timeIntervalSinceReferenceDate)" }

    public let date: Date
    public let provider: ServiceType
    public let inputTokens: Int
    public let outputTokens: Int
    public let cacheReadTokens: Int
    public let estimatedCostUSD: Double

    public init(
        date: Date,
        provider: ServiceType,
        inputTokens: Int,
        outputTokens: Int,
        cacheReadTokens: Int,
        estimatedCostUSD: Double
    ) {
        self.date = date
        self.provider = provider
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.estimatedCostUSD = estimatedCostUSD
    }

    // Saturating (issue #541) — see `TokenCost.totalTokens`.
    public var totalTokens: Int {
        SafeAccumulate.sum([inputTokens, outputTokens, cacheReadTokens])
    }
}

nonisolated public struct LifetimeProviderCost: Codable, Identifiable, Equatable, Sendable {
    public var id: String { provider.rawValue }

    public let provider: ServiceType
    public let estimatedCostUSD: Double
    public let firstTrackedDate: Date
    public let lastTrackedDate: Date

    public init(
        provider: ServiceType,
        estimatedCostUSD: Double,
        firstTrackedDate: Date,
        lastTrackedDate: Date
    ) {
        self.provider = provider
        self.estimatedCostUSD = estimatedCostUSD
        self.firstTrackedDate = firstTrackedDate
        self.lastTrackedDate = lastTrackedDate
    }

    public var formattedCost: String {
        UsageFormat.cost(estimatedCostUSD)
    }
}

/// A complete, point-in-time total over every billable local session currently
/// available to CostTracker. Each scan replaces this snapshot instead of
/// merging with the previous cache, so overlapping or repeated scans cannot
/// inflate the lifetime total.
nonisolated public struct LifetimeCostSummary: Codable, Equatable, Sendable {
    public let providers: [LifetimeProviderCost]
    public let totalCostUSD: Double
    public let firstTrackedDate: Date?
    public let lastTrackedDate: Date?

    public init(costs: [TokenCost]) {
        var byProvider: [ServiceType: LifetimeProviderCost] = [:]

        for cost in costs where cost.estimatedCostUSD > 0 {
            let existing = byProvider[cost.provider]
            byProvider[cost.provider] = LifetimeProviderCost(
                provider: cost.provider,
                estimatedCostUSD: (existing?.estimatedCostUSD ?? 0) + cost.estimatedCostUSD,
                firstTrackedDate: min(existing?.firstTrackedDate ?? cost.periodStart, cost.periodStart),
                lastTrackedDate: max(existing?.lastTrackedDate ?? cost.periodEnd, cost.periodEnd)
            )
        }

        self.init(providers: byProvider.values.sorted { $0.provider.rawValue < $1.provider.rawValue })
    }

    private init(providers: [LifetimeProviderCost]) {
        self.providers = providers
        totalCostUSD = providers.reduce(0) { $0 + $1.estimatedCostUSD }
        firstTrackedDate = providers.map(\.firstTrackedDate).min()
        lastTrackedDate = providers.map(\.lastTrackedDate).max()
    }

    public var hasBillableHistory: Bool {
        !providers.isEmpty && totalCostUSD > 0
    }

    public var formattedTotalCost: String {
        UsageFormat.cost(totalCostUSD)
    }

    public func filtered(to enabledServices: Set<ServiceType>) -> LifetimeCostSummary {
        LifetimeCostSummary(providers: providers.filter { enabledServices.contains($0.provider) })
    }
}

/// Which calendar a provider's `DailyTokenUsage.date` values are keyed in.
///
/// `DailyTokenUsage` itself carries no boundary marker — only `ProviderUsageLedgerEntry`
/// does, and `CostSummary` no longer has the ledger by the time it is windowing
/// cached rows. OpenRouter is the one provider whose dollar rows come from
/// `ProviderUsageCostBuilder`, which buckets them in UTC to match `usage_daily`'s
/// own boundary (see `ProviderUsageDayBoundary`); every log-scanning provider
/// dates its rows in the calendar the scan ran in. Cursor never reaches
/// `dailyUsage` at all — it is denominated in requests, not dollars, and
/// `ProviderUsageLedger.dailyUSDSeries` is the guard between the two.
nonisolated extension ServiceType {
    var dailyUsageDayBoundary: ProviderUsageDayBoundary {
        switch self {
        case .openRouter,
             .githubCopilot: return .utc
        case .claudeCode, .codexCli, .xai, .kimiCode, .zaiCodingPlan, .museCode, .museApp,
             .claudePlatform, .antigravity: return .local
        }
    }
}

/// Sums persisted day-level attribution without repricing it. Daily rows
/// already carry the exact model-aware estimated cost produced by the scan, so
/// recomputing from provider defaults here could drift from the provider total.
nonisolated enum TokenUsageBreakdownAggregation {
    static func merge(_ rows: [TokenUsageBreakdown]) -> [TokenUsageBreakdown] {
        var byName: [String: TokenUsageBreakdown] = [:]

        // Saturating (issue #568): a persisted breakdown row can already carry
        // a saturated field from an earlier corrupt scan, and this merge runs
        // every time cached daily attribution is windowed — a plain `+` would
        // trap on the very next row that shares a name with a poisoned one.
        for row in rows {
            let existing = byName[row.name]
            byName[row.name] = TokenUsageBreakdown(
                provider: row.provider,
                name: row.name,
                inputTokens: SafeAccumulate.add(existing?.inputTokens ?? 0, row.inputTokens),
                outputTokens: SafeAccumulate.add(existing?.outputTokens ?? 0, row.outputTokens),
                cacheCreationTokens: SafeAccumulate.add(existing?.cacheCreationTokens ?? 0, row.cacheCreationTokens),
                cacheReadTokens: SafeAccumulate.add(existing?.cacheReadTokens ?? 0, row.cacheReadTokens),
                estimatedCostUSD: (existing?.estimatedCostUSD ?? 0) + row.estimatedCostUSD,
                sessionCount: SafeAccumulate.add(existing?.sessionCount ?? 0, row.sessionCount),
                modelBreakdowns: merge((existing?.modelBreakdowns ?? []) + row.modelBreakdowns),
                sessionBreakdowns: merge((existing?.sessionBreakdowns ?? []) + row.sessionBreakdowns)
            )
        }

        return byName.values.sorted { lhs, rhs in
            if lhs.estimatedCostUSD == rhs.estimatedCostUSD {
                return lhs.totalTokens > rhs.totalTokens
            }
            return lhs.estimatedCostUSD > rhs.estimatedCostUSD
        }
    }
}
