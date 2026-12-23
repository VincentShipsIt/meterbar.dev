import Foundation
import MeterBarShared

// MARK: - Token composition

/// The four ways a token is billed. Shared by the chart's "Token type" stacking
/// and the breakdown table's composition bar so the two use one vocabulary.
nonisolated enum TokenKind: String, CaseIterable, Identifiable, Sendable {
    case input
    case output
    case cacheWrite
    case cacheRead

    var id: String { rawValue }

    var title: String {
        switch self {
        case .input: return "Input"
        case .output: return "Output"
        case .cacheWrite: return "Cache write"
        case .cacheRead: return "Cache read"
        }
    }
}

/// Input, output, cache-write and cache-read tokens as non-saturating doubles.
nonisolated struct TokenComposition: Equatable, Sendable {
    private(set) var input: Double
    private(set) var output: Double
    private(set) var cacheWrite: Double
    private(set) var cacheRead: Double

    static let zero = TokenComposition(input: 0, output: 0, cacheWrite: 0, cacheRead: 0)

    init(input: Int, output: Int, cacheWrite: Int, cacheRead: Int) {
        self.input = Self.component(input)
        self.output = Self.component(output)
        self.cacheWrite = Self.component(cacheWrite)
        self.cacheRead = Self.component(cacheRead)
    }

    init(_ row: DailyTokenUsage) {
        self.init(
            input: row.inputTokens,
            output: row.outputTokens,
            cacheWrite: row.cacheCreationTokens,
            cacheRead: row.cacheReadTokens
        )
        // A day's parent components saturate independently of its models and
        // projects. Recover any detail still available before computing shares
        // or stacks; never add two attribution dimensions to one another.
        for detail in [row.modelBreakdowns, row.projectBreakdowns] {
            var detailed = Self.zero
            for part in detail ?? [] { detailed.add(TokenComposition(part)) }
            if row.inputTokens == Int.max { input = max(input, detailed.input) }
            if row.outputTokens == Int.max { output = max(output, detailed.output) }
            if row.cacheCreationTokens == Int.max { cacheWrite = max(cacheWrite, detailed.cacheWrite) }
            if row.cacheReadTokens == Int.max { cacheRead = max(cacheRead, detailed.cacheRead) }
        }
    }

    init(_ breakdown: TokenUsageBreakdown) {
        self.init(
            input: breakdown.inputTokens,
            output: breakdown.outputTokens,
            cacheWrite: breakdown.cacheCreationTokens,
            cacheRead: breakdown.cacheReadTokens
        )
    }

    init(_ cost: TokenCost) {
        self.init(
            input: cost.inputTokens,
            output: cost.outputTokens,
            cacheWrite: cost.cacheCreationTokens,
            cacheRead: cost.cacheReadTokens
        )
    }

    /// A negative count is corrupt input, not a refund.
    private static func component(_ value: Int) -> Double {
        Double(max(0, value))
    }

    var total: Double { input + output + cacheWrite + cacheRead }

    func value(_ kind: TokenKind) -> Double {
        switch kind {
        case .input: return input
        case .output: return output
        case .cacheWrite: return cacheWrite
        case .cacheRead: return cacheRead
        }
    }

    /// `kind`'s share of the total, `0` for an empty composition.
    func fraction(_ kind: TokenKind) -> Double {
        let total = total
        return total > 0 ? value(kind) / total : 0
    }

    mutating func add(_ other: TokenComposition) {
        SafeAccumulate.accumulate(&input, other.input)
        SafeAccumulate.accumulate(&output, other.output)
        SafeAccumulate.accumulate(&cacheWrite, other.cacheWrite)
        SafeAccumulate.accumulate(&cacheRead, other.cacheRead)
    }

    /// Bound over-attributed components to the authoritative row, preserving
    /// each component's relative model/project split.
    func limited(to total: TokenComposition, attributed: TokenComposition) -> TokenComposition {
        var result = self
        for kind in TokenKind.allCases {
            let sum = attributed.value(kind)
            guard sum > total.value(kind), sum > 0 else { continue }
            let value = value(kind) * total.value(kind) / sum
            switch kind {
            case .input: result.input = value
            case .output: result.output = value
            case .cacheWrite: result.cacheWrite = value
            case .cacheRead: result.cacheRead = value
            }
        }
        return result
    }

    /// This composition with `other` taken away, each component floored at zero.
    func subtractingClamped(_ other: TokenComposition) -> TokenComposition {
        var result = self
        result.input = max(0, input - other.input)
        result.output = max(0, output - other.output)
        result.cacheWrite = max(0, cacheWrite - other.cacheWrite)
        result.cacheRead = max(0, cacheRead - other.cacheRead)
        return result
    }
}

