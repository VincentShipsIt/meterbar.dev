import Foundation

/// API token prices in USD per million tokens.
public struct TokenPricing: Equatable, Sendable {
    public let input: Double
    public let output: Double
    public let cacheCreation: Double
    public let cacheRead: Double
    public let cacheCreationOneHour: Double?

    public init(
        input: Double,
        output: Double,
        cacheCreation: Double,
        cacheRead: Double,
        cacheCreationOneHour: Double? = nil
    ) {
        self.input = input
        self.output = output
        self.cacheCreation = cacheCreation
        self.cacheRead = cacheRead
        self.cacheCreationOneHour = cacheCreationOneHour
    }
}

/// One rate card and the date it took effect, so an event recorded months ago
/// is priced at the rate that was published then rather than today's.
public struct DatedTokenPricing: Equatable, Sendable {
    /// Inclusive: an event stamped exactly at this instant uses this entry.
    public let effectiveFrom: Date
    /// The day this row was checked against the provider's pricing page.
    public let verifiedOn: String
    public let pricing: TokenPricing

    public init(effectiveFrom: Date, verifiedOn: String, pricing: TokenPricing) {
        self.effectiveFrom = effectiveFrom
        self.verifiedOn = verifiedOn
        self.pricing = pricing
    }

    /// UTC midnight for a table entry, written as `(2026, 7, 2)` so entries read
    /// like the pricing pages they were copied from.
    public static func utcDay(_ year: Int, _ month: Int, _ day: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? calendar.timeZone
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        return calendar.date(from: components) ?? .distantPast
    }
}

/// The rate that applied to one event, plus where it came from.
public struct ResolvedPricing: Equatable, Sendable {
    public let pricing: TokenPricing
    public let effectiveFrom: Date
    public let verifiedOn: String
    /// The event predates every entry we have, so it was priced at the oldest
    /// known rate. Surfaced in scan diagnostics rather than failing the scan.
    public let precedesFirstEntry: Bool
    /// The model's name when the table has no price for it, so another model's
    /// rate was used. `nil` when the rate is the model's own.
    public let estimatedModel: String?

    public init(
        pricing: TokenPricing,
        effectiveFrom: Date,
        verifiedOn: String,
        precedesFirstEntry: Bool,
        estimatedModel: String? = nil
    ) {
        self.pricing = pricing
        self.effectiveFrom = effectiveFrom
        self.verifiedOn = verifiedOn
        self.precedesFirstEntry = precedesFirstEntry
        self.estimatedModel = estimatedModel
    }

