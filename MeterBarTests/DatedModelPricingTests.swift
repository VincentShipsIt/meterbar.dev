@testable import MeterBar
import MeterBarShared
import XCTest

/// Issue #339 — events are priced at the rate in effect at their timestamp.
///
/// The schedule fixtures are built by hand rather than read from the shipped
/// table: the shipped entries are all open-ended backwards (see
/// `ModelPricing`), so only a synthetic schedule can exercise a boundary or a
/// pre-history event today. Locking the behaviour here means the first real
/// dated entry someone adds is a one-line table edit, not a redesign.
final class DatedModelPricingTests: XCTestCase {
    private let oldRate = TokenPricing(
        input: 2.0, output: 10.0, cacheCreation: 2.5, cacheRead: 0.20, cacheCreationOneHour: 4.0)
    private let newRate = TokenPricing(
        input: 4.0, output: 20.0, cacheCreation: 5.0, cacheRead: 0.40, cacheCreationOneHour: 8.0)

    private var firstEffective: Date { DatedTokenPricing.utcDay(2026, 1, 1) }
    private var secondEffective: Date { DatedTokenPricing.utcDay(2026, 7, 1) }

    private func makeSchedule() -> PricingSchedule {
        PricingSchedule([
            DatedTokenPricing(effectiveFrom: firstEffective, verifiedOn: "2026-01-05", pricing: oldRate),
            DatedTokenPricing(effectiveFrom: secondEffective, verifiedOn: "2026-07-02", pricing: newRate)
        ])
    }

    // MARK: - Range boundaries

    func testEventExactlyAtEffectiveFromUsesTheNewEntry() throws {
        let resolved = try XCTUnwrap(makeSchedule().resolve(at: secondEffective))

        XCTAssertEqual(resolved.pricing, newRate)
        XCTAssertEqual(resolved.effectiveFrom, secondEffective)
        XCTAssertEqual(resolved.verifiedOn, "2026-07-02")
        XCTAssertFalse(resolved.precedesFirstEntry)
    }

    func testEventOneSecondBeforeEffectiveFromUsesThePreviousEntry() throws {
        let resolved = try XCTUnwrap(makeSchedule().resolve(at: secondEffective.addingTimeInterval(-1)))

        XCTAssertEqual(resolved.pricing, oldRate)
        XCTAssertEqual(resolved.effectiveFrom, firstEffective)
        XCTAssertEqual(resolved.verifiedOn, "2026-01-05")
        XCTAssertFalse(resolved.precedesFirstEntry)
    }

    func testEventAfterTheNewestEntryKeepsUsingIt() throws {
        let resolved = try XCTUnwrap(makeSchedule().resolve(at: DatedTokenPricing.utcDay(2030, 3, 9)))

        XCTAssertEqual(resolved.pricing, newRate)
        XCTAssertEqual(resolved.verifiedOn, "2026-07-02")
    }

    /// `resolve(at:)` stops at the first entry that starts after the requested
    /// date. With more than two entries that shortcut has to land on the newest
    /// applicable one — stopping an iteration early would return its predecessor.
    func testResolvePicksTheNewestApplicableEntryAcrossALongSchedule() throws {
        let rates = (1...5).map { step in
            DatedTokenPricing(
                effectiveFrom: DatedTokenPricing.utcDay(2026, step, 1),
                verifiedOn: "2026-0\(step)-02",
                pricing: TokenPricing(
                    input: Double(step), output: 0, cacheCreation: 0, cacheRead: 0)
            )
        }
        let schedule = PricingSchedule(rates)

        for step in 1...5 {
            let midMonth = DatedTokenPricing.utcDay(2026, step, 15)
            let resolved = try XCTUnwrap(schedule.resolve(at: midMonth))
            XCTAssertEqual(resolved.pricing.input, Double(step), "resolved the wrong entry for month \(step)")
            XCTAssertEqual(resolved.verifiedOn, "2026-0\(step)-02")
        }
    }

    func testEntriesResolveRegardlessOfConstructionOrder() throws {
        let reversed = PricingSchedule([
            DatedTokenPricing(effectiveFrom: secondEffective, verifiedOn: "2026-07-02", pricing: newRate),
            DatedTokenPricing(effectiveFrom: firstEffective, verifiedOn: "2026-01-05", pricing: oldRate)
        ])

        XCTAssertEqual(reversed.entries.map(\.effectiveFrom), [firstEffective, secondEffective])
        XCTAssertEqual(try XCTUnwrap(reversed.resolve(at: firstEffective)).pricing, oldRate)
        XCTAssertEqual(try XCTUnwrap(reversed.resolve(at: secondEffective)).pricing, newRate)
    }

