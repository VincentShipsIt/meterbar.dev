@testable import MeterBarShared
import XCTest

/// The bundled price file, and the rules a downloaded copy has to pass (#735).
final class ModelPriceTableTests: XCTestCase {
    /// The weekly pricing check proposes a fresh `asOf` after 45 days. Twice
    /// that means nobody merged one, and the prices can no longer be trusted.
    private static let maximumBundledAgeInDays = 90.0

    override func tearDown() {
        ModelPricing.activate(.bundled)
        super.tearDown()
    }

    // MARK: - Bundled file

    func testBundledFileDecodesAndPassesItsOwnUpdateRules() throws {
        let table = try ModelPriceTable(data: ModelPriceTable.bundledData)
        XCTAssertEqual(table, ModelPriceTable.bundled)
        XCTAssertGreaterThan(table.schedules.count, 40)
        XCTAssertNoThrow(try table.validateUpdate(over: .bundled, now: table.asOfDate))
        for key in ["default", "codex", "openai-default", "claude-sonnet"] {
            XCTAssertNotNil(table.schedules[key], "\(key) prices models without a row of their own")
        }
    }

    func testBundledPricesWereCheckedRecently() {
        let age = Date().timeIntervalSince(ModelPriceTable.bundled.asOfDate) / 86_400
        XCTAssertLessThanOrEqual(
            age,
            Self.maximumBundledAgeInDays,
            "Check the prices in model-pricing.json against their sources, then set asOf to today."
        )
    }

    // MARK: - Decoding

