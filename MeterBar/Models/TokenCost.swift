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
    fileprivate var dailyUsageDayBoundary: ProviderUsageDayBoundary {
        switch self {
        case .openRouter,
             .githubCopilot: return .utc
        case .claudeCode, .codexCli, .xai, .kimiCode, .zaiCodingPlan, .museCode,
             .claudePlatform, .antigravity: return .local
        }
    }
}

nonisolated public struct CostSummary: Codable, Equatable, Sendable {
    enum LocalScanCompletion: String, Codable, Sendable {
        case complete
        case incomplete
    }

    /// A provider whose logs the scan could not all get to, and which totals
    /// this summary shows for it.
    struct IncompleteListing: Codable, Equatable, Sendable {
        enum Totals: String, Codable, Sendable {
            /// Carried over from the last scan that saw every log.
            case lastComplete
            /// Only what was still readable, because no earlier complete total
            /// existed. Never to be used as one.
            case partial
        }

        let provider: ServiceType
        let totals: Totals
    }

    public let costs: [TokenCost]
    public let totalCostUSD: Double
    public let totalTokens: Int
    public let periodDays: Int
    public let dailyUsage: [DailyTokenUsage]
    /// Provider rows for the trailing seven calendar days, bucketed at each
    /// local hour start. Optional so caches written before issue #372 decode.
    public let hourlyUsage: [HourlyTokenUsage]?
    public let lifetime: LifetimeCostSummary?
    /// Which dated rate entries actually priced this scan, and how many events
    /// predated the table (issue #339). Optional so summaries cached by builds
    /// that predate dated pricing still decode; readers fall back to
    /// `ModelPricing.tableProvenance`.
    public let pricing: PricingProvenance?
    /// Nil identifies summaries written before scan provenance existed or
    /// constructed outside `CostSummaryScan`. A completed empty scan needs an
    /// explicit positive marker so it does not trigger another full scan.
    private(set) var localScanCompletion: LocalScanCompletion?
    /// Optional so summaries cached before issue #724 decode. Separate from
    /// `localScanCompletion`: the scan finished, and running it again would not
    /// open a locked folder.
    private var incompleteListingRecords: [IncompleteListing]?

    var incompleteListings: [IncompleteListing] { incompleteListingRecords ?? [] }

    public init(
        costs: [TokenCost],
        totalCostUSD: Double,
        totalTokens: Int,
        periodDays: Int,
        dailyUsage: [DailyTokenUsage] = [],
        hourlyUsage: [HourlyTokenUsage]? = nil,
        lifetime: LifetimeCostSummary? = nil,
        pricing: PricingProvenance? = nil
    ) {
        self.costs = costs
        self.totalCostUSD = totalCostUSD
        self.totalTokens = totalTokens
        self.periodDays = periodDays
        self.dailyUsage = dailyUsage
        self.hourlyUsage = hourlyUsage
        self.lifetime = lifetime
        self.pricing = pricing
        localScanCompletion = nil
    }

    public var formattedTotalCost: String {
        UsageFormat.cost(totalCostUSD)
    }

    public var averageDailyCost: Double {
        guard periodDays > 0 else { return 0 }
        return totalCostUSD / Double(periodDays)
    }

    public var formattedDailyCost: String {
        "\(UsageFormat.cost(averageDailyCost))/day"
    }

    /// A legacy zero is not evidence. CloudKit publication must first replace
    /// every such row with a completed local scan.
    var hasAuthoritativeDailyCacheCreationTokens: Bool {
        dailyUsage.allSatisfy(\.cacheCreationTokensAreAuthoritative)
    }

    /// Cached history can bypass publication preparation only when it contains
    /// actual daily coverage and every row carries the current token schema.
    /// An empty array needs a completed scan because `allSatisfy` is vacuously
    /// true and cannot distinguish "no usage" from "no cached daily history."
    var hasAuthoritativeICloudDailyCoverage: Bool {
        switch localScanCompletion {
        case .complete:
            hasAuthoritativeDailyCacheCreationTokens
        case .incomplete:
            false
        case nil:
            !dailyUsage.isEmpty && hasAuthoritativeDailyCacheCreationTokens
        }
    }

    func recordingLocalScanCompletion(_ isComplete: Bool) -> CostSummary {
        var copy = self
        copy.localScanCompletion = isComplete ? .complete : .incomplete
        return copy
    }

    func recordingIncompleteListings(_ listings: [IncompleteListing]) -> CostSummary {
        var copy = self
        copy.incompleteListingRecords = listings.isEmpty ? nil : listings
        return copy
    }

    /// How long a scan may go without disk evidence before the "already
    /// scanned" gate below treats it as possibly stale (issue #517). Applies
    /// only when `newTranscriptsSinceLastScan` is `nil` — an enabled
    /// provider's root could not be walked, so time is the only signal left.
    /// Long enough that a healthy walk (the common case) is what actually
    /// drives the gate; short enough that a broken root does not pin a frozen
    /// sparkline for the rest of the day.
    static let staleWithoutEvidenceInterval: TimeInterval = 15 * 60

    /// Whether a scan from `lastScanDate` still describes the corpus.
    ///
    /// Replaces a `startOfDay(lastScanDate) >= startOfDay(now)` comparison:
    /// "a scan ran today" is not the same claim as "the cache is current," and
    /// treating it as one froze the daily-usage sparkline for the rest of the
    /// day after the first scan (issue #517). `newTranscriptsSinceLastScan` is
    /// the real answer — evidence from walking the enabled providers' roots
    /// for files modified after `lastScanDate`, computed once by the caller
    /// (see `CostScanFreshnessProbe`) and threaded through every `needsMissing*`
    /// check below. `nil` means that walk could not tell (an unreadable root),
    /// so this falls back to `staleWithoutEvidenceInterval`.
    private static func isCacheStillCurrent(
        lastScanDate: Date,
        newTranscriptsSinceLastScan: Bool?,
        now: Date
    ) -> Bool {
        switch newTranscriptsSinceLastScan {
        case .some(true):
            false
        case .some(false):
            true
        case nil:
            now.timeIntervalSince(lastScanDate) <= staleWithoutEvidenceInterval
        }
    }

    /// Whether the cached summary is missing daily rows inside the visible window
    /// and should be quietly backfilled. Returns `false` while the cache is still
    /// current per `isCacheStillCurrent` (a genuinely quiet stretch shouldn't
    /// trigger constant rescans), but `true` for legacy caches that have
    /// costs/tokens yet no daily rows.
    func needsMissingDailyUsageRefresh(
        days: Int,
        lastScanDate: Date?,
        newTranscriptsSinceLastScan: Bool? = nil,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Bool {
        guard !costs.isEmpty, totalTokens > 0 else { return false }
        guard !dailyUsage.isEmpty else { return true }
        guard dailyUsage.allSatisfy(\.hasCurrentFormat) else { return true }

        if let lastScanDate,
           Self.isCacheStillCurrent(
               lastScanDate: lastScanDate,
               newTranscriptsSinceLastScan: newTranscriptsSinceLastScan,
               now: now
           ) {
            return false
        }

        let today = calendar.startOfDay(for: now)
        let daysToCheck = max(1, days)
        let startDate = CalendarDayStep.day(today, offsetBy: -(daysToCheck - 1), calendar: calendar)
        let populatedDays = Set(dailyUsage.compactMap { usage -> Date? in
            let day = calendar.startOfDay(for: usage.date)
            guard day >= startDate, day <= today else { return nil }
            return day
        })

        return populatedDays.count < daysToCheck
    }

    /// Whether a cache that should cover the seven-day activity window still
    /// predates hourly rows. A still-current cache is authoritative even when
    /// it found no hourly usage, preventing an empty week from rescanning on
    /// every Costs-page appearance.
    func needsMissingHourlyUsageRefresh(
        lastScanDate: Date?,
        newTranscriptsSinceLastScan: Bool? = nil,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Bool {
        guard !costs.isEmpty, totalTokens > 0, periodDays >= 7 else { return false }

        if let lastScanDate,
           Self.isCacheStillCurrent(
               lastScanDate: lastScanDate,
               newTranscriptsSinceLastScan: newTranscriptsSinceLastScan,
               now: now
           ) {
            return false
        }

        return hourlyUsage?.isEmpty != false
    }

    /// True when an enabled local-log provider has no row in this cache.
    ///
    /// Adding Grok (or any later log scanner) must not wait for the user to
    /// open Costs and hit Scan. A Claude/Codex-only cache can look complete
    /// to `needsMissingDailyUsageRefresh` while the popover sparkline for the
    /// new provider stays empty. A still-current cache stays authoritative so
    /// a provider with genuinely no logs does not rescan on every hover.
    func needsMissingEnabledProviderRefresh(
        enabledServices: Set<ServiceType>,
        lastScanDate: Date?,
        newTranscriptsSinceLastScan: Bool? = nil,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Bool {
        let enabledScanServices = Set(
            CostScanProvider.allCases
                .map(\.service)
                .filter(enabledServices.contains)
        )
        guard !enabledScanServices.isEmpty else { return false }

        if let lastScanDate,
           Self.isCacheStillCurrent(
               lastScanDate: lastScanDate,
               newTranscriptsSinceLastScan: newTranscriptsSinceLastScan,
               now: now
           ) {
            return false
        }

        let present = Set(costs.map(\.provider))
        return enabledScanServices.contains { !present.contains($0) }
    }

    /// Whether to check again for logs an earlier scan could not list.
    ///
    /// A folder that becomes readable again can hold only old files, so a
    /// freshness probe that finds nothing new does not prove it is still locked.
    /// Time decides instead, at the interval used for any root that cannot
    /// vouch for itself.
    func needsIncompleteListingRefresh(
        lastScanDate: Date?,
        newTranscriptsSinceLastScan: Bool? = nil,
        now: Date = Date()
    ) -> Bool {
        guard !incompleteListings.isEmpty else { return false }
        guard let lastScanDate else { return true }
        return !Self.isCacheStillCurrent(
            lastScanDate: lastScanDate,
            newTranscriptsSinceLastScan: newTranscriptsSinceLastScan == true ? true : nil,
            now: now
        )
    }

    /// The cached daily rows inside the last `days` calendar days (inclusive of
    /// today), each judged in *its own* provider's day boundary rather than
    /// necessarily `calendar` (issue #543). Re-normalizing a UTC-keyed row
    /// through the local `calendar.startOfDay` compares two different absolute
    /// instants for "the same" calendar day: west of UTC that pushes the row's
    /// day number backward by one, and on the 1st of the month that is enough
    /// to drop it out of a month-to-date window entirely, reading $0.00 for the
    /// whole day. `ProviderDailyUsageSeries` avoids this by windowing each
    /// provider against a `today`/`start` recomputed in its own boundary
    /// calendar from the same `now` instant rather than the local one; this
    /// mirrors that per-row instead of per-series.
    ///
    /// Shared by `dailyCostWindow` and the Usage page's `UsageReport`, so the
    /// page's headline, chart and tables can never disagree about which rows
    /// belong to the selected window.
    func dailyRows(
        lastDays days: Int,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [DailyTokenUsage] {
        let requestedDays = max(1, days)
        return dailyUsage.filter { row in
            let boundaryCalendar = row.provider.dailyUsageDayBoundary.calendar(local: calendar)
            let boundaryToday = boundaryCalendar.startOfDay(for: now)
            let boundaryStart = CalendarDayStep.day(
                boundaryToday,
                offsetBy: -(requestedDays - 1),
                calendar: boundaryCalendar
            )
            let day = boundaryCalendar.startOfDay(for: row.date)
            return day >= boundaryStart && day <= boundaryToday
        }
    }

    /// Aggregates the cached daily rows into per-provider totals over the last
    /// `days` calendar days (inclusive of today). Pure and rescan-free: it reads
    /// only `dailyUsage`. Those rows now retain cache-creation tokens, but the
    /// version-1 `ProviderDailyTotal` CLI boundary deliberately continues to
    /// expose input/output/cache-read tokens and cost only. Session counts and
    /// cache-creation tokens therefore remain absent from windowed CLI output.
    /// Powers `meterbar cost --days N` (issue #26).
    ///
    /// `coveredDays` is bounded by the last scan window (`periodDays`) *and* the
    /// actual span of cached daily rows (earliest row → today). `periodDays`
    /// alone is just the requested scan width — a fresh install scanned with
    /// `days: 30` but holding 2 real days of rows must still report 2, not 30,
    /// so callers can surface under-coverage rather than imply a full window.
    public func dailyCostWindow(
        lastDays days: Int,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> DailyCostWindow {
        let requestedDays = max(1, days)
        let today = calendar.startOfDay(for: now)

        let windowRows = dailyRows(lastDays: requestedDays, now: now, calendar: calendar)

        let providers = Dictionary(grouping: windowRows, by: \.provider)
            .map { provider, rows in
                let hasCompleteModels = rows.allSatisfy { $0.modelBreakdowns != nil }
                let hasCompleteProjects = rows.allSatisfy { $0.projectBreakdowns != nil }
                let hasCompleteSessions = rows.allSatisfy { $0.sessionBreakdowns != nil }
                return ProviderDailyTotal(
                    provider: provider,
                    // Saturating (issue #568): each row's own token fields can
                    // already be saturated from an earlier fold, so a plain
                    // `reduce(0, +)` across many days would trap here instead.
                    inputTokens: SafeAccumulate.sum(rows.map(\.inputTokens)),
                    outputTokens: SafeAccumulate.sum(rows.map(\.outputTokens)),
                    cacheReadTokens: SafeAccumulate.sum(rows.map(\.cacheReadTokens)),
                    estimatedCostUSD: rows.reduce(0) { $0 + $1.estimatedCostUSD },
                    modelBreakdowns: hasCompleteModels
                        ? TokenUsageBreakdownAggregation.merge(rows.flatMap { $0.modelBreakdowns ?? [] })
                        : nil,
                    projectBreakdowns: hasCompleteProjects
                        ? TokenUsageBreakdownAggregation.merge(rows.flatMap { $0.projectBreakdowns ?? [] })
                        : nil,
                    sessionBreakdowns: hasCompleteSessions
                        ? TokenUsageBreakdownAggregation.merge(rows.flatMap { $0.sessionBreakdowns ?? [] })
                        : nil
                )
            }
            .sorted { $0.provider.rawValue < $1.provider.rawValue }

        // Days the cache demonstrably spans: earliest daily row through today,
        // inclusive. Zero-usage days inside that span carry no row, so this is
        // a conservative lower bound — better a spurious "only N days" notice
        // than silently presenting 2 days of data as a 30-day total. Each row's
        // own boundary calendar decides its day, matching the window filter
        // above; the upper bound stays the local `today` — this is a coverage
        // estimate across every provider at once, not a single provider's window.
        let cachedSpanDays: Int
        let pastDays = dailyUsage
            .map { row in row.provider.dailyUsageDayBoundary.calendar(local: calendar).startOfDay(for: row.date) }
            .filter { $0 <= today }
        if let earliestDay = pastDays.min() {
            let dayGap = calendar.dateComponents([.day], from: earliestDay, to: today).day ?? 0
            cachedSpanDays = max(0, dayGap) + 1
        } else {
            cachedSpanDays = 0
        }

        // Cache-creation tokens are retained on every current daily row, but
        // `ProviderDailyTotal.totalTokens` deliberately omits them to preserve
        // the published version-1 windowed CLI DTO shape (issue #544). A caller
        // that wants "the same total-tokens definition as the unwindowed 30-day
        // card" — the dashboard headline, not the CLI — reads this field instead.
        let totalTokensIncludingCacheCreation = SafeAccumulate.sum(windowRows.map(\.totalTokens))

        return DailyCostWindow(
            requestedDays: requestedDays,
            coveredDays: min(requestedDays, min(periodDays, cachedSpanDays)),
            providers: providers,
            totalCostUSD: providers.reduce(0) { $0 + $1.estimatedCostUSD },
            // Saturating (issue #568): each provider's own `totalTokens` can
            // already be saturated (see `ProviderDailyTotal.totalTokens`
            // above), so summing several providers with a plain `+` traps.
            totalTokens: SafeAccumulate.sum(providers.map(\.totalTokens)),
            totalTokensIncludingCacheCreation: totalTokensIncludingCacheCreation
        )
    }

    /// Calendar month-to-date window (issue #270): the 1st of `now`'s local
    /// month through `now`, inclusive. A month-to-date span is exactly a
    /// "last N days" window where N is the day-count since the 1st, so this
    /// delegates straight to `dailyCostWindow` instead of duplicating its
    /// filtering/aggregation/truncation logic. `now`/`calendar` are read
    /// fresh on every call — never cached — so the window rolls over at
    /// midnight on the 1st without a restart or rescan.
    public func monthToDateCostWindow(
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> DailyCostWindow {
        let today = calendar.startOfDay(for: now)
        let monthStart = CostWindow.startOfCurrentMonth(now: now, calendar: calendar)
        let daysElapsed = (calendar.dateComponents([.day], from: monthStart, to: today).day ?? 0) + 1
        return dailyCostWindow(lastDays: daysElapsed, now: now, calendar: calendar)
    }

    public func filtered(to enabledServices: Set<ServiceType>) -> CostSummary {
        let visibleCosts = costs.filter { enabledServices.contains($0.provider) }
        let visibleDailyUsage = dailyUsage.filter { enabledServices.contains($0.provider) }
        let visibleHourlyUsage = hourlyUsage?.filter { enabledServices.contains($0.provider) }

        var filtered = CostSummary(
            costs: visibleCosts,
            totalCostUSD: visibleCosts.reduce(0) { $0 + $1.estimatedCostUSD },
            // Saturating (issue #568): each cost's own `totalTokens` can
            // already be saturated, so filtering must not re-trap on it.
            totalTokens: SafeAccumulate.sum(visibleCosts.map(\.totalTokens)),
            periodDays: periodDays,
            dailyUsage: visibleDailyUsage,
            hourlyUsage: visibleHourlyUsage,
            lifetime: lifetime?.filtered(to: enabledServices),
            // Provenance describes which rate entries priced the scan, not a
            // provider subset, so it is forwarded unfiltered. Dropping it here
            // would strand every dashboard consumer — they all filter first —
            // on `ModelPricing.tableProvenance`'s static date (issue #339).
            pricing: pricing
        )
        filtered.localScanCompletion = localScanCompletion
        return filtered.recordingIncompleteListings(
            incompleteListings.filter { enabledServices.contains($0.provider) }
        )
    }
}

/// Per-provider token/cost totals summed over a day window (see
/// `CostSummary.dailyCostWindow`). Public: part of the `meterbar cost --days`
/// output surface.
nonisolated public struct ProviderDailyTotal: Codable, Sendable, Identifiable {
    public var id: String { provider.rawValue }

    public let provider: ServiceType
    public let inputTokens: Int
    public let outputTokens: Int
    public let cacheReadTokens: Int
    public let estimatedCostUSD: Double
    /// `nil` when any included row predates cache v2; otherwise the model
    /// rollup over exactly the same days as this provider total.
    public let modelBreakdowns: [TokenUsageBreakdown]?
    /// `nil` when any included row predates cache v2; otherwise the project
    /// rollup (with nested models) over exactly the same days.
    public let projectBreakdowns: [TokenUsageBreakdown]?
    /// `nil` when any included row predates session attribution; otherwise the
    /// session rollup over exactly the same days (issue #391).
    public let sessionBreakdowns: [TokenUsageBreakdown]?

    public init(
        provider: ServiceType,
        inputTokens: Int,
        outputTokens: Int,
        cacheReadTokens: Int,
        estimatedCostUSD: Double,
        modelBreakdowns: [TokenUsageBreakdown]? = nil,
        projectBreakdowns: [TokenUsageBreakdown]? = nil,
        sessionBreakdowns: [TokenUsageBreakdown]? = nil
    ) {
        self.provider = provider
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.estimatedCostUSD = estimatedCostUSD
        self.modelBreakdowns = modelBreakdowns
        self.projectBreakdowns = projectBreakdowns
        self.sessionBreakdowns = sessionBreakdowns
    }

    /// The version-1 windowed CLI DTO deliberately omits cache-creation tokens,
    /// even though its source daily rows now retain them. Keep this sum aligned
    /// with that published compatibility boundary.
    ///
    /// Saturating (issue #568, follow-up to #541): each field is already a
    /// `SafeAccumulate`-folded sum of many daily rows and can independently
    /// sit at `Int.max`, so a plain `+` combining two of them here would trap
    /// on the very next read of a windowed CLI total.
    public var totalTokens: Int {
        SafeAccumulate.sum([inputTokens, outputTokens, cacheReadTokens])
    }

    public var formattedCost: String {
        UsageFormat.cost(estimatedCostUSD)
    }
}

/// Result of windowing the cached daily cost rows to the last N days
/// (`CostSummary.dailyCostWindow`). The CLI's `--days N --json` DTO
/// (`CostCLIJSONResponse`) reads `totalTokens` from this type explicitly rather
/// than encoding it directly, so `totalTokensIncludingCacheCreation` below
/// never reaches the published v1 JSON shape.
nonisolated public struct DailyCostWindow: Codable, Sendable {
    /// Days requested via `--days N` (clamped to ≥ 1).
    public let requestedDays: Int
    /// Days the cache can actually cover: the requested window clamped to both
    /// the last scan width (`periodDays`) and the real span of cached daily rows.
    public let coveredDays: Int
    /// Per-provider totals over the window, sorted by provider raw value.
    public let providers: [ProviderDailyTotal]
    public let totalCostUSD: Double
    /// Sum of `providers`' `totalTokens`, which — matching the published v1 CLI
    /// shape — omits cache-creation tokens. Not the dashboard headline metric;
    /// see `totalTokensIncludingCacheCreation`.
    public let totalTokens: Int
    /// The same total, but denominated the way the unwindowed (30-day) card's
    /// `CostSummary.totalTokens` is: input + output + cache-creation +
    /// cache-read. Switching the Costs page between 7-day/30-day/Month-to-Date
    /// used to change what "Tokens" meant — the 30-day card included
    /// cache-creation and the windowed ones silently didn't — dropping a
    /// cache-heavy user's headline by an order of magnitude on tap (issue
    /// #544). The dashboard headline reads this field for every window so the
    /// number means the same thing regardless of which one is selected;
    /// `totalTokens` keeps its narrower, already-published meaning for the CLI.
    public let totalTokensIncludingCacheCreation: Int

    public init(
        requestedDays: Int,
        coveredDays: Int,
        providers: [ProviderDailyTotal],
        totalCostUSD: Double,
        totalTokens: Int,
        totalTokensIncludingCacheCreation: Int? = nil
    ) {
        self.requestedDays = requestedDays
        self.coveredDays = coveredDays
        self.providers = providers
        self.totalCostUSD = totalCostUSD
        self.totalTokens = totalTokens
        // Defaults to `totalTokens` for callers that predate cache-creation
        // parity (there are none left in-tree, but this keeps the memberwise
        // initializer source-compatible rather than a hidden behavior change).
        self.totalTokensIncludingCacheCreation = totalTokensIncludingCacheCreation ?? totalTokens
    }

    /// The cache spans fewer days than requested — output should say so rather
    /// than imply the full window was covered.
    public var isTruncated: Bool {
        coveredDays < requestedDays
    }

    public var formattedTotalCost: String {
        UsageFormat.cost(totalCostUSD)
    }
}

/// Sums persisted day-level attribution without repricing it. Daily rows
/// already carry the exact model-aware estimated cost produced by the scan, so
/// recomputing from provider defaults here could drift from the provider total.
nonisolated private enum TokenUsageBreakdownAggregation {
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