    /// The same rate, marked as a stand-in for `model`.
    func estimating(_ model: String?) -> ResolvedPricing {
        // The name comes from a log file, so it can be anything.
        let name = String((model ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        return ResolvedPricing(
            pricing: pricing,
            effectiveFrom: effectiveFrom,
            verifiedOn: verifiedOn,
            precedesFirstEntry: precedesFirstEntry,
            estimatedModel: name.isEmpty ? "Unknown model" : name
        )
    }
}

/// Date-ranged rates for one model key. Entries are half-open ranges: each one
/// applies from its `effectiveFrom` until the next entry begins, and the last
/// entry stays open-ended.
public struct PricingSchedule: Equatable, Sendable {
    /// Always sorted ascending by `effectiveFrom`.
    public let entries: [DatedTokenPricing]

    public init(_ entries: [DatedTokenPricing]) {
        self.entries = entries.sorted { $0.effectiveFrom < $1.effectiveFrom }
    }

    /// A rate that has always applied, for models whose historical prices we
    /// never verified. Open-ended backwards so no event is ever flagged as
    /// pre-history against a fabricated start date.
    public static func constant(_ pricing: TokenPricing, verifiedOn: String) -> PricingSchedule {
        PricingSchedule([
            DatedTokenPricing(effectiveFrom: .distantPast, verifiedOn: verifiedOn, pricing: pricing)
        ])
    }

    /// The entry in effect at `timestamp`, or the oldest entry (flagged) when
    /// the event predates the whole schedule. `nil` only for an empty schedule —
    /// callers must fall back rather than price at zero.
    public func resolve(at timestamp: Date) -> ResolvedPricing? {
        guard let oldest = entries.first else { return nil }

        var chosen = oldest
        for entry in entries {
            // Ascending order means the first entry that starts after the
            // requested date ends the search — nothing later can apply.
            guard entry.effectiveFrom <= timestamp else { break }
            chosen = entry
        }

        return ResolvedPricing(
            pricing: chosen.pricing,
            effectiveFrom: chosen.effectiveFrom,
            verifiedOn: chosen.verifiedOn,
            precedesFirstEntry: timestamp < oldest.effectiveFrom
        )
    }
}

/// Which rate entries a scan actually used, so the UI and CLI can name the
/// verification date of the entry in play instead of one global revision date.
public struct PricingProvenance: Codable, Equatable, Sendable {
    /// Unique and sorted ascending; a scan spanning a rate change carries both.
    public private(set) var verificationDates: [String]
    /// Events priced at the oldest known rate because they predate the table.
    public private(set) var eventsBeforeFirstEntry: Int
    /// Models without a price of their own, whose cost uses another model's
    /// rate. Unique and sorted.
    public private(set) var estimatedModels: [String]

    public init(
        verificationDates: [String] = [],
        eventsBeforeFirstEntry: Int = 0,
        estimatedModels: [String] = []
    ) {
        self.verificationDates = Array(Set(verificationDates)).sorted()
        self.eventsBeforeFirstEntry = max(0, eventsBeforeFirstEntry)
        self.estimatedModels = Array(Set(estimatedModels)).sorted()
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            verificationDates: try container.decodeIfPresent([String].self, forKey: .verificationDates) ?? [],
            eventsBeforeFirstEntry: try container.decodeIfPresent(Int.self, forKey: .eventsBeforeFirstEntry) ?? 0,
            estimatedModels: try container.decodeIfPresent([String].self, forKey: .estimatedModels) ?? []
        )
    }

    public var isEmpty: Bool {
        verificationDates.isEmpty && eventsBeforeFirstEntry == 0 && estimatedModels.isEmpty
    }

    /// "Rates verified 2026-07-02", or a range when the scan crossed entries
    /// checked on different days.
    public var label: String {
        guard let first = verificationDates.first, let last = verificationDates.last else {
            return "Rates verified —"
        }
        return first == last ? "Rates verified \(first)" : "Rates verified \(first)–\(last)"
    }

    /// Non-nil only when some cost is an estimate: it was priced at the oldest
    /// known rate, or at another model's rate.
    public var diagnosticNote: String? {
        var notes: [String] = []
        if eventsBeforeFirstEntry > 0 {
            let events = eventsBeforeFirstEntry == 1 ? "1 event" : "\(eventsBeforeFirstEntry) events"
            notes.append("\(events) predate the pricing table and were priced at the oldest known rate.")
        }
        if !estimatedModels.isEmpty {
            let named = estimatedModels.prefix(Self.namedModelLimit).joined(separator: ", ")
            let hidden = estimatedModels.count - Self.namedModelLimit
            let models = hidden > 0 ? "\(named) and \(hidden) more" : named
            notes.append("No verified price for \(models), so that cost is an estimate at a similar model's rate.")
        }
        return notes.isEmpty ? nil : notes.joined(separator: " ")
    }

    private static let namedModelLimit = 3

    public mutating func record(_ resolved: ResolvedPricing) {
        Self.insert(resolved.verifiedOn, into: &verificationDates)
        if resolved.precedesFirstEntry {
            eventsBeforeFirstEntry += 1
        }
        if let model = resolved.estimatedModel {
            Self.insert(model, into: &estimatedModels)
        }
    }

    public mutating func merge(_ other: PricingProvenance) {
        for date in other.verificationDates {
            Self.insert(date, into: &verificationDates)
        }
        eventsBeforeFirstEntry += other.eventsBeforeFirstEntry
        for model in other.estimatedModels {
            Self.insert(model, into: &estimatedModels)
        }
    }

    private static func insert(_ value: String, into values: inout [String]) {
        guard !values.contains(value) else { return }
        values.append(value)
        values.sort()
    }
}

/// Single source of truth for the app, widget, and CLI's local-log cost
/// estimates. Every model key maps to date-ranged rates; look-ups take the
/// event's timestamp so historical sessions keep the price they were billed at.
///
/// The rates, their sources and their verification dates live in
/// `Resources/model-pricing.json`; this type decides which row a model name
/// uses. In that file:
///
///   - An entry without `from` is open-ended backwards. We never verified what
///     the model cost before that check, and an invented date would mis-price
///     old sessions while looking authoritative.
///   - When a rate changes, append an entry with the day it changed. Costs
///     before that day stay put.
///   - `openai-*` rows price the model names the OpenAI admin usage API
///     reports. `codex` and `gpt-*` rows price Codex CLI's own slugs.
///   - A model without a verified price is left out, never set to zero.
public enum ModelPricing {
    /// The prices in use: the bundled file, or a newer accepted download.
    public static var activeTable: ModelPriceTable { ActiveModelPrices.current }

