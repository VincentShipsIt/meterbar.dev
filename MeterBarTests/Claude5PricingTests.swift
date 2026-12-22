@testable import MeterBar
import MeterBarShared
import XCTest

/// Issue #723: the Claude 5 family, and the rule that a model version is read
/// from its name rather than matched as a substring.
final class Claude5PricingTests: XCTestCase {
    /// input / 5m write / 1h write / cache read / output, USD per million.
    private func rate(
        _ input: Double,
        _ fiveMinute: Double,
        _ oneHour: Double?,
        _ cacheRead: Double,
        _ output: Double
    ) -> TokenPricing {
        TokenPricing(
            input: input,
            output: output,
            cacheCreation: fiveMinute,
            cacheRead: cacheRead,
            cacheCreationOneHour: oneHour
        )
    }

    private var haiku55Base: TokenPricing { rate(0.10, 0.125, 0.20, 0.01, 0.50) }
    private var haiku55Long: TokenPricing { rate(0.50, 0.625, 1, 0.05, 2.50) }
    private var retiredOpus: TokenPricing { rate(15, 18.75, nil, 1.50, 75) }

    /// Every verified model under its bare `claude-…` name.
    private var publishedRates: [String: TokenPricing] {
        let opus5 = rate(5, 6.25, 10, 0.50, 25)
        let sonnet4 = rate(3, 3.75, 6, 0.30, 15)
        return [
            "claude-fable-5-2": rate(8, 10, 16, 0.20, 40),
            "claude-mythos-5-2": rate(8, 10, 16, 0.20, 40),
            "claude-fable-5-1": rate(10, 12.50, 20, 0.25, 50),
            "claude-mythos-5-1": rate(10, 12.50, 20, 0.25, 50),
            "claude-fable-5": rate(10, 12.50, 20, 1, 50),
            "claude-mythos-5": rate(10, 12.50, 20, 1, 50),
            "claude-opus-5-6": rate(4, 5, 8, 0.20, 20),
            "claude-opus-5-5": rate(4, 5, 8, 0.20, 20),
            "claude-opus-5": opus5,
            "claude-opus-4-8": opus5,
            "claude-opus-4-7": opus5,
            "claude-opus-4-6": opus5,
            "claude-opus-4-5": opus5,
            "claude-opus-4-1": retiredOpus,
            "claude-opus-4": retiredOpus,
            "claude-sonnet-5-6": rate(2, 2.50, 4, 0.10, 10),
            "claude-sonnet-5-5": rate(2, 2.50, 4, 0.10, 10),
            "claude-sonnet-5": rate(2, 2.50, 4, 0.20, 10),
            "claude-sonnet-4-6": sonnet4,
            "claude-sonnet-4-5": sonnet4,
            "claude-sonnet-4": sonnet4,
            "claude-haiku-5-5": haiku55Base,
            "claude-haiku-4-5": rate(1, 1.25, 2, 0.10, 5)
        ]
    }

    // MARK: - Rates and slugs

    func testEveryPublishedModelUsesItsOwnRatesUnderEverySlugShape() throws {
        for (model, expected) in publishedRates {
            let slugs = [
                model,
                "\(model)-20260901",
                "  \(model)  ",
                "\(model)[1m]",
                "anthropic.\(model)",
                "us.anthropic.\(model)-v1:0",
                "us.anthropic.\(model)-20260901-v1:0",
                "\(model)@20260901",
                "\(model)@default"
            ]
            for slug in slugs {
                XCTAssertEqual(ModelPricing.claude(for: slug), expected, slug)
                XCTAssertTrue(ModelPricing.isKnownClaudeModel(slug), slug)
                XCTAssertEqual(
                    try XCTUnwrap(ModelPricing.resolveAntigravity(for: slug), slug).pricing,
                    expected,
                    slug
                )
            }
        }
    }