    // MARK: - Pre-history

    func testEventBeforeEveryEntryPricesAtTheOldestEntryAndIsFlagged() throws {
        let resolved = try XCTUnwrap(makeSchedule().resolve(at: DatedTokenPricing.utcDay(2024, 6, 1)))

        // Not failing, not zero — the oldest known rate, flagged as a guess.
        XCTAssertEqual(resolved.pricing, oldRate)
        XCTAssertEqual(resolved.effectiveFrom, firstEffective)
        XCTAssertTrue(resolved.precedesFirstEntry)
    }

    func testEmptyScheduleResolvesToNothingRatherThanZeroRates() {
        XCTAssertNil(PricingSchedule([]).resolve(at: Date()))
    }

    // MARK: - Regression: a new dated entry must not move historical costs

    func testAddingALaterEntryLeavesEarlierCostsUnchanged() throws {
        let before = PricingSchedule([
            DatedTokenPricing(effectiveFrom: firstEffective, verifiedOn: "2026-01-05", pricing: oldRate)
        ])
        let after = makeSchedule()
        let historical = DatedTokenPricing.utcDay(2026, 3, 15)

        let costBefore = Self.cost(using: try XCTUnwrap(before.resolve(at: historical)).pricing)
        let costAfter = Self.cost(using: try XCTUnwrap(after.resolve(at: historical)).pricing)
        XCTAssertEqual(costBefore, costAfter, accuracy: 0.000_001)

        // ...and the new entry does apply once its effectiveFrom is reached.
        let costToday = Self.cost(using: try XCTUnwrap(after.resolve(at: secondEffective)).pricing)
        XCTAssertNotEqual(costAfter, costToday, accuracy: 0.000_001)
    }

    private static func cost(using pricing: TokenPricing) -> Double {
        TokenCostMath.calculateClaudeCost(
            input: 1_000_000,
            output: 2_000_000,
            cacheCreation: 500_000,
            cacheCreationOneHour: 100_000,
            cacheRead: 4_000_000,
            pricing: pricing
        )
    }

    // MARK: - Current-rate lookup against the shipped table

    func testShippedTableResolvesTodaysPublishedRates() {
        let now = Date()
        XCTAssertEqual(ModelPricing.claude(for: "claude-fable-5", at: now).input, 10.0)
        XCTAssertEqual(ModelPricing.claude(for: "claude-opus-4-8-20260101", at: now).input, 5.0)
        XCTAssertEqual(ModelPricing.claude(for: "claude-sonnet-4-6", at: now).cacheCreationOneHour, 6.0)
        XCTAssertEqual(ModelPricing.claude(for: "mystery-model", at: now).input, 3.0)
        XCTAssertEqual(ModelPricing.codex(for: "gpt-5.6-sol", at: now).input, 1.25)
    }

    func testShippedTableHasNoPreHistoryGap() {
        // Every seeded entry is open-ended backwards on purpose: we never
        // verified historical Anthropic/OpenAI rates, and inventing effective
        // dates would silently mis-price old sessions. So no timestamp, however
        // old, may come back flagged as pre-history from the shipped table.
        let ancient = DatedTokenPricing.utcDay(2019, 1, 1)
        for model in ["claude-fable-5", "claude-opus-4-8", "claude-haiku-4-5", "unknown-model", nil] {
            let resolved = ModelPricing.resolveClaude(for: model, at: ancient)
            XCTAssertFalse(resolved.precedesFirstEntry, "\(model ?? "nil") reported pre-history")
            XCTAssertEqual(resolved.pricing, ModelPricing.claude(for: model), "\(model ?? "nil") drifted by date")
        }
        XCTAssertFalse(ModelPricing.resolveCodex(for: "gpt-5.6-sol", at: ancient).precedesFirstEntry)
        for model in ["gpt-4o", "gpt-4.1", "o1", nil] {
            XCTAssertFalse(ModelPricing.resolveOpenAI(for: model, at: ancient).precedesFirstEntry)
        }
    }

    func testDefaultTimestampArgumentPricesAtTodaysRate() {
        XCTAssertEqual(ModelPricing.claude(for: "claude-opus"), ModelPricing.claude(for: "claude-opus", at: Date()))
        XCTAssertEqual(ModelPricing.codex, ModelPricing.codex(for: nil, at: Date()))
        XCTAssertEqual(ModelPricing.openAI, ModelPricing.openAI(for: nil, at: Date()))
    }

    // MARK: - Provenance