    /// Prices everything in this process from `table` on. The caller has
    /// already run `ModelPriceTable.validateUpdate(over:now:)`.
    public static func activate(_ table: ModelPriceTable) {
        ActiveModelPrices.replace(with: table)
    }

    /// Verification dates of the table itself — what the UI and CLI show
    /// before a scan has recorded which entries it actually used.
    public static var tableProvenance: PricingProvenance {
        PricingProvenance(verificationDates: activeTable.schedules.values.flatMap { $0.entries.map(\.verifiedOn) })
    }

    /// Diagnostic seam for the cross-target contract test.
    public static var tableKeys: [String] { activeTable.schedules.keys.sorted() }

    /// Diagnostic seam for the cross-target contract test.
    public static func schedule(forKey key: String) -> PricingSchedule? { activeTable.schedules[key] }

    public static var codex: TokenPricing {
        codex(for: nil)
    }

    /// Per-model Codex rate at `timestamp`, falling back to the flat provider
    /// rate for slugs the table does not know yet.
    public static func codex(for model: String?, at timestamp: Date = Date()) -> TokenPricing {
        resolveCodex(for: model, at: timestamp).pricing
    }

    public static func resolveCodex(for model: String?, at timestamp: Date = Date()) -> ResolvedPricing {
        let normalized = model?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard hasRow(normalized) else { return resolve(key: "codex", at: timestamp).estimating(model) }
        return resolve(key: normalized, at: timestamp)
    }

    public static func claude(for model: String?, at timestamp: Date = Date()) -> TokenPricing {
        resolveClaude(for: model, at: timestamp).pricing
    }

    /// The rate for one Claude request.
    ///
    /// `promptTokens` is every input token of that request: uncached input,
    /// cache reads and cache writes. Haiku 5.5 bills the whole request at a
    /// higher rate above 100K of them. Never pass a sum over several requests:
    /// short requests would then be billed as one long one. Leave it `nil` when
    /// only such a sum is known, and the base rate applies.
    ///
    /// Always answers, because Claude Code logs show an estimate for every
    /// model. A version of a known family without its own row (`claude-opus-6`)
    /// uses that family's newest verified rate, the closest guess for a new
    /// release; it never falls back to a retired generation. A name outside
    /// every family uses the `default` rate. Both are marked with
    /// `estimatedModel`; `isKnownClaudeModel` answers the same question alone.
    public static func resolveClaude(
        for model: String?,
        at timestamp: Date = Date(),
        promptTokens: Int? = nil
    ) -> ResolvedPricing {
        if let key = model.flatMap(knownClaudeKey(for:)) {
            return resolveClaude(key: key, at: timestamp, promptTokens: promptTokens)
        }
        return resolveClaude(key: estimatedClaudeKey(for: model), at: timestamp, promptTokens: promptTokens)
            .estimating(model.map(normalizeClaudeModel))
    }

    private static func resolveClaude(key: String, at timestamp: Date, promptTokens: Int?) -> ResolvedPricing {
        if let promptTokens,
           let tier = activeTable.longPromptTiers[key],
           promptTokens > tier.aboveTokens,
           let resolved = tier.schedule.resolve(at: timestamp) {
            return resolved
        }
        return resolve(key: key, at: timestamp)
    }

    /// `true` when `model` names a Claude version with a verified rate, rather
    /// than one `resolveClaude` has to estimate.
    public static func isKnownClaudeModel(_ model: String?) -> Bool {
        model.flatMap(knownClaudeKey(for:)) != nil
    }

    /// Strips the parts of a slug that do not name the model: the Bedrock
    /// provider prefix and `-v1:0` suffix, the Vertex `@version` suffix, and a
    /// release date.
    public static func normalizeClaudeModel(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("anthropic.") {
            trimmed = String(trimmed.dropFirst("anthropic.".count))
        }
        if let lastDot = trimmed.lastIndex(of: "."), trimmed.contains("claude-") {
            let tail = String(trimmed[trimmed.index(after: lastDot)...])
            if tail.hasPrefix("claude-") { trimmed = tail }
        }
        if trimmed.contains("claude-"), let vertexVersion = trimmed.lastIndex(of: "@") {
            trimmed = String(trimmed[..<vertexVersion])
        }
        if let versionRange = trimmed.range(of: #"-v\d+:\d+$"#, options: .regularExpression) {
            trimmed.removeSubrange(versionRange)
        }
        if let dateRange = trimmed.range(of: #"-\d{8}$"#, options: .regularExpression) {
            return String(trimmed[..<dateRange.lowerBound])
        }
        return trimmed
    }

