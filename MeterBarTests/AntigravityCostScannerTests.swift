import XCTest
@testable import MeterBar
@testable import MeterBarShared

/// Antigravity logs one row per model call, with the cached prefix outside
/// `input_tokens` and no price. Every fixture here is synthetic.
final class AntigravityCostScannerTests: XCTestCase {
    // MARK: - Token semantics

    func testStepsAreSummedAndCachedTokensAreNotSubtractedFromInput() throws {
        let home = try makeHome()
        try write(
            [step(1, input: 100, cached: 900, output: 10), step(2, input: 50, cached: 1_000, output: 20)],
            conversation: "conversation-a",
            home: home
        )

        let cost = try XCTUnwrap(scanCost(home: home))

        XCTAssertEqual(cost.provider, .antigravity)
        XCTAssertEqual(cost.inputTokens, 150)
        XCTAssertEqual(cost.cacheReadTokens, 1_900)
        XCTAssertEqual(cost.outputTokens, 30)
        XCTAssertEqual(cost.cacheCreationTokens, 0)
        XCTAssertEqual(cost.sessionCount, 1)
    }

    func testEachModelIsPricedFromItsOwnVerifiedRate() throws {
        let home = try makeHome()
        try write(
            [
                step(1, model: "gemini-4-neon-high", input: 1_000_000, cached: 1_000_000, output: 1_000_000),
                step(2, model: "gemini-4-hydrogen-tiered-xhigh", input: 1_000_000, cached: 1_000_000, output: 1_000_000)
            ],
            conversation: "conversation-a",
            home: home
        )

        let cost = try XCTUnwrap(scanCost(home: home))

        XCTAssertEqual(cost.estimatedCostUSD, 18.15 + 9.075, accuracy: 1e-9)
        XCTAssertEqual(
            Set(cost.modelBreakdowns.map(\.name)),
            ["gemini-4-neon-high", "gemini-4-hydrogen-tiered-xhigh"]
        )
    }

    func testClaudeModelsUseTheClaudeRate() throws {
        let home = try makeHome()
        let now = Date()
        try write(
            [step(1, at: now, model: "claude-sonnet-5", input: 1_000_000, cached: 0, output: 0)],
            conversation: "conversation-a",
            home: home
        )

        let cost = try XCTUnwrap(scanCost(home: home))

        XCTAssertEqual(
            cost.estimatedCostUSD,
            ModelPricing.claude(for: "claude-sonnet-5", at: now).input,
            accuracy: 1e-9
        )
        XCTAssertGreaterThan(cost.estimatedCostUSD, 0)
    }

    /// Antigravity logs the uncached input apart from the cached one, and the
    /// Haiku 5.5 tier counts both, for each request on its own.
    func testHaiku55TierUsesTheWholePromptOfEachRequest() throws {
        let home = try makeHome()
        try write(
            [
                step(1, model: "claude-haiku-5-5", input: 20_000, cached: 80_000, output: 0),
                step(2, model: "claude-haiku-5-5", input: 20_001, cached: 80_000, output: 0)
            ],
            conversation: "conversation-a",
            home: home
        )

        let cost = try XCTUnwrap(scanCost(home: home))

        let short: Double = 20_000 * 0.10 + 80_000 * 0.01
        let long: Double = 20_001 * 0.50 + 80_000 * 0.05
        XCTAssertEqual(cost.estimatedCostUSD, (short + long) / 1_000_000, accuracy: 1e-9)
        XCTAssertEqual(
            try XCTUnwrap(cost.modelBreakdowns.first).estimatedCostUSD, (short + long) / 1_000_000, accuracy: 1e-9
        )
    }

