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

    public init(pricing: TokenPricing, effectiveFrom: Date, verifiedOn: String, precedesFirstEntry: Bool) {
        self.pricing = pricing
        self.effectiveFrom = effectiveFrom
        self.verifiedOn = verifiedOn
        self.precedesFirstEntry = precedesFirstEntry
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

    public init(verificationDates: [String] = [], eventsBeforeFirstEntry: Int = 0) {
        self.verificationDates = Array(Set(verificationDates)).sorted()
        self.eventsBeforeFirstEntry = max(0, eventsBeforeFirstEntry)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            verificationDates: try container.decodeIfPresent([String].self, forKey: .verificationDates) ?? [],
            eventsBeforeFirstEntry: try container.decodeIfPresent(Int.self, forKey: .eventsBeforeFirstEntry) ?? 0
        )
    }

    public var isEmpty: Bool {
        verificationDates.isEmpty && eventsBeforeFirstEntry == 0
    }

    /// "Rates verified 2026-07-02", or a range when the scan crossed entries
    /// checked on different days.
    public var label: String {
        guard let first = verificationDates.first, let last = verificationDates.last else {
            return "Rates verified —"
        }
        return first == last ? "Rates verified \(first)" : "Rates verified \(first)–\(last)"
    }

    /// Non-nil only when something was priced at the oldest known rate.
    public var diagnosticNote: String? {
        guard eventsBeforeFirstEntry > 0 else { return nil }
        let events = eventsBeforeFirstEntry == 1 ? "1 event" : "\(eventsBeforeFirstEntry) events"
        return "\(events) predate the pricing table and were priced at the oldest known rate."
    }

    public mutating func record(_ resolved: ResolvedPricing) {
        insert(resolved.verifiedOn)
        if resolved.precedesFirstEntry {
            eventsBeforeFirstEntry += 1
        }
    }

    public mutating func merge(_ other: PricingProvenance) {
        for date in other.verificationDates {
            insert(date)
        }
        eventsBeforeFirstEntry += other.eventsBeforeFirstEntry
    }

    private mutating func insert(_ date: String) {
        guard !verificationDates.contains(date) else { return }
        verificationDates.append(date)
        verificationDates.sort()
    }
}

/// Single source of truth for the app, widget, and CLI's local-log cost
/// estimates. Every model key maps to date-ranged rates; look-ups take the
/// event's timestamp so historical sessions keep the price they were billed at.
///
/// Sources:
///   - Anthropic, checked 2026-07-02 — https://www.anthropic.com/pricing#api
///   - Anthropic (Opus 4.5 and the Claude 5 models after Fable 5), checked
///     2026-12-18 — https://platform.claude.com/docs/en/about-claude/pricing
///     (issue #723)
///   - OpenAI (Codex CLI slugs), checked 2026-07-02 — https://openai.com/api/pricing/
///   - OpenAI (admin-usage-API models: `openai-*` keys below), checked
///     2026-09-08 against each model's own page under
///     https://developers.openai.com/api/docs/models/ (redirected from
///     platform.openai.com/docs/pricing) — issue #554. `gpt-4-turbo`,
///     `gpt-4`, and `gpt-3.5-turbo` predate prompt caching and list no cached
///     rate on their pages, so their `cacheRead` is set equal to `input`
///     (no discount) rather than guessed.
///   - Google (Gemini models run by Antigravity), checked 2026-12-18 —
///     https://aistudio.google.com/docs/pricing and
///     https://cloud.google.com/vertex-ai/generative-ai/pricing
///   - Meta (Muse Code), checked 2026-12-18 —
///     https://dev.meta.ai/products/meta-model-api. `muse-spark-1.3` and
///     `muse-wonder-1.0-contributor` have no verified price, so they are absent
///     and stay unpriced.
///
/// The seeded entries are deliberately open-ended backwards: we never verified
/// what these models cost before that check, and inventing effective dates
/// would mis-price old sessions while looking authoritative. When a rate
/// changes, append a dated entry — costs before its `effectiveFrom` stay put.
public enum ModelPricing {
    /// Day the seeded Anthropic/Codex entries were checked against the
    /// pricing pages above.
    private static let seedVerification = "2026-07-02"
    /// Day the seeded OpenAI admin-usage-API entries (`openai-*` keys) were
    /// checked against their model pages (issue #554).
    private static let openAIVerification = "2026-09-08"
    /// Day the Opus 4.5 and Claude 5 entries were checked (issue #723).
    private static let claude5Verification = "2026-12-18"
    /// Day the Gemini and Muse entries were checked against the pages above.
    private static let geminiVerification = "2026-12-18"
    private static let museVerification = "2026-12-18"
    /// Google starts billing Gemini 4 cache writes, at 1.25x input, on this day.
    /// Before it no write rate is listed, so earlier entries carry 0.
    private static let geminiCacheWriteStart = DatedTokenPricing.utcDay(2027, 1, 12)