    /// Family word in a model name → family in the table. Mythos bills at the
    /// Fable rate of the same version.
    private static let claudeFamilies = [
        "fable": "fable", "mythos": "fable", "opus": "opus", "sonnet": "sonnet", "haiku": "haiku"
    ]

    /// Each family's newest row in a table, the estimate for a version without
    /// one. Read from the table, so a downloaded one moves it too.
    static func newestClaudeKeys(among keys: some Sequence<String>) -> [String: String] {
        let versioned = keys.filter { claudeVersion(in: $0)?.version.isEmpty == false }
        return Dictionary(grouping: versioned) { claudeVersion(in: $0)?.family ?? "" }.compactMapValues { rows in
            rows.max { $0.compare($1, options: .numeric) == .orderedAscending }
        }
    }

    /// Versions billed at their family's retired rate. Listed one by one so a
    /// future version can never reach those rates by accident.
    private static let retiredClaudeKeys = [
        "claude-opus-3": "claude-opus",
        "claude-opus-4": "claude-opus",
        "claude-opus-4-1": "claude-opus",
        "claude-sonnet-3": "claude-sonnet",
        "claude-sonnet-3-5": "claude-sonnet",
        "claude-sonnet-3-7": "claude-sonnet",
        "claude-haiku-3": "claude-haiku",
        "claude-haiku-3-5": "claude-haiku"
    ]

    /// The row that prices a model without a row of its own.
    private static func estimatedClaudeKey(for model: String?) -> String {
        guard let model else { return "claude-sonnet" }
        guard let family = claudeVersion(in: model)?.family else { return "default" }
        return activeTable.newestClaudeKeys[family] ?? "default"
    }

    /// The table key of a Claude version with a verified rate, or `nil`.
    private static func knownClaudeKey(for model: String) -> String? {
        guard let parsed = claudeVersion(in: model), !parsed.version.isEmpty else { return nil }
        let key = (["claude", parsed.family] + parsed.version).joined(separator: "-")
        return retiredClaudeKeys[key] ?? (hasRow(key) ? key : nil)
    }

    /// Reads the family and version from a model name. Whole numbers are
    /// compared, so 4-5 and 5-5, or 5 and 5-5, can never be mistaken for each
    /// other the way a substring match could.
    ///
    /// The version is the one or two numbers after the family
    /// (`claude-opus-5-5`), or before it in older names (`claude-3-5-sonnet`).
    /// Numbers of three or more digits are dates. A `.0` minor is dropped.
    private static func claudeVersion(in model: String) -> (family: String, version: [String])? {
        let parts = model.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        guard let index = parts.firstIndex(where: { claudeFamilies[$0] != nil }),
              let family = claudeFamilies[parts[index]] else { return nil }

        func isVersionNumber(_ part: String) -> Bool { part.count <= 2 && Int(part) != nil }
        var version = Array(parts[(index + 1)...].prefix(while: isVersionNumber).prefix(2))
        if version.isEmpty {
            version = parts[..<index].reversed().prefix(while: isVersionNumber).prefix(2).reversed()
        }
        if version.count == 2, version[1] == "0" { version.removeLast() }
        return (family, version)
    }

    // MARK: - OpenAI admin-usage-API models (issue #554)

    public static var openAI: TokenPricing {
        openAI(for: nil)
    }

    /// Per-model OpenAI admin-usage-API rate at `timestamp`, falling back to
    /// `openai-default` for a model the table does not carry.
    public static func openAI(for model: String?, at timestamp: Date = Date()) -> TokenPricing {
        resolveOpenAI(for: model, at: timestamp).pricing
    }

    public static func resolveOpenAI(for model: String?, at timestamp: Date = Date()) -> ResolvedPricing {
        guard let key = openAIKey(for: model) else {
            return resolve(key: "openai-default", at: timestamp).estimating(model)
        }
        return resolve(key: key, at: timestamp)
    }