    /// Unpriced tokens must stay at $0 next to priced ones, in every breakdown.
    func testRowsWithoutAModelOrAPriceKeepTheirTokensAtZeroCost() throws {
        let home = try makeHome()
        try write(
            [
                step(1, type: "CHECKPOINT", model: nil, input: 400, cached: 0, output: 4),
                step(2, model: "gemini-9-unreleased", input: 300, cached: 0, output: 3),
                step(3, input: 1_000_000, cached: 0, output: 0)
            ],
            conversation: "conversation-a",
            home: home
        )

        let cost = try XCTUnwrap(scanCost(home: home))

        XCTAssertEqual(cost.inputTokens, 1_000_700)
        XCTAssertEqual(cost.estimatedCostUSD, 3, accuracy: 1e-9)
        XCTAssertEqual(cost.modelBreakdowns.count, 3)
        for row in cost.modelBreakdowns where !row.name.hasPrefix("gemini-4-neon") {
            XCTAssertEqual(row.estimatedCostUSD, 0, "\(row.name)")
        }
    }

    func testOnlyFinishedModelCallsCount() throws {
        let home = try makeHome()
        try write(
            [
                step(1, input: 1, cached: 0, output: 0),
                step(2, status: "CANCELED", input: 10, cached: 0, output: 0),
                step(3, status: "ERROR", input: 100, cached: 0, output: 0),
                step(4, status: "RUNNING", input: 1_000, cached: 0, output: 0),
                step(5, type: "USER_INPUT", input: 10_000, cached: 0, output: 0)
            ],
            conversation: "conversation-a",
            home: home
        )

        XCTAssertEqual(try XCTUnwrap(scanCost(home: home)).inputTokens, 111)
    }

    func testDamagedRecordsAreDroppedWithoutLosingTheRestOfTheFile() throws {
        let home = try makeHome()
        try write(
            [
                "{\"input_tokens\": not json",
                step(1, input: -5, cached: 0, output: 1),
                step(2, input: Int.max, cached: 0, output: 1),
                step(3, input: 0, cached: 0, output: 0),
                step(4, input: 7, cached: 0, output: 1)
            ],
            conversation: "conversation-a",
            home: home
        )

        let cost = try XCTUnwrap(scanCost(home: home))

        XCTAssertEqual(cost.inputTokens, 7)
        XCTAssertEqual(cost.outputTokens, 1)
    }

    func testAnEmptyCorpusPublishesNoRow() throws {
        XCTAssertNil(scanCost(home: try makeHome()))
    }

    // MARK: - Counting once

    func testTheFullTranscriptBesideTheTranscriptIsNeverRead() throws {
        let home = try makeHome()
        let transcript = try write([step(1, input: 5, cached: 0, output: 1)], conversation: "a", home: home)
        try step(2, input: 500, cached: 0, output: 1).write(
            to: transcript.deletingLastPathComponent().appendingPathComponent("transcript_full.jsonl"),
            atomically: true,
            encoding: .utf8
        )

        XCTAssertEqual(try XCTUnwrap(scanCost(home: home)).inputTokens, 5)
    }

    func testTheSameConversationUnderTwoRootsCountsItsUnionOnce() throws {
        let home = try makeHome()
        let now = Date()
        let shared = step(1, at: now, input: 100, cached: 0, output: 1)
        let onlyFirst = step(2, at: now, input: 20, cached: 0, output: 1)
        let onlySecond = step(3, at: now, input: 3, cached: 0, output: 1)
        try write([shared, onlyFirst], conversation: "a", root: ".gemini/antigravity", home: home)
        try write([shared, onlySecond], conversation: "a", root: ".gemini/antigravity-cli", home: home)

        let cost = try XCTUnwrap(scanCost(home: home))

        XCTAssertEqual(cost.inputTokens, 123)
        XCTAssertEqual(cost.sessionCount, 1)
    }

    func testEqualStepsInDifferentConversationsBothCount() throws {
        let home = try makeHome()
        let now = Date()
        try write([step(1, at: now, input: 100, cached: 0, output: 1)], conversation: "a", home: home)
        try write([step(1, at: now, input: 100, cached: 0, output: 1)], conversation: "b", home: home)

        let cost = try XCTUnwrap(scanCost(home: home))

        XCTAssertEqual(cost.inputTokens, 200)
        XCTAssertEqual(cost.sessionCount, 2)
    }