    func testProvenanceCollectsVerificationDatesAndPreHistoryCount() throws {
        let schedule = makeSchedule()
        var provenance = PricingProvenance()
        provenance.record(try XCTUnwrap(schedule.resolve(at: DatedTokenPricing.utcDay(2024, 6, 1))))
        provenance.record(try XCTUnwrap(schedule.resolve(at: DatedTokenPricing.utcDay(2026, 3, 1))))
        provenance.record(try XCTUnwrap(schedule.resolve(at: secondEffective)))

        XCTAssertEqual(provenance.verificationDates, ["2026-01-05", "2026-07-02"])
        XCTAssertEqual(provenance.eventsBeforeFirstEntry, 1)
        XCTAssertEqual(provenance.label, "Rates verified 2026-01-05–2026-07-02")
        XCTAssertNotNil(provenance.diagnosticNote)
    }

    func testProvenanceLabelUsesASingleDateWhenAllEntriesAgree() throws {
        var provenance = PricingProvenance()
        provenance.record(try XCTUnwrap(makeSchedule().resolve(at: secondEffective)))

        XCTAssertEqual(provenance.label, "Rates verified 2026-07-02")
        XCTAssertNil(provenance.diagnosticNote)
        XCTAssertFalse(provenance.isEmpty)
    }

    func testProvenanceMergeUnionsDatesAndSumsPreHistory() {
        var left = PricingProvenance(verificationDates: ["2026-07-02"], eventsBeforeFirstEntry: 2)
        let right = PricingProvenance(verificationDates: ["2026-01-05", "2026-07-02"], eventsBeforeFirstEntry: 3)
        left.merge(right)

        XCTAssertEqual(left.verificationDates, ["2026-01-05", "2026-07-02"])
        XCTAssertEqual(left.eventsBeforeFirstEntry, 5)
    }

    func testEmptyProvenanceIsEmptyAndUnlabelled() {
        // Nothing was priced, so there is no entry to name. Call sites fall back
        // to `ModelPricing.tableProvenance` rather than showing this label.
        let provenance = PricingProvenance()
        XCTAssertTrue(provenance.isEmpty)
        XCTAssertNil(provenance.diagnosticNote)
        XCTAssertEqual(provenance.label, "Rates verified —")
    }

    func testTableProvenanceDescribesTheShippedEntries() {
        // OpenAI admin-usage-API entries (issue #554) were verified on a
        // later date than the Anthropic/Codex seed, and the Gemini and Muse
        // entries (issue #716) later again. The label spans first to last.
        XCTAssertFalse(ModelPricing.tableProvenance.isEmpty)
        XCTAssertEqual(ModelPricing.tableProvenance.eventsBeforeFirstEntry, 0)
        XCTAssertEqual(ModelPricing.tableProvenance.label, "Rates verified 2026-07-02–2026-12-18")
    }

    /// Every dashboard consumer filters the summary to the enabled services
    /// before rendering, so dropping provenance in `filtered(to:)` would mean no
    /// view ever sees the live scan's dates — the "Rates verified" label would
    /// silently fall back to the shipped table and `diagnosticNote` could never
    /// surface. Provenance describes the whole scan, not a provider subset, so
    /// it must survive filtering unchanged.
    func testFilteringSummaryKeepsTheScanPricingProvenance() {
        let provenance = PricingProvenance(
            verificationDates: ["2026-01-05", "2026-07-02"],
            eventsBeforeFirstEntry: 4
        )
        let summary = CostSummary(
            costs: [tokenCost(provider: .claudeCode), tokenCost(provider: .codexCli)],
            totalCostUSD: 2.50,
            totalTokens: 240,
            periodDays: 30,
            pricing: provenance
        )

        let filtered = summary.filtered(to: [.codexCli])

        XCTAssertEqual(filtered.costs.map(\.provider), [.codexCli])
        XCTAssertEqual(filtered.pricing, summary.pricing)
        XCTAssertEqual(filtered.pricing?.eventsBeforeFirstEntry, 4)
        XCTAssertNotNil(filtered.pricing?.diagnosticNote)
    }

    func testFilteringSummaryWithoutProvenanceStaysNil() {
        let summary = CostSummary(
            costs: [tokenCost(provider: .claudeCode)],
            totalCostUSD: 1.25,
            totalTokens: 120,
            periodDays: 30
        )

        XCTAssertNil(summary.filtered(to: [.claudeCode]).pricing)
    }

    // MARK: - Gemini and Muse Code (issue #716)

    func testGeminiModelsResolveThroughTheirEffortAndTierSuffixes() {
        let names = [
            "gemini-4-neon-low": "gemini-4-neon",
            "gemini-4-neon-medium": "gemini-4-neon",
            "gemini-4-neon-high": "gemini-4-neon",
            "gemini-4-hydrogen-tiered-high": "gemini-4-hydrogen",
            "gemini-4-hydrogen-tiered-xhigh": "gemini-4-hydrogen",
            "gemini-4-carbon": "gemini-4-carbon",
            "gemini-3.8-flash": "gemini-3.8-flash"
        ]
        for (raw, expected) in names {
            XCTAssertEqual(ModelPricing.normalizeGeminiModel(raw), expected)
            XCTAssertNotNil(ModelPricing.resolveAntigravity(for: raw), raw)
        }
    }

