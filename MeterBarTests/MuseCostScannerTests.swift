import XCTest
@testable import MeterBar
@testable import MeterBarShared

/// Muse Code logs each model call once as `model_completed`, then repeats the
/// same tokens in several roll-ups. Every fixture here is synthetic.
final class MuseCostScannerTests: XCTestCase {
    // MARK: - Token semantics

    /// Cached tokens sit inside `input_tokens` and reasoning inside
    /// `output_tokens`; adding either again would inflate the total.
    func testCachedAndReasoningTokensAreNotCountedTwice() throws {
        let root = try makeDirectory()
        try write([completed(input: 1_000_000, cached: 900_000, output: 100_000, reasoning: 60_000)], in: root)

        let cost = try XCTUnwrap(scanCost(root))

        XCTAssertEqual(cost.provider, .museCode)
        XCTAssertEqual(cost.inputTokens, 100_000)
        XCTAssertEqual(cost.cacheReadTokens, 900_000)
        XCTAssertEqual(cost.outputTokens, 100_000)
        XCTAssertEqual(cost.totalTokens, 1_100_000)
        XCTAssertEqual(cost.estimatedCostUSD, 0.4 + 0.18 + 2.0, accuracy: 1e-9)
    }

    func testAModelWithoutAVerifiedPriceKeepsItsTokensAtZeroCost() throws {
        let root = try makeDirectory()
        try write(
            [
                completed(id: 1, model: "muse-spark-1.3", input: 500, output: 5),
                completed(id: 2, input: 1_000_000, output: 0)
            ],
            in: root
        )

        let cost = try XCTUnwrap(scanCost(root))

        XCTAssertEqual(cost.inputTokens, 1_000_500)
        XCTAssertEqual(cost.estimatedCostUSD, 4, accuracy: 1e-9)
        XCTAssertEqual(
            cost.modelBreakdowns.first { $0.name == "muse-spark-1.3" }?.estimatedCostUSD,
            0
        )
    }

    // MARK: - What counts

    func testRollUpsAndRetainedWrappersAreIgnored() throws {
        let root = try makeDirectory()
        let call = completed(input: 100, output: 10)
        let usage = "{\"input_tokens\":100,\"output_tokens\":10,\"model_completed\":1}"
        let rollUps = [
            "goal_usage_attribution", "runtime_observed", "workflow_child_lifecycle", "automated_review_completed"
        ].map { "{\"recorded_at\":\(micros(Date())),\"payload\":{\"event\":{\"kind\":\"\($0)\",\"usage\":\(usage)}}}" }
        let wrappers = ["retained_frame", "retained_marker"].map {
            "{\"recorded_at\":\(micros(Date())),\"payload\":{\"kind\":\"\($0)\",\"record\":\(call)}}"
        }
        try write([call] + rollUps + wrappers, in: root)

        let cost = try XCTUnwrap(scanCost(root))

        XCTAssertEqual(cost.inputTokens, 100)
        XCTAssertEqual(cost.outputTokens, 10)
    }

    func testSubagentsAndReviewsCountAsPartOfTheirSession() throws {
        let root = try makeDirectory()
        try write([completed(id: 1, input: 100, output: 1)], in: root)
        try write([completed(id: 2, input: 20, output: 1)], to: "subagent/child/session.jsonl", in: root)
        try write([completed(id: 3, model: nil, input: 3, output: 1)], to: "approval-review/r.jsonl", in: root)

        let cost = try XCTUnwrap(scanCost(root))

        XCTAssertEqual(cost.inputTokens, 123)
        XCTAssertEqual(cost.sessionCount, 1)
    }

    func testDamagedRecordsAreDroppedWithoutLosingTheRestOfTheFile() throws {
        let root = try makeDirectory()
        try write(
            [
                "{\"model_completed\": nope",
                completed(id: 1, input: -1, output: 1),
                completed(id: 2, input: Int.max, output: 1),
                completed(id: 3, input: 7, output: 1)
            ],
            in: root
        )

        XCTAssertEqual(try XCTUnwrap(scanCost(root)).inputTokens, 7)
    }

    /// Two calls a microsecond apart are two calls, even with equal counts.
    func testEqualCallsAtDifferentMicrosecondsBothCount() throws {
        let root = try makeDirectory()
        try write([completed(id: 1, input: 100, output: 1), completed(id: 2, input: 100, output: 1)], in: root)

        XCTAssertEqual(try XCTUnwrap(scanCost(root)).inputTokens, 200)
    }

    // MARK: - Review model

    func testAReviewTakesItsModelFromTheStatusEvent() throws {
        let root = try makeDirectory()
        try write(
            [status(model: "muse-wonder-1.0"), completed(model: nil, input: 1_000_000, output: 0)],
            to: "approval-review/r.jsonl",
            in: root
        )

        let cost = try XCTUnwrap(scanCost(root))

        XCTAssertEqual(cost.modelBreakdowns.map(\.name), ["muse-wonder-1.0"])
        XCTAssertEqual(cost.estimatedCostUSD, 4, accuracy: 1e-9)
    }