    func testAppendedStepsAreAddedWithoutRecountingTheRest() throws {
        let home = try makeHome()
        let store = CostScanCacheStore(directory: try makeHome())
        let cutoff = CostWindow.start(days: 30)
        let url = try write([step(1, input: 100, cached: 0, output: 1)], conversation: "a", home: home)
        let first = CostScanSession(cutoff: cutoff, options: .unlimited, store: store)
        XCTAssertEqual(scan(home: home, session: first).period.totals.input, 100)
        XCTAssertEqual(first.persist().outcome(for: .antigravity), .persisted)

        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((step(2, input: 11, cached: 0, output: 1) + "\n").utf8))
        try handle.close()
        let second = CostScanSession(cutoff: cutoff, options: .unlimited, store: store)

        let period = scan(home: home, session: second).period
        XCTAssertEqual(period.totals.input, 111)
        // The price source has to survive the cache as well as the tokens.
        XCTAssertEqual(period.pricing.verificationDates, ["2026-12-18"])
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: store.directory.appendingPathComponent(CostScanCacheStore.antigravityFileName).path
            )
        )
    }

    // MARK: - Windows

    func testOldStepsCountTowardLifetimeButNotThePeriod() throws {
        let home = try makeHome()
        try write(
            [
                step(1, at: Date().addingTimeInterval(-60 * 86_400), input: 1_000, cached: 0, output: 1),
                step(2, input: 1, cached: 0, output: 1)
            ],
            conversation: "a",
            home: home
        )

        let windows = scan(home: home, session: makeSession())

        XCTAssertEqual(windows.period.totals.input, 1)
        XCTAssertEqual(windows.lifetime.totals.input, 1_001)
    }

    func testDailyAndHourlyRowsReconcileWithTheTotal() throws {
        let home = try makeHome()
        let now = Date()
        try write(
            [
                step(1, at: now, input: 1_000_000, cached: 0, output: 1),
                step(2, at: now.addingTimeInterval(-2 * 86_400), input: 2_000_000, cached: 0, output: 1)
            ],
            conversation: "a",
            home: home
        )

        let (cost, daily, hourly) = try XCTUnwrap(
            AntigravityCostScanner.makeCost(from: scan(home: home, session: makeSession()).period)
        )

        XCTAssertEqual(daily.count, 2)
        XCTAssertEqual(hourly.count, 2)
        XCTAssertTrue(daily.allSatisfy { $0.provider == .antigravity })
        XCTAssertEqual(daily.reduce(0) { $0 + $1.estimatedCostUSD }, cost.estimatedCostUSD, accuracy: 1e-9)
        XCTAssertEqual(daily.reduce(0) { $0 + $1.totalTokens }, cost.totalTokens)
        XCTAssertEqual(hourly.reduce(0) { $0 + $1.totalTokens }, cost.totalTokens)
    }

    // MARK: - Roots

    func testRootsCoverTheAppTheCLIAndEveryHostedInstance() throws {
        let home = try makeHome()
        let hosted = ".t3/userdata/providers/antigravity"
        for (index, root) in [
            ".gemini/antigravity", ".gemini/antigravity-cli",
            "\(hosted)/first/antigravity-acp", "\(hosted)/second/antigravity-acp"
        ].enumerated() {
            try write([step(1, input: 1, cached: 0, output: 1)], conversation: "c\(index)", root: root, home: home)
        }

        let roots = AntigravityCostScanner.logRoots(home: home)

        XCTAssertEqual(roots.directories.count, 4)
        XCTAssertTrue(roots.isComplete)
        XCTAssertEqual(try XCTUnwrap(scanCost(home: home)).sessionCount, 4)
    }

    func testMissingRootsAreCompleteAndEmpty() throws {
        let roots = AntigravityCostScanner.logRoots(home: try makeHome())

        XCTAssertTrue(roots.directories.isEmpty)
        XCTAssertTrue(roots.isComplete)
    }

    /// Cached totals are dropped only when the whole corpus was listed, so an
    /// unreadable folder must say it was not.
    func testAnUnreadableRootIsIncompleteAndKeepsItsCachedTotals() throws {
        let home = try makeHome()
        let store = CostScanCacheStore(directory: try makeHome())
        try write([step(1, input: 100, cached: 0, output: 1)], conversation: "a", home: home)
        let first = CostScanSession(cutoff: CostWindow.start(days: 30), options: .unlimited, store: store)
        _ = scan(home: home, session: first)
        _ = first.persist()
        let brain = home.appendingPathComponent(".gemini/antigravity/brain")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: brain.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: brain.path)
        }

        XCTAssertFalse(AntigravityCostScanner.logRoots(home: home).isComplete)
        let second = CostScanSession(cutoff: CostWindow.start(days: 30), options: .unlimited, store: store)
        _ = scan(home: home, session: second)
        _ = second.persist()

        XCTAssertEqual(store.loadAntigravity().records.count, 1)
    }

    /// A folder that cannot even be checked is not a missing one.
    func testALogFolderThatCannotBeCheckedIsIncompleteAndKeepsItsCachedTotals() throws {
        for locked in [".gemini/antigravity", ".gemini/antigravity/brain/a"] {
            let home = try makeHome()
            let store = CostScanCacheStore(directory: try makeHome())
            try write([step(1, input: 100, cached: 0, output: 1)], conversation: "a", home: home)
            let first = CostScanSession(cutoff: CostWindow.start(days: 30), options: .unlimited, store: store)
            _ = scan(home: home, session: first)
            _ = first.persist()
            let folder = home.appendingPathComponent(locked)
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.path)
            addTeardownBlock {
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            }

            XCTAssertFalse(AntigravityCostScanner.logRoots(home: home).isComplete, locked)
            let second = CostScanSession(cutoff: CostWindow.start(days: 30), options: .unlimited, store: store)
            _ = scan(home: home, session: second)
            _ = second.persist()

            XCTAssertEqual(store.loadAntigravity().records.count, 1, locked)
        }
    }

    // MARK: - Summary wiring

    func testSummaryIncludesAntigravityOnlyWhenEnabled() throws {
        let home = try makeHome()
        try write([step(1, input: 100, cached: 0, output: 1)], conversation: "a", home: home)

        let enabled = summary(enabled: [.antigravity], home: home)

        XCTAssertEqual(enabled.costs.map(\.provider), [.antigravity])
        XCTAssertEqual(enabled.dailyUsage.map(\.provider), [.antigravity])
        XCTAssertEqual(enabled.pricing?.verificationDates, ["2026-12-18"])
        XCTAssertTrue(summary(enabled: [], home: home).costs.isEmpty)
    }

    // MARK: - Fixtures

    private func summary(enabled: Set<CostScanProvider>, home: URL) -> CostSummary {
        CostSummaryBuilder.makeScan(
            days: 30,
            enabledProviders: enabled,
            claudeAccounts: [],
            grokAccounts: [],
            session: makeSession(),
            logHome: home
        ).summary
    }

    private func step(
        _ index: Int,
        at date: Date = Date(),
        type: String = "PLANNER_RESPONSE",
        status: String = "DONE",
        model: String? = "gemini-4-neon-high",
        input: Int,
        cached: Int,
        output: Int
    ) -> String {
        let modelField = model.map { "\"model\":\"\($0)\"," } ?? ""
        return """
            {"step_index":\(index),"type":"\(type)","status":"\(status)",\
            "created_at":"\(ISO8601DateFormatter().string(from: date))",\(modelField)\
            "input_tokens":\(input),"cache_read_tokens":\(cached),"output_tokens":\(output)}
            """
    }

    @discardableResult
    private func write(
        _ lines: [String],
        conversation: String,
        root: String = ".gemini/antigravity",
        home: URL
    ) throws -> URL {
        let directory = home.appendingPathComponent(
            "\(root)/brain/\(conversation)/.system_generated/logs",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("transcript.jsonl")
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func makeSession() -> CostScanSession {
        CostScanSession(cutoff: CostWindow.start(days: 30), options: .unlimited)
    }

    private func scan(home: URL, session: CostScanSession) -> ScanWindows<CostScanWindowContext> {
        AntigravityCostScanner.scan(AntigravityCostScanner.logRoots(home: home), session: session)
    }

    private func scanCost(home: URL) -> TokenCost? {
        AntigravityCostScanner.makeCost(from: scan(home: home, session: makeSession()).period)?.0
    }

    private func makeHome() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AntigravityLogs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }
}