    func testOlderNameOrderStillReadsTheVersion() {
        XCTAssertEqual(ModelPricing.claude(for: "claude-3-opus-20240229"), retiredOpus)
        XCTAssertEqual(ModelPricing.claude(for: "claude-3-5-sonnet-20241022"), rate(3, 3.75, nil, 0.30, 15))
        XCTAssertEqual(ModelPricing.claude(for: "claude-3-5-sonnet-v2@20241022").input, 3)
        XCTAssertEqual(ModelPricing.claude(for: "claude-3-haiku-20240307").input, 0.25)
        XCTAssertEqual(ModelPricing.claude(for: "claude-4.5-sonnet").cacheCreationOneHour, 6)
    }

    /// `-1m` and a date are not a minor version.
    func testDigitsAfterTheVersionAreNotReadAsAMinorVersion() {
        XCTAssertEqual(ModelPricing.claude(for: "claude-opus-4-20260214-thinking"), retiredOpus)
        XCTAssertEqual(ModelPricing.claude(for: "claude-opus-5-1m"), publishedRates["claude-opus-5"])
        XCTAssertEqual(ModelPricing.claude(for: "claude-opus-5-0"), publishedRates["claude-opus-5"])
        XCTAssertEqual(ModelPricing.claude(for: "claude-opus-4-5-thinking"), publishedRates["claude-opus-4-5"])
    }

    func testVertexVersionSuffixIsRemovedFromTheModelName() {
        XCTAssertEqual(ModelPricing.normalizeClaudeModel("claude-opus-5-5@20260901"), "claude-opus-5-5")
        XCTAssertEqual(ModelPricing.normalizeClaudeModel("claude-opus-5-5@default"), "claude-opus-5-5")
    }

    // MARK: - Names without a verified price

    /// Claude Code logs estimate a version we have no row for at the family's
    /// newest verified rate, never at a retired generation's.
    func testUnknownVersionsUseTheNewestVerifiedRateOfTheirFamily() {
        let expectations = [
            "claude-opus-6": "claude-opus-5-6",
            "claude-opus-5-7-20270101": "claude-opus-5-6",
            "claude-opus-4-9": "claude-opus-5-6",
            "claude-opus": "claude-opus-5-6",
            "us.anthropic.claude-opus-6-v1:0": "claude-opus-5-6",
            "claude-sonnet-6": "claude-sonnet-5-6",
            "claude-haiku-6": "claude-haiku-5-5",
            "claude-fable-9": "claude-fable-5-2",
            "claude-mythos-6": "claude-fable-5-2"
        ]
        for (unknown, newest) in expectations {
            XCTAssertEqual(ModelPricing.claude(for: unknown), publishedRates[newest], unknown)
            XCTAssertNotEqual(ModelPricing.claude(for: unknown), retiredOpus, unknown)
            XCTAssertFalse(ModelPricing.isKnownClaudeModel(unknown), unknown)
        }
        XCTAssertEqual(
            ModelPricing.resolveClaude(for: "claude-haiku-6", promptTokens: 100_001).pricing,
            haiku55Long
        )
    }

    func testNamesOutsideEveryFamilyUseTheDefaultRate() {
        for model in ["claude-new-unpriced", "claude-2.1", "mystery-model", ""] {
            XCTAssertEqual(ModelPricing.claude(for: model), ModelPricing.schedule(forKey: "default")?.entries.last?.pricing)
            XCTAssertFalse(ModelPricing.isKnownClaudeModel(model), model)
        }
        XCTAssertEqual(ModelPricing.claude(for: nil).input, 3)
        XCTAssertFalse(ModelPricing.isKnownClaudeModel(nil))
    }

    /// Antigravity shows no price rather than an estimate for these.
    func testAntigravityLeavesUnknownClaudeVersionsUnpriced() {
        for model in ["claude-opus-6", "claude-opus", "claude-haiku-6", "claude-mythos-7", "claude-new-unpriced"] {
            XCTAssertNil(ModelPricing.resolveAntigravity(for: model), model)
        }
    }