// MARK: - Chart selection

nonisolated enum UsageMetric: String, CaseIterable, Identifiable, Sendable {
    case tokens
    case cost

    var id: String { rawValue }

    var title: String {
        switch self {
        case .tokens: return "Tokens"
        case .cost: return "Cost"
        }
    }
}

nonisolated enum UsageStacking: String, CaseIterable, Identifiable, Sendable {
    case provider
    case tokenType
    case model

    var id: String { rawValue }

    var title: String {
        switch self {
        case .provider: return "Provider"
        case .tokenType: return "Token type"
        case .model: return "Model"
        }
    }

    /// Cost is recorded once per row, never per token type, so splitting a cost
    /// chart four ways would mean inventing prices. Grok's cost is what the CLI
    /// reported, so no rate card could reproduce it either.
    static func available(for metric: UsageMetric) -> [UsageStacking] {
        switch metric {
        case .tokens: return [.provider, .tokenType, .model]
        case .cost: return [.provider, .model]
        }
    }
}

nonisolated struct UsageChartSelection: Equatable, Sendable {
    var metric: UsageMetric
    var stacking: UsageStacking

    static let `default` = UsageChartSelection(metric: .tokens, stacking: .provider)

    /// The selection with an unavailable stacking replaced, so switching to Cost
    /// while stacked by token type lands on Provider instead of drawing nothing.
    func normalized() -> UsageChartSelection {
        guard !UsageStacking.available(for: metric).contains(stacking) else { return self }
        return UsageChartSelection(metric: metric, stacking: .provider)
    }
}

// MARK: - Series

nonisolated struct UsageSeriesCategory: Identifiable, Equatable, Sendable {
    let name: String
    /// Set when the category *is* a provider, so the chart can use its accent.
    let provider: ServiceType?
    /// Set when the category *is* a token kind.
    let kind: TokenKind?

    var id: String { name }
}

nonisolated struct UsageSeriesPoint: Identifiable, Equatable, Sendable {
    let date: Date
    let category: String
    let value: Double

    var id: String { "\(date.timeIntervalSinceReferenceDate)|\(category)" }
}

nonisolated struct UsageSeries: Equatable, Sendable {
    let metric: UsageMetric
    let stacking: UsageStacking
    let points: [UsageSeriesPoint]
    /// Legend order, biggest first where that is meaningful.
    let categories: [UsageSeriesCategory]
    /// Every day of the window, oldest first, including days with no usage.
    let days: [Date]

    /// The tallest stacked column, for the y-scale. `nil` when nothing is drawn.
    var maxDayTotal: Double? {
        Dictionary(grouping: points, by: \.date)
            .values
            .map { $0.reduce(0) { $0 + $1.value } }
            .max()
    }
}

// MARK: - Breakdown

nonisolated enum UsageBreakdownTab: String, CaseIterable, Identifiable, Sendable {
    case model
    case origin
    case project
    case provider

    var id: String { rawValue }

    var title: String {
        switch self {
        case .model: return "By model"
        case .origin: return "By origin"
        case .project: return "By project"
        case .provider: return "By provider"
        }
    }

    var primaryColumnTitle: String {
        switch self {
        case .model: return "Model"
        case .origin: return "Origin"
        case .project: return "Project"
        case .provider: return "Provider"
        }
    }
}

nonisolated struct UsageBreakdownRow: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    /// The provider dot. `nil` never happens today, but a merged row could.
    let provider: ServiceType?
    let composition: TokenComposition
    let costUSD: Double
    /// Share of the table's total tokens, `0...1`.
    let share: Double
    /// Only model rows are tiered.
    let tier: ModelTier?

    var tokens: Double { composition.total }
    var tokenCount: Int { UsageFormat.clampedTokenCount(tokens) }
}

// MARK: - Headline, notes

nonisolated struct UsageHeadline: Equatable, Sendable {
    let costUSD: Double
    /// Displayed total; saturates at `Int.max`. Ratios never read this.
    let totalTokens: Int
    /// Cache reads over every token in the window. Unlike a reuse ratio it needs
    /// no cache-write count, so it is meaningful for every provider.
    let cacheReadShare: Double?
    /// Premium-tier share of the tokens whose model is known.
    let premiumShare: Double?
}

nonisolated struct UsageDataNote: Identifiable, Equatable, Sendable {
    enum Severity: Int, Comparable, Sendable {
        case info = 0
        case warning = 1

        static func < (lhs: Severity, rhs: Severity) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    let id: String
    let severity: Severity
    let text: String
}