    func testGeminiPriceChangesApplyFromTheirOwnDay() throws {
        func inputRate(_ model: String, _ year: Int, _ month: Int, _ day: Int) throws -> Double {
            let instant = DatedTokenPricing.utcDay(year, month, day)
            return try XCTUnwrap(ModelPricing.resolveAntigravity(for: model, at: instant)).pricing.input
        }

        XCTAssertEqual(try inputRate("gemini-4-carbon", 2026, 11, 30), 2)
        XCTAssertEqual(try inputRate("gemini-4-carbon", 2026, 12, 1), 4)
        for model in ["gemini-3.6-flash", "gemini-3.7-flash", "gemini-3.8-flash"] {
            XCTAssertEqual(try inputRate(model, 2026, 12, 31), 0.75, model)
            XCTAssertEqual(try inputRate(model, 2027, 1, 1), 1.5, model)
        }
    }

    func testGeminiCacheWritesAreFreeUntilGoogleStartsBillingThem() throws {
        for (model, rate) in [("gemini-4-neon", 3.75), ("gemini-4-hydrogen", 1.875), ("gemini-4-carbon", 5)] {
            let before = DatedTokenPricing.utcDay(2027, 1, 11)
            let after = DatedTokenPricing.utcDay(2027, 1, 12)
            XCTAssertEqual(ModelPricing.resolveAntigravity(for: model, at: before)?.pricing.cacheCreation, 0)
            XCTAssertEqual(
                try XCTUnwrap(ModelPricing.resolveAntigravity(for: model, at: after)).pricing.cacheCreation,
                rate,
                accuracy: 1e-9
            )
        }
    }

    func testModelsWithoutAVerifiedPriceHaveNone() {
        for model in [nil, "", "gemini-9", "gpt-5.5", "muse-wonder-1.0", "claude-new-unpriced"] {
            XCTAssertNil(ModelPricing.resolveAntigravity(for: model), model ?? "nil")
        }
        for model in [nil, "muse-spark-1.3", "muse-wonder-1.0-contributor", "gemini-4-neon"] {
            XCTAssertNil(ModelPricing.resolveMuse(for: model), model ?? "nil")
        }
        XCTAssertEqual(ModelPricing.resolveMuse(for: "muse-wonder-1.0")?.pricing.output, 20)
    }

    func testAntigravityAcceptsProviderQualifiedClaudeNames() {
        let expected = ModelPricing.claude(for: "claude-opus-4-6").output
        for model in ["anthropic.claude-opus-4-6", "us.anthropic.claude-opus-4-6-v1:0", "anthropic.claude-opus-4-6-high"] {
            XCTAssertEqual(ModelPricing.resolveAntigravity(for: model)?.pricing.output, expected, model)
        }
        XCTAssertNil(ModelPricing.resolveAntigravity(for: "anthropic.claude-new-unpriced"))
    }

    func testAntigravityClaudeModelsUseTheClaudeTable() throws {
        let now = Date()

        XCTAssertEqual(
            try XCTUnwrap(ModelPricing.resolveAntigravity(for: "claude-opus-5-5", at: now)).pricing.input,
            ModelPricing.claude(for: "claude-opus-5-5", at: now).input
        )
    }

    /// Per-file tallies are merged into one context. The price dates have to
    /// travel with them, or the receipt loses its "rates verified" line.
    func testMergingScanContextsKeepsThePricingProvenance() throws {
        let now = Date()
        var file = CostScanWindowContext(earliestDate: now, latestDate: now)
        // A context with no event is skipped whole, so give it one.
        file.eventKeys.insert("event-a")
        file.pricing.record(try XCTUnwrap(ModelPricing.resolveMuse(for: "muse-wonder-1.0", at: now)))
        var total = CostScanWindowContext(earliestDate: now, latestDate: now)

        total.merge(file)

        XCTAssertEqual(total.pricing.verificationDates, ["2026-12-18"])
    }

    private func tokenCost(provider: ServiceType) -> TokenCost {
        TokenCost(
            provider: provider,
            inputTokens: 100,
            outputTokens: 20,
            cacheCreationTokens: 0,
            cacheReadTokens: 0,
            estimatedCostUSD: 1.25,
            sessionCount: 1,
            periodStart: firstEffective,
            periodEnd: secondEffective
        )
    }
}