    private static let table: [String: PricingSchedule] = [
        // `claude-sonnet`, `claude-opus` and `claude-haiku` hold the rates of
        // retired generations. `retiredClaudeKeys` names the versions they cover.
        "claude-sonnet": .constant(
            TokenPricing(input: 3.0, output: 15.0, cacheCreation: 3.75, cacheRead: 0.30),
            verifiedOn: seedVerification),
        "claude-opus": .constant(
            TokenPricing(input: 15.0, output: 75.0, cacheCreation: 18.75, cacheRead: 1.50),
            verifiedOn: seedVerification),
        "claude-haiku": .constant(
            TokenPricing(input: 0.25, output: 1.25, cacheCreation: 0.30, cacheRead: 0.03),
            verifiedOn: seedVerification),
        "claude-fable-5": .constant(
            TokenPricing(input: 10.0, output: 50.0, cacheCreation: 12.5, cacheRead: 1.0, cacheCreationOneHour: 20.0),
            verifiedOn: seedVerification),
        "claude-fable-5-1": .constant(
            TokenPricing(input: 10.0, output: 50.0, cacheCreation: 12.5, cacheRead: 0.25, cacheCreationOneHour: 20.0),
            verifiedOn: claude5Verification),
        "claude-fable-5-2": .constant(
            TokenPricing(input: 8.0, output: 40.0, cacheCreation: 10.0, cacheRead: 0.20, cacheCreationOneHour: 16.0),
            verifiedOn: claude5Verification),
        "claude-opus-5-5": .constant(
            TokenPricing(input: 4.0, output: 20.0, cacheCreation: 5.0, cacheRead: 0.20, cacheCreationOneHour: 8.0),
            verifiedOn: claude5Verification),
        "claude-opus-5": .constant(
            TokenPricing(input: 5.0, output: 25.0, cacheCreation: 6.25, cacheRead: 0.50, cacheCreationOneHour: 10.0),
            verifiedOn: claude5Verification),
        "claude-opus-4-8": .constant(
            TokenPricing(input: 5.0, output: 25.0, cacheCreation: 6.25, cacheRead: 0.50, cacheCreationOneHour: 10.0),
            verifiedOn: seedVerification),
        "claude-opus-4-7": .constant(
            TokenPricing(input: 5.0, output: 25.0, cacheCreation: 6.25, cacheRead: 0.50, cacheCreationOneHour: 10.0),
            verifiedOn: seedVerification),
        "claude-opus-4-6": .constant(
            TokenPricing(input: 5.0, output: 25.0, cacheCreation: 6.25, cacheRead: 0.50, cacheCreationOneHour: 10.0),
            verifiedOn: seedVerification),
        "claude-opus-4-5": .constant(
            TokenPricing(input: 5.0, output: 25.0, cacheCreation: 6.25, cacheRead: 0.50, cacheCreationOneHour: 10.0),
            verifiedOn: claude5Verification),
        "claude-sonnet-5-5": .constant(
            TokenPricing(input: 2.0, output: 10.0, cacheCreation: 2.5, cacheRead: 0.10, cacheCreationOneHour: 4.0),
            verifiedOn: claude5Verification),
        "claude-sonnet-5": .constant(
            TokenPricing(input: 2.0, output: 10.0, cacheCreation: 2.5, cacheRead: 0.20, cacheCreationOneHour: 4.0),
            verifiedOn: claude5Verification),
        "claude-sonnet-4-6": .constant(
            TokenPricing(input: 3.0, output: 15.0, cacheCreation: 3.75, cacheRead: 0.30, cacheCreationOneHour: 6.0),
            verifiedOn: seedVerification),
        "claude-sonnet-4-5": .constant(
            TokenPricing(input: 3.0, output: 15.0, cacheCreation: 3.75, cacheRead: 0.30, cacheCreationOneHour: 6.0),
            verifiedOn: seedVerification),
        "claude-sonnet-4": .constant(
            TokenPricing(input: 3.0, output: 15.0, cacheCreation: 3.75, cacheRead: 0.30, cacheCreationOneHour: 6.0),
            verifiedOn: seedVerification),
        // Prompts up to 100K tokens. `longPromptTiers` has the rate above that.
        "claude-haiku-5-5": .constant(
            TokenPricing(input: 0.10, output: 0.50, cacheCreation: 0.125, cacheRead: 0.01, cacheCreationOneHour: 0.20),
            verifiedOn: claude5Verification),
        "claude-haiku-4-5": .constant(
            TokenPricing(input: 1.0, output: 5.0, cacheCreation: 1.25, cacheRead: 0.10, cacheCreationOneHour: 2.0),
            verifiedOn: seedVerification),
        "codex": .constant(
            TokenPricing(input: 1.25, output: 10.0, cacheCreation: 0, cacheRead: 0.125),
            verifiedOn: seedVerification),
        // Every published Codex slug currently bills at the base `codex` rate.
        // They are listed anyway so a future per-slug divergence is a one-line
        // table edit instead of re-plumbing the lookup.
        "gpt-5.6-sol": .constant(
            TokenPricing(input: 1.25, output: 10.0, cacheCreation: 0, cacheRead: 0.125),
            verifiedOn: seedVerification),
        "gpt-5.6-terra": .constant(
            TokenPricing(input: 1.25, output: 10.0, cacheCreation: 0, cacheRead: 0.125),
            verifiedOn: seedVerification),
        "gpt-5.6-luna": .constant(
            TokenPricing(input: 1.25, output: 10.0, cacheCreation: 0, cacheRead: 0.125),
            verifiedOn: seedVerification),
        "default": .constant(
            TokenPricing(input: 3.0, output: 15.0, cacheCreation: 3.75, cacheRead: 0.30),
            verifiedOn: seedVerification),
        // OpenAI admin-usage-API models (issue #554) — distinct keys from the
        // `codex`/`gpt-5.6-*` rows above, which price Codex CLI's own slugs,
        // not the raw model names the org usage API reports. OpenAI's usage
        // API has no cache-write charge, so `cacheCreation` is always 0.
        "openai-gpt-4o-mini": .constant(
            TokenPricing(input: 0.15, output: 0.60, cacheCreation: 0, cacheRead: 0.075),
            verifiedOn: openAIVerification),
        "openai-gpt-4o": .constant(
            TokenPricing(input: 2.50, output: 10.0, cacheCreation: 0, cacheRead: 1.25),
            verifiedOn: openAIVerification),
        "openai-gpt-4.1-mini": .constant(
            // Cached input is 75% off for the gpt-4.1 family, not the 50%
            // uniform discount the pre-#554 local table guessed.
            TokenPricing(input: 0.40, output: 1.60, cacheCreation: 0, cacheRead: 0.10),
            verifiedOn: openAIVerification),
        "openai-gpt-4.1": .constant(
            TokenPricing(input: 2.0, output: 8.0, cacheCreation: 0, cacheRead: 0.50),
            verifiedOn: openAIVerification),
        "openai-o1-mini": .constant(
            TokenPricing(input: 1.10, output: 4.40, cacheCreation: 0, cacheRead: 0.55),
            verifiedOn: openAIVerification),
        "openai-o1": .constant(
            TokenPricing(input: 15.0, output: 60.0, cacheCreation: 0, cacheRead: 7.5),
            verifiedOn: openAIVerification),
        "openai-o3-mini": .constant(
            TokenPricing(input: 1.10, output: 4.40, cacheCreation: 0, cacheRead: 0.55),
            verifiedOn: openAIVerification),
        "openai-gpt-4-turbo": .constant(
            // No cached-input tier on this model's pricing page — billed at
            // the full input rate rather than an invented discount.
            TokenPricing(input: 10.0, output: 30.0, cacheCreation: 0, cacheRead: 10.0),
            verifiedOn: openAIVerification),
        "openai-gpt-4": .constant(
            TokenPricing(input: 30.0, output: 60.0, cacheCreation: 0, cacheRead: 30.0),
            verifiedOn: openAIVerification),
        "openai-gpt-3.5": .constant(
            TokenPricing(input: 0.50, output: 1.50, cacheCreation: 0, cacheRead: 0.50),
            verifiedOn: openAIVerification),
        // Fallback for an OpenAI admin-usage model matching none of the keys
        // above — same rate the pre-#554 local table used as its default
        // (gpt-4o's rate, the family's long-standing flagship). `isKnownOpenAIModel`
        // is what actually drives the "unverified" marker shown to the user;
        // this row only keeps the estimate roughly in the right neighborhood.
        "openai-default": .constant(
            TokenPricing(input: 2.50, output: 10.0, cacheCreation: 0, cacheRead: 1.25),
            verifiedOn: openAIVerification),
        // Gemini output rates include thinking tokens.
        "gemini-4-neon": gemini([
            (.distantPast, TokenPricing(input: 3.0, output: 15.0, cacheCreation: 0, cacheRead: 0.15)),
            (geminiCacheWriteStart, TokenPricing(input: 3.0, output: 15.0, cacheCreation: 3.75, cacheRead: 0.15))
        ]),
        "gemini-4-hydrogen": gemini([
            (.distantPast, TokenPricing(input: 1.5, output: 7.5, cacheCreation: 0, cacheRead: 0.075)),
            (geminiCacheWriteStart, TokenPricing(input: 1.5, output: 7.5, cacheCreation: 1.875, cacheRead: 0.075))
        ]),
        "gemini-4-carbon": gemini([
            (.distantPast, TokenPricing(input: 2.0, output: 10.0, cacheCreation: 0, cacheRead: 0.10)),
            (DatedTokenPricing.utcDay(2026, 12, 1),
             TokenPricing(input: 4.0, output: 20.0, cacheCreation: 0, cacheRead: 0.20)),
            (geminiCacheWriteStart, TokenPricing(input: 4.0, output: 20.0, cacheCreation: 5.0, cacheRead: 0.20))
        ]),
        "gemini-helium": gemini([
            (.distantPast, TokenPricing(input: 1.5, output: 7.5, cacheCreation: 0, cacheRead: 0.075))
        ]),
        "gemini-3.8-flash": geminiFlash,
        "gemini-3.7-flash": geminiFlash,
        "gemini-3.6-flash": geminiFlash,
        "gemini-3.5-flash": gemini([
            (.distantPast, TokenPricing(input: 1.5, output: 9.0, cacheCreation: 0, cacheRead: 0.15))
        ]),
        "muse-wonder-1.0": .constant(
            TokenPricing(input: 4.0, output: 20.0, cacheCreation: 0, cacheRead: 0.20),
            verifiedOn: museVerification)
    ]