    /// Guards the estimate above: adding a newer row must move the fallback.
    func testUnknownVersionFallbackIsTheHighestVersionInTheTable() throws {
        for family in ["fable", "opus", "sonnet", "haiku"] {
            let prefix = "claude-\(family)-"
            let newest = try XCTUnwrap(
                ModelPricing.tableKeys
                    .filter { $0.hasPrefix(prefix) }
                    .max { $0.compare($1, options: .numeric) == .orderedAscending }
            )
            XCTAssertEqual(
                ModelPricing.claude(for: "\(prefix)99"),
                ModelPricing.schedule(forKey: newest)?.entries.last?.pricing,
                newest
            )
        }
    }

    // MARK: - Haiku 5.5 prompt-length tier

    func testHaiku55RateDependsOnThePromptLengthOfTheRequest() {
        for slug in ["claude-haiku-5-5", "us.anthropic.claude-haiku-5-5-20260901-v1:0", "claude-haiku-5-5@20260901"] {
            let cases: [(Int?, TokenPricing)] = [
                (nil, haiku55Base), (0, haiku55Base), (100_000, haiku55Base),
                (100_001, haiku55Long), (Int.max, haiku55Long)
            ]
            for (tokens, expected) in cases {
                XCTAssertEqual(ModelPricing.resolveClaude(for: slug, promptTokens: tokens).pricing, expected, slug)
                XCTAssertEqual(
                    ModelPricing.resolveAntigravity(for: slug, promptTokens: tokens)?.pricing, expected, slug
                )
            }
        }
    }

    func testOtherModelsHaveNoPromptLengthTier() {
        for (model, expected) in publishedRates where !model.hasPrefix("claude-haiku-5-5") {
            XCTAssertEqual(ModelPricing.resolveClaude(for: model, promptTokens: 900_000).pricing, expected, model)
        }
    }

    // MARK: - Claude Code logs

    private struct Request {
        var input = 0
        var cacheRead = 0
        var cacheWrite = 0
        var oneHourWrite = 0
        var output = 0
    }