    func testAReviewThatNamesNoModelStaysUnpriced() throws {
        let root = try makeDirectory()
        try write([completed(model: nil, input: 1_000, output: 1)], to: "approval-review/r.jsonl", in: root)

        let cost = try XCTUnwrap(scanCost(root))

        XCTAssertEqual(cost.inputTokens, 1_000)
        XCTAssertEqual(cost.estimatedCostUSD, 0)
    }

    /// The status line is read once. A later refresh starts after it, so the
    /// model has to come from the cache.
    func testTheReviewModelSurvivesAResumedRead() throws {
        let root = try makeDirectory()
        let store = CostScanCacheStore(directory: try makeDirectory())
        let cutoff = CostWindow.start(days: 30)
        let url = try write(
            [status(model: "muse-wonder-1.0"), completed(id: 1, model: nil, input: 1_000_000, output: 0)],
            to: "approval-review/r.jsonl",
            in: root
        )
        let first = CostScanSession(cutoff: cutoff, options: .unlimited, store: store)
        _ = MuseCostScanner.scanRoots([root], session: first)
        XCTAssertEqual(first.persist().outcome(for: .muse), .persisted)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: store.directory.appendingPathComponent(CostScanCacheStore.museFileName).path
            )
        )

        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((completed(id: 2, model: nil, input: 1_000_000, output: 0) + "\n").utf8))
        try handle.close()
        let second = CostScanSession(cutoff: cutoff, options: .unlimited, store: store)

        let period = MuseCostScanner.scanRoots([root], session: second).period
        XCTAssertEqual(period.totals.input, 2_000_000)
        XCTAssertEqual(period.totals.estimatedCostUSD, 8, accuracy: 1e-9)
    }

    // MARK: - Review time

    /// Every review file starts its `recorded_at` at the same placeholder
    /// instant. The real start time is in the id that caused the first record.
    func testAReviewIsDatedByItsCauseNotItsPlaceholderClock() throws {
        let root = try makeDirectory()
        let started = Date().addingTimeInterval(-2 * 86_400)
        try writeReview("r", started: started, input: 100, in: root)

        let period = MuseCostScanner.scanRoots([root], session: makeSession()).period

        XCTAssertEqual(period.totals.input, 100)
        XCTAssertEqual(period.earliestDate.timeIntervalSince(started), 0, accuracy: 0.01)
        XCTAssertEqual(period.latestDate.timeIntervalSince(started), 0, accuracy: 0.01)
    }

    func testAReviewWithoutATimedCauseIsDatedByItsFile() throws {
        let modified = Date().addingTimeInterval(-3 * 86_400)
        for cause in [nil, "not-a-uuid", "0b5cf1f2-6a50-4c0e-9d52-0d6f3f4b8a11"] {
            let root = try makeDirectory()
            let url = try write(
                [opening(cause: cause), completed(at: placeholder, model: nil, input: 100, output: 1)],
                to: "approval-review/r.jsonl",
                in: root
            )
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)

            let period = MuseCostScanner.scanRoots([root], session: makeSession()).period

            XCTAssertEqual(period.totals.input, 100)
            XCTAssertEqual(period.latestDate.timeIntervalSince(modified), 0, accuracy: 0.01)
        }
    }

    /// Two reviews share the placeholder clock, so equal counts at the same
    /// position are still two calls.
    func testReviewsOnTheSamePlaceholderClockBothCount() throws {
        let root = try makeDirectory()
        let started = Date().addingTimeInterval(-60)
        try writeReview("a", started: started, input: 100, in: root)
        try writeReview("b", started: started.addingTimeInterval(1), input: 100, in: root)

        XCTAssertEqual(try XCTUnwrap(scanCost(root)).inputTokens, 200)
    }

    /// A copied file keeps the same cause, so its calls land on the same times.
    func testACopiedReviewCountsOnce() throws {
        let root = try makeDirectory()
        let started = Date().addingTimeInterval(-60)
        try writeReview("a", started: started, input: 100, in: root)
        try writeReview("b", started: started, input: 100, in: root)

        XCTAssertEqual(try XCTUnwrap(scanCost(root)).inputTokens, 100)
    }

    /// The opening record is read once, so its time has to come from the cache.
    func testTheReviewTimeSurvivesAResumedRead() throws {
        let root = try makeDirectory()
        let store = CostScanCacheStore(directory: try makeDirectory())
        let cutoff = CostWindow.start(days: 30)
        let started = Date().addingTimeInterval(-2 * 86_400)
        let url = try writeReview("r", started: started, input: 100, in: root)
        let first = CostScanSession(cutoff: cutoff, options: .unlimited, store: store)
        _ = MuseCostScanner.scanRoots([root], session: first)
        XCTAssertEqual(first.persist().outcome(for: .muse), .persisted)

        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        let next = completed(at: placeholder, id: 9, model: nil, input: 20, output: 1)
        try handle.write(contentsOf: Data((next + "\n").utf8))
        try handle.close()
        let second = CostScanSession(cutoff: cutoff, options: .unlimited, store: store)

        let period = MuseCostScanner.scanRoots([root], session: second).period
        XCTAssertEqual(period.totals.input, 120)
        XCTAssertEqual(period.latestDate.timeIntervalSince(started), 0, accuracy: 0.01)
    }

    // MARK: - Windows and wiring

    func testOldCallsCountTowardLifetimeButNotThePeriod() throws {
        let root = try makeDirectory()
        try write(
            [
                completed(at: Date().addingTimeInterval(-60 * 86_400), id: 1, input: 1_000, output: 1),
                completed(id: 2, input: 1, output: 1)
            ],
            in: root
        )

        let windows = MuseCostScanner.scanRoots([root], session: makeSession())

        XCTAssertEqual(windows.period.totals.input, 1)
        XCTAssertEqual(windows.lifetime.totals.input, 1_001)
    }

    func testSummaryIncludesMuseOnlyWhenEnabled() throws {
        let home = try makeDirectory()
        let root = try XCTUnwrap(MuseCostScanner.sessionRoots(home: home).first)
        try write([completed(input: 100, output: 1)], in: root)

        let enabled = summary(enabled: [.muse], home: home)

        XCTAssertEqual(enabled.costs.map(\.provider), [.museCode])
        XCTAssertEqual(enabled.dailyUsage.map(\.provider), [.museCode])
        XCTAssertEqual(enabled.pricing?.verificationDates, ["2026-12-18"])
        XCTAssertTrue(summary(enabled: [], home: home).costs.isEmpty)
    }

    /// Cached totals are dropped only when the folder is known to be gone.
    func testARootThatCannotBeCheckedKeepsItsCachedTotals() throws {
        let parent = try makeDirectory()
        let root = parent.appendingPathComponent("sessions", isDirectory: true)
        let store = CostScanCacheStore(directory: try makeDirectory())
        try write([completed(input: 100, output: 1)], in: root)
        func scan() {
            let session = CostScanSession(cutoff: CostWindow.start(days: 30), options: .unlimited, store: store)
            _ = MuseCostScanner.scanRoots([root], session: session)
            _ = session.persist()
        }
        scan()
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: parent.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path)
        }

        scan()
        XCTAssertEqual(store.loadMuse().records.count, 1)
    }

    func testAMissingRootPublishesNoRow() throws {
        XCTAssertNil(scanCost(try makeDirectory().appendingPathComponent("absent")))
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

    private func micros(_ date: Date) -> Int { Int(date.timeIntervalSince1970 * 1_000_000) }

    /// One call. `id` offsets the time by microseconds so calls stay distinct.
    private func completed(
        at date: Date = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)),
        id: Int = 0,
        model: String? = "muse-wonder-1.0",
        input: Int,
        cached: Int = 0,
        output: Int,
        reasoning: Int = 0
    ) -> String {
        let modelField = model.map { "\"model\":\"\($0)\"," } ?? ""
        return """
            {"recorded_at":\(micros(date) + id),"payload":{"event":{"kind":"model_completed",\(modelField)\
            "usage":{"input_tokens":\(input),"output_tokens":\(output),"cached_tokens":\(cached),\
            "cache_read_tokens":\(cached),"cache_write_tokens":0,"reasoning_tokens":\(reasoning)}}}}
            """
    }

    private func status(model: String) -> String {
        """
        {"recorded_at":\(micros(Date())),"payload":{"event":{"kind":"status","details":{"facets":\
        ["text",{"detail":"text"},{"detail":{"model":"\(model)"}}]}}}}
        """
    }

    /// The instant every review file claims to start at.
    private var placeholder: Date { Date(timeIntervalSince1970: 1_780_531_500) }

    private func opening(cause: String?) -> String {
        let causeField = cause.map { "\"causation_id\":\"\($0)\"," } ?? ""
        return "{\"recorded_at\":\(micros(placeholder)),\(causeField)\"payload\":{\"kind\":\"opened\"}}"
    }

    @discardableResult
    private func writeReview(_ name: String, started: Date, input: Int, in root: URL) throws -> URL {
        let time = String(format: "%012llx", UInt64(started.timeIntervalSince1970 * 1_000))
        let cause = "\(time.prefix(8))-\(time.suffix(4))-7000-8000-000000000000"
        return try write(
            [opening(cause: cause), completed(at: placeholder, id: 5, model: nil, input: input, output: 1)],
            to: "approval-review/\(name).jsonl",
            in: root
        )
    }

    @discardableResult
    private func write(_ lines: [String], to file: String = "session.jsonl", in root: URL) throws -> URL {
        let url = root.appendingPathComponent("2026/10/13/session-a/\(file)")
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func makeSession() -> CostScanSession {
        CostScanSession(cutoff: CostWindow.start(days: 30), options: .unlimited)
    }

    private func scanCost(_ root: URL) -> TokenCost? {
        MuseCostScanner.makeCost(from: MuseCostScanner.scanRoots([root], session: makeSession()).period)?.0
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MuseLogs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }
}