    /// A second rate for requests whose prompt is longer than `threshold`.
    private struct LongPromptTier {
        let threshold: Int
        let schedule: PricingSchedule
    }

    private static let longPromptTiers: [String: LongPromptTier] = [
        "claude-haiku-5-5": LongPromptTier(
            threshold: 100_000,
            schedule: .constant(
                TokenPricing(
                    input: 0.50, output: 2.50, cacheCreation: 0.625, cacheRead: 0.05, cacheCreationOneHour: 1.0),
                verifiedOn: claude5Verification))
    ]

    /// Gemini 3.6, 3.7 and 3.8 Flash share one price and one dated change.
    private static let geminiFlash = gemini([
        (.distantPast, TokenPricing(input: 0.75, output: 3.75, cacheCreation: 0, cacheRead: 0.075)),
        (DatedTokenPricing.utcDay(2027, 1, 1),
         TokenPricing(input: 1.5, output: 7.5, cacheCreation: 0, cacheRead: 0.15))
    ])

    private static func gemini(_ entries: [(effectiveFrom: Date, pricing: TokenPricing)]) -> PricingSchedule {
        PricingSchedule(entries.map {
            DatedTokenPricing(effectiveFrom: $0.effectiveFrom, verifiedOn: geminiVerification, pricing: $0.pricing)
        })
    }