    func testNewerSchemaVersionIsRefusedEvenWhenTheRestDoesNotDecode() {
        assertDecodingFails(#"{"schemaVersion": 2, "models": []}"#, .unsupportedSchemaVersion(2))
    }

    func testRefusesRatesThatCannotBePrices() {
        assertDecodingFails(document(entry(input: "-1")), .invalidRate(model: "m"))
        assertDecodingFails(document(entry(input: "0")), .invalidRate(model: "m"))
        assertDecodingFails(document(entry(output: "0")), .invalidRate(model: "m"))
        assertDecodingFails(document(entry(cacheRead: "-0.1")), .invalidRate(model: "m"))
        XCTAssertThrowsError(try table(document(entry(input: "1e999"))), "infinity")
        XCTAssertThrowsError(try table(document(entry(input: "NaN"))), "not a number")
        XCTAssertThrowsError(try table(document(entry(input: "\"3\""))), "text")
    }

    func testRefusesDatesThatDoNotExist() {
        for date in ["2026-02-31", "2026-13-01", "2026-1-1", "today", "", "٢٠٢٦-٠١-٠١"] {
            assertDecodingFails(document(entry(from: date)), .invalidDate(date))
            assertDecodingFails(document(entry(), asOf: date), .invalidDate(date))
        }
    }

    func testRefusesEntriesOutOfOrderDuplicatedOrMissing() {
        let first = entry(from: "2026-03-01"), second = entry(from: "2026-04-01")
        XCTAssertNoThrow(try table(document("\(first), \(second)")))
        assertDecodingFails(document("\(second), \(first)"), .invalidModel("m"))
        assertDecodingFails(document("\(first), \(first)"), .invalidModel("m"))
        assertDecodingFails(document(""), .invalidModel("m"))
    }

    func testRefusesAnOversizedFile() {
        let data = Data(repeating: 0x20, count: ModelPriceTable.maximumByteCount + 1)
        XCTAssertThrowsError(try ModelPriceTable(data: data)) {
            XCTAssertEqual($0 as? ModelPriceTable.ValidationError, .tooLarge)
        }
    }

    // MARK: - Accepting an update

    func testAcceptsAPriceChangeUpToTheLimit() throws {
        for input in ["30", "0.3"] {
            XCTAssertNoThrow(try validate(document(entry(input: input))), input)
        }
    }

    func testRefusesAJumpBeyondTheLimitInEitherDirection() {
        for update in [entry(input: "30.1"), entry(input: "0.29"), entry(output: "151"), entry(cacheRead: "3.1")] {
            assertUpdateFails(document(update), .implausibleRate(model: "m"))
        }
    }

    func testRefusesARateThatBecomesZeroUnlessItAlreadyWas() throws {
        assertUpdateFails(document(entry(cacheRead: "0")), .implausibleRate(model: "m"))
        XCTAssertNoThrow(try validate(
            document(entry(cacheRead: "0")),
            over: document(entry(cacheRead: "0"))
        ))
    }

    func testAFirstChargeIsLimitedByTheInputRate() throws {
        let free = document(entry(cacheCreation: "0"))
        XCTAssertNoThrow(try validate(document(entry(cacheCreation: "30")), over: free))
        assertUpdateFails(document(entry(cacheCreation: "30.1")), over: free, .implausibleRate(model: "m"))
    }

    func testRefusesLosingTheOneHourCacheRate() {
        let bundled = document(entry(oneHour: "6"))
        assertUpdateFails(document(entry()), over: bundled, .implausibleRate(model: "m"))
        XCTAssertNoThrow(try validate(document(entry(oneHour: "7")), over: bundled))
    }

    func testRefusesAMissingModelAndAnAbsurdNewOne() {
        assertUpdateFails(document(entry(), key: "other"), .missingModel("m"))
        XCTAssertNoThrow(try validate(document(entry(), extra: entry(input: "1000"))))
        assertUpdateFails(document(entry(), extra: entry(input: "1001")), .implausibleRate(model: "extra"))
    }

    func testLongPromptTierCannotDisappearOrJump() {
        let bundled = document(entry(), longPrompt: "100000")
        assertUpdateFails(document(entry()), over: bundled, .missingModel("m"))
        assertUpdateFails(document(entry(), longPrompt: "1"), over: bundled, .implausibleRate(model: "m"))
        XCTAssertNoThrow(try validate(document(entry(), longPrompt: "200000"), over: bundled))
        assertUpdateFails(
            document(entry(), longPrompt: "100000", longPromptEntry: entry(input: "31")),
            .implausibleRate(model: "m")
        )
    }

    func testRefusesAnOlderFileAndOneFromTheFuture() {
        assertUpdateFails(document(entry(), asOf: "2026-04-30"), .olderThanBundled)
        XCTAssertNoThrow(try validate(document(entry(), asOf: "2026-05-02")))
        assertUpdateFails(document(entry(), asOf: "2026-05-03"), .datedInTheFuture)
    }

    // MARK: - Newest Claude version

    /// A download can add a version this build has never heard of.
    func testTheFamilyEstimateFollowsTheTableInUse() throws {
        var file = try XCTUnwrap(JSONSerialization.jsonObject(with: ModelPriceTable.bundledData) as? [String: Any])
        var models = try XCTUnwrap(file["models"] as? [String: Any])
        models["claude-opus-10"] = ["entries": [[
            "verifiedOn": "2026-12-18", "input": 6, "output": 30, "cacheCreation": 7.5, "cacheRead": 0.6
        ]]]
        file["models"] = models
        ModelPricing.activate(try ModelPriceTable(data: JSONSerialization.data(withJSONObject: file)))
        defer { ModelPricing.activate(.bundled) }

        XCTAssertEqual(ModelPricing.claude(for: "claude-opus-11").input, 6)
        XCTAssertEqual(ModelPricing.claude(for: "claude-opus").input, 6)
        XCTAssertEqual(ModelPricing.claude(for: "claude-sonnet-99"), ModelPricing.claude(for: "claude-sonnet-5-5"))
    }

    // MARK: - Revision

    func testRevisionFollowsThePricesAndNotTheReviewDate() throws {
        let base = try table(document(entry()))
        XCTAssertEqual(base.revision, try table(document(entry(), asOf: "2026-06-01")).revision)
        XCTAssertNotEqual(base.revision, try table(document(entry(input: "3.01"))).revision)
        XCTAssertNotEqual(base.revision, try table(document(entry(from: "2026-01-01"))).revision)
        XCTAssertNotEqual(base.revision, try table(document(entry(), longPrompt: "5")).revision)
    }

    // MARK: - Active table

    func testActivatedTablePricesEveryLookup() throws {
        let day = DatedTokenPricing.utcDay(2026, 5, 1)
        let update = try table(document(entry(input: "7"), key: "claude-sonnet-4-5"))
        ModelPricing.activate(update)

        XCTAssertEqual(ModelPricing.claude(for: "claude-sonnet-4-5", at: day).input, 7)
        XCTAssertEqual(ModelPricing.tableKeys, ["claude-sonnet-4-5"])
        XCTAssertEqual(ModelPricing.tableProvenance.verificationDates, ["2026-05-01"])
        // Without its `codex` row a table still answers, and says it guessed.
        let codex = ModelPricing.resolveCodex(for: "gpt-5", at: day)
        XCTAssertGreaterThan(codex.pricing.input, 0)
        XCTAssertEqual(codex.estimatedModel, "gpt-5")
    }

    // MARK: - Unknown models are estimates

    func testKnownModelsAreNotEstimates() {
        let now = Date()
        XCTAssertNil(ModelPricing.resolveClaude(for: "claude-sonnet-4-5-20250929", at: now).estimatedModel)
        XCTAssertNil(ModelPricing.resolveOpenAI(for: "gpt-4o", at: now).estimatedModel)
        XCTAssertNil(ModelPricing.resolveCodex(for: "codex", at: now).estimatedModel)
    }

    func testUnknownModelsAreNamedAndNeverFree() {
        let now = Date()
        let resolved = [
            ModelPricing.resolveClaude(for: "claude-opus-99", at: now),
            ModelPricing.resolveOpenAI(for: "gpt-99", at: now),
            ModelPricing.resolveCodex(for: "gpt-99-codex", at: now)
        ]
        XCTAssertEqual(resolved.map(\.estimatedModel), ["claude-opus-99", "gpt-99", "gpt-99-codex"])
        for rate in resolved {
            XCTAssertGreaterThan(rate.pricing.input, 0)
            XCTAssertGreaterThan(rate.pricing.output, 0)
        }
        XCTAssertEqual(ModelPricing.resolveCodex(for: nil, at: now).estimatedModel, "Unknown model")
        XCTAssertEqual(ModelPricing.resolveOpenAI(for: "default", at: now).estimatedModel, "default")
        let long = String(repeating: "x", count: 500)
        XCTAssertEqual(ModelPricing.resolveCodex(for: long, at: now).estimatedModel?.count, 64)
    }

    func testProvenanceNamesEstimatedModelsAndSurvivesStorage() throws {
        var provenance = PricingProvenance()
        for model in ["d", "b", "a", "c", "a"] {
            provenance.record(ModelPricing.resolveCodex(for: model, at: Date()))
        }
        XCTAssertEqual(provenance.estimatedModels, ["a", "b", "c", "d"])
        let note = try XCTUnwrap(provenance.diagnosticNote)
        XCTAssertTrue(note.contains("a, b, c and 1 more"), note)

        var merged = PricingProvenance(estimatedModels: ["z", "a"])
        merged.merge(provenance)
        XCTAssertEqual(merged.estimatedModels, ["a", "b", "c", "d", "z"])

        let decoded = try JSONDecoder().decode(PricingProvenance.self, from: JSONEncoder().encode(merged))
        XCTAssertEqual(decoded, merged)
        let old = Data(#"{"verificationDates":["2026-07-02"],"eventsBeforeFirstEntry":0}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(PricingProvenance.self, from: old).estimatedModels, [])
    }

    // MARK: - Helpers

    private func entry(
        from: String? = nil,
        input: String = "3",
        output: String = "15",
        cacheCreation: String = "3.75",
        cacheRead: String = "0.3",
        oneHour: String? = nil
    ) -> String {
        let start = from.map { #""from": "\#($0)", "# } ?? ""
        let hour = oneHour.map { #", "cacheCreationOneHour": \#($0)"# } ?? ""
        return #"{\#(start)"verifiedOn": "2026-05-01", "input": \#(input), "output": \#(output), "#
            + #""cacheCreation": \#(cacheCreation), "cacheRead": \#(cacheRead)\#(hour)}"#
    }

    private func document(
        _ entries: String,
        key: String = "m",
        asOf: String = "2026-05-01",
        longPrompt: String? = nil,
        longPromptEntry: String? = nil,
        extra: String? = nil
    ) -> String {
        let tier = longPrompt.map {
            #", "longPrompt": {"aboveTokens": \#($0), "entries": [\#(longPromptEntry ?? entry())]}"#
        } ?? ""
        let other = extra.map { #", "extra": {"entries": [\#($0)]}"# } ?? ""
        return #"{"schemaVersion": 1, "asOf": "\#(asOf)", "models": "#
            + #"{"\#(key)": {"entries": [\#(entries)]\#(tier)}\#(other)}}"#
    }

    private func table(_ json: String) throws -> ModelPriceTable {
        try ModelPriceTable(data: Data(json.utf8))
    }

    private func validate(_ update: String, over bundled: String? = nil) throws {
        try table(update).validateUpdate(
            over: table(bundled ?? document(entry())),
            now: DatedTokenPricing.utcDay(2026, 5, 1)
        )
    }

    private func assertDecodingFails(
        _ json: String,
        _ expected: ModelPriceTable.ValidationError,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try table(json), line: line) {
            XCTAssertEqual($0 as? ModelPriceTable.ValidationError, expected, line: line)
        }
    }

    private func assertUpdateFails(
        _ update: String,
        over bundled: String? = nil,
        _ expected: ModelPriceTable.ValidationError,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try validate(update, over: bundled), line: line) {
            XCTAssertEqual($0 as? ModelPriceTable.ValidationError, expected, line: line)
        }
    }
}