    private func writeRoot(_ requests: [Request], model: String = "claude-haiku-5-5") throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Claude5Pricing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let lines = requests.enumerated().map { index, request in
            """
            {"timestamp":"2026-12-01T10:00:0\(index).000Z","requestId":"req_\(index)",\
            "message":{"id":"msg_\(index)","model":"\(model)","usage":{\
            "input_tokens":\(request.input),"output_tokens":\(request.output),\
            "cache_read_input_tokens":\(request.cacheRead),\
            "cache_creation_input_tokens":\(request.cacheWrite),\
            "cache_creation":{"ephemeral_1h_input_tokens":\(request.oneHourWrite)}}}}
            """
        }
        try (lines.joined(separator: "\n") + "\n")
            .write(to: root.appendingPathComponent("session.jsonl"), atomically: true, encoding: .utf8)
        return root
    }

    private var cutoff: Date { DatedTokenPricing.utcDay(2026, 11, 20) }

    private func scan(_ root: URL, store: CostScanCacheStore? = nil) -> ClaudeSessionTotals {
        let session = CostScanSession(cutoff: cutoff, options: .unlimited, store: store)
        let totals = ClaudeCostScanner.scanRoots([root], session: session).period
        if store != nil { XCTAssertEqual(session.persist(), .persisted) }
        return totals
    }

    /// Two 60K requests total 120K, but neither passes 100K.
    func testClaudeLogsTierEachRequestAndNeverTheirSum() throws {
        let totals = scan(try writeRoot([
            Request(input: 60_000, output: 1_000),
            Request(input: 60_000, output: 1_000)
        ]))

        let expected = 0.12 * 0.10 + 0.002 * 0.50
        XCTAssertEqual(totals.input, 120_000)
        XCTAssertEqual(totals.estimatedCost, expected, accuracy: 1e-9)

        let (cost, daily, _) = try XCTUnwrap(ClaudeCostScanner.makeCost(from: totals, windowStart: cutoff))
        XCTAssertEqual(cost.estimatedCostUSD, expected, accuracy: 1e-9)
        let day = try XCTUnwrap(daily.first)
        XCTAssertEqual(day.estimatedCostUSD, expected, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(day.modelBreakdowns?.first).estimatedCostUSD, expected, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(day.projectBreakdowns?.first).estimatedCostUSD, expected, accuracy: 1e-9)
    }

    /// Cache reads and writes count towards the prompt, and one long request
    /// does not move its short neighbour to the higher tier.
    func testClaudeLogsCountCachedTokensTowardsTheTier() throws {
        let totals = scan(try writeRoot([
            Request(input: 1, cacheRead: 80_000, cacheWrite: 20_000, oneHourWrite: 5_000, output: 1_000),
            Request(input: 0, cacheRead: 80_000, cacheWrite: 20_000, oneHourWrite: 5_000, output: 1_000)
        ]))

        // Input, cache read, 5m write, 1h write, output.
        let longParts: [Double] = [1 * 0.50, 80_000 * 0.05, 15_000 * 0.625, 5_000 * 1, 1_000 * 2.50]
        let shortParts: [Double] = [0, 80_000 * 0.01, 15_000 * 0.125, 5_000 * 0.20, 1_000 * 0.50]
        let long = longParts.reduce(0, +) / 1_000_000
        let short = shortParts.reduce(0, +) / 1_000_000
        XCTAssertEqual(totals.estimatedCost, long + short, accuracy: 1e-9)

        let (cost, daily, _) = try XCTUnwrap(ClaudeCostScanner.makeCost(from: totals, windowStart: cutoff))
        XCTAssertEqual(cost.estimatedCostUSD, long + short, accuracy: 1e-9)
        XCTAssertEqual(
            try XCTUnwrap(daily.first?.modelBreakdowns?.first).estimatedCostUSD, long + short, accuracy: 1e-9
        )
    }

    /// A row without a per-request cost has only its totals. They are priced
    /// at the base rate, however large the sum is.
    func testTotalsWithoutARequestCostAreNeverTiered() throws {
        var tokens = TokenAccumulator()
        tokens.add(input: 1_000_000, output: 0, cacheCreation: 0, cacheRead: 0, events: 20)

        let rows = TokenUsageAggregator.makeBreakdowns(
            from: ["claude-haiku-5-5": tokens],
            provider: .claudeCode,
            pricing: ModelPricing.claude(for: "claude-haiku-5-5")
        )

        XCTAssertEqual(try XCTUnwrap(rows.first).estimatedCostUSD, 0.10, accuracy: 1e-9)
    }

    // MARK: - Costs stored at older rates

    /// A scan cache written by the previous version holds costs, not only
    /// tokens, so it must be dropped and the logs priced again.
    func testScanCachePricedAtOldRatesIsRescanned() throws {
        let root = try writeRoot([Request(input: 1_000_000)], model: "claude-opus-5-5")
        let directory = root.appendingPathComponent("cache", isDirectory: true)
        let store = CostScanCacheStore(directory: directory)
        XCTAssertEqual(scan(root, store: store).estimatedCost, 4, accuracy: 1e-9)

        let url = directory.appendingPathComponent(CostScanCacheStore.claudeFileName)
        func rewrite(parserVersion: Int) throws {
            var cache = CostScanCacheStore.loadClaude(from: url)
            XCTAssertEqual(cache.records.count, 1)
            for key in cache.records.keys {
                cache.records[key]?.payload.period.estimatedCost = 15
            }
            cache.parserVersion = parserVersion
            try CostScanCacheStore.saveClaude(cache, to: url)
        }

        // The current version is trusted, which proves the rewrite is read.
        try rewrite(parserVersion: CostScanValues.costCacheParserVersion)
        XCTAssertEqual(scan(root, store: store).estimatedCost, 15, accuracy: 1e-9)

        // 5 is the version released with the old rates.
        try rewrite(parserVersion: 5)
        XCTAssertEqual(scan(root, store: store).estimatedCost, 4, accuracy: 1e-9)
    }
}