    /// Verification dates of the shipped table itself — what the UI and CLI show
    /// before a scan has recorded which entries it actually used.
    public static let tableProvenance = PricingProvenance(
        verificationDates: table.values.flatMap { $0.entries.map(\.verifiedOn) }
    )

    /// Diagnostic seam for the cross-target contract test.
    public static var tableKeys: [String] { table.keys.sorted() }

    /// Diagnostic seam for the cross-target contract test.
    public static func schedule(forKey key: String) -> PricingSchedule? { table[key] }

    public static var codex: TokenPricing {
        codex(for: nil)
    }

    /// Per-model Codex rate at `timestamp`, falling back to the flat provider
    /// rate for slugs the table does not know yet.
    public static func codex(for model: String?, at timestamp: Date = Date()) -> TokenPricing {
        resolveCodex(for: model, at: timestamp).pricing
    }

    public static func resolveCodex(for model: String?, at timestamp: Date = Date()) -> ResolvedPricing {
        guard let model else { return resolve(key: "codex", at: timestamp) }
        let normalized = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return resolve(key: table[normalized] != nil ? normalized : "codex", at: timestamp)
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
    /// every family uses the `default` rate. `isKnownClaudeModel` tells an
    /// estimate from a verified rate.
    public static func resolveClaude(
        for model: String?,
        at timestamp: Date = Date(),
        promptTokens: Int? = nil
    ) -> ResolvedPricing {
        resolveClaude(key: claudeKey(for: model), at: timestamp, promptTokens: promptTokens)
    }

    private static func resolveClaude(key: String, at timestamp: Date, promptTokens: Int?) -> ResolvedPricing {
        if let promptTokens,
           let tier = longPromptTiers[key],
           promptTokens > tier.threshold,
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

    /// Each family's newest verified row, the estimate for a version without
    /// one. Move it when adding a newer row; `Claude5PricingTests` checks it.
    private static let newestClaudeKeys = [
        "fable": "claude-fable-5-2",
        "opus": "claude-opus-5-5",
        "sonnet": "claude-sonnet-5-5",
        "haiku": "claude-haiku-5-5"
    ]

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

    /// Model name → table key. Split out from the rate lookup so routing stays
    /// one decision and every key resolves through the same dated path.
    private static func claudeKey(for model: String?) -> String {
        guard let model else { return "claude-sonnet" }
        if let key = knownClaudeKey(for: model) { return key }
        if let family = claudeVersion(in: model)?.family, let newest = newestClaudeKeys[family] { return newest }
        let normalized = normalizeClaudeModel(model)
        return table[normalized] != nil ? normalized : "default"
    }

    /// The table key of a Claude version with a verified rate, or `nil`.
    private static func knownClaudeKey(for model: String) -> String? {
        guard let parsed = claudeVersion(in: model), !parsed.version.isEmpty else { return nil }
        let key = (["claude", parsed.family] + parsed.version).joined(separator: "-")
        return retiredClaudeKeys[key] ?? (table[key] != nil ? key : nil)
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
        resolve(key: openAIKey(for: model) ?? "openai-default", at: timestamp)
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
    /// Opus 4 before #537. Every recognized slug is normalized, then looked
    /// up with `switch` equality; nothing here is matched with `.contains`.
    private static func openAIKey(for model: String?) -> String? {
        guard let model else { return nil }
        switch normalizeOpenAIModel(model) {
        case "gpt-4o-mini": return "openai-gpt-4o-mini"
        case "gpt-4o": return "openai-gpt-4o"
        case "gpt-4.1-mini": return "openai-gpt-4.1-mini"
        case "gpt-4.1": return "openai-gpt-4.1"
        case "o1-mini": return "openai-o1-mini"
        case "o1": return "openai-o1"
        case "o3-mini": return "openai-o3-mini"
        case "gpt-4-turbo": return "openai-gpt-4-turbo"
        case "gpt-4": return "openai-gpt-4"
        case "gpt-3.5-turbo", "gpt-3.5": return "openai-gpt-3.5"
        default: return nil
        }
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
        return table[normalized]?.resolve(at: timestamp)
    }

    /// The rate for a Muse Code model, or `nil` when no verified price exists.
    public static func resolveMuse(for model: String?, at timestamp: Date = Date()) -> ResolvedPricing? {
        guard let model else { return nil }
        let normalized = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalized.hasPrefix("muse-") else { return nil }
        return table[normalized]?.resolve(at: timestamp)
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
        table[key]?.resolve(at: timestamp) ?? fallbackResolution
    }

    private static let fallbackResolution = ResolvedPricing(
        pricing: TokenPricing(input: 3.0, output: 15.0, cacheCreation: 3.75, cacheRead: 0.30),
        effectiveFrom: .distantPast,
        verifiedOn: seedVerification,
        precedesFirstEntry: false
    )
}