    /// `true` when `model` matched a specific `openai-*` entry rather than
    /// falling through to `openai-default` — the signal `ApiUsagePricing`
    /// surfaces to the UI as unverified pricing, mirroring the Anthropic path.
    public static func isKnownOpenAIModel(_ model: String?) -> Bool {
        openAIKey(for: model) != nil
    }

    /// Trims, lowercases, and strips a trailing dated-snapshot suffix (e.g.
    /// `-2024-08-06`, `-0613`, `-0125`) so a versioned slug the usage API
    /// reports normalizes to the same key as its bare model name.
    public static func normalizeOpenAIModel(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let longDate = trimmed.range(of: #"-\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) {
            trimmed.removeSubrange(longDate)
        } else if let shortDate = trimmed.range(of: #"-\d{4}$"#, options: .regularExpression) {
            trimmed.removeSubrange(shortDate)
        }
        return trimmed
    }

    /// Model name → table key, exact match only (issue #554). OpenAI's
    /// admin-usage-API model names are ambiguous under substring matching in
    /// list order — `"gpt-4"` is a prefix of `"gpt-4o"`, `"gpt-4.1"`, and
    /// `"gpt-4-turbo"` — the exact defect class that mispriced Anthropic's
    /// Opus 4 before #537. The normalized slug has to equal a row's name;
    /// nothing here is matched with `.contains`.
    private static func openAIKey(for model: String?) -> String? {
        guard let model else { return nil }
        let normalized = normalizeOpenAIModel(model)
        // `openai-default` prices the names that have no row. It is not a model.
        guard normalized != "default" else { return nil }
        let key = "openai-" + (normalized == "gpt-3.5-turbo" ? "gpt-3.5" : normalized)
        return hasRow(key) ? key : nil
    }

    // MARK: - Antigravity and Muse Code models (issue #716)

    /// The rate for a model Antigravity logged, or `nil` when no verified price
    /// exists. Antigravity also runs Claude models; those use the Claude table,
    /// with `promptTokens` as in `resolveClaude`.
    ///
    /// Optional, unlike the resolvers above: an unknown Gemini name has no
    /// family rate to fall back to, and a guessed one would look authoritative.
    /// The same holds for a Claude version without a verified rate, which
    /// `resolveClaude` would estimate.
    public static func resolveAntigravity(
        for model: String?,
        at timestamp: Date = Date(),
        promptTokens: Int? = nil
    ) -> ResolvedPricing? {
        guard let model else { return nil }
        let normalized = normalizeGeminiModel(model)
        let claudeName = normalizeClaudeModel(normalized)
        if claudeName.hasPrefix("claude-") {
            return knownClaudeKey(for: claudeName).map {
                resolveClaude(key: $0, at: timestamp, promptTokens: promptTokens)
            }
        }
        guard normalized.hasPrefix("gemini-") else { return nil }
        return schedule(forKey: normalized)?.resolve(at: timestamp)
    }

    /// The rate for a Muse Code model, or `nil` when no verified price exists.
    public static func resolveMuse(for model: String?, at timestamp: Date = Date()) -> ResolvedPricing? {
        guard let model else { return nil }
        let normalized = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalized.hasPrefix("muse-") else { return nil }
        return schedule(forKey: normalized)?.resolve(at: timestamp)
    }

    /// Strips the reasoning effort and then the `tiered` marker, neither of
    /// which changes the token rate: `gemini-4-hydrogen-tiered-xhigh` →
    /// `gemini-4-hydrogen`.
    public static func normalizeGeminiModel(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for suffix in ["-low", "-medium", "-high", "-xhigh"] where name.hasSuffix(suffix) {
            name.removeLast(suffix.count)
            break
        }
        if name.hasSuffix("-tiered") { name.removeLast("-tiered".count) }
        return name
    }

    private static func resolve(key: String, at timestamp: Date) -> ResolvedPricing {
        schedule(forKey: key)?.resolve(at: timestamp) ?? fallbackResolution
    }

    private static func hasRow(_ key: String) -> Bool { schedule(forKey: key) != nil }

    /// Only for a table without its `default`, `codex` or `openai-default` row,
    /// which `validateUpdate` refuses. Still an estimate, never zero.
    private static let fallbackResolution = ResolvedPricing(
        pricing: TokenPricing(input: 3.0, output: 15.0, cacheCreation: 3.75, cacheRead: 0.30),
        effectiveFrom: .distantPast,
        verifiedOn: "2026-07-02",
        precedesFirstEntry: false
    )
}
