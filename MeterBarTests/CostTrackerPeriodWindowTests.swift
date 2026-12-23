import XCTest
@testable import MeterBar
import MeterBarShared

/// Period and lifetime windows cut from a single pass, including truncated-line salvage.
final class CostTrackerPeriodWindowTests: CostTrackerTestCase {
    // MARK: - Period/lifetime windows (single-pass scan)

    func testParseSessionWindowsSplitsPeriodFromLifetime() throws {
        let url = try writeSessionFile(lines: [
            eventLine(timestamp: "2026-05-01T10:00:00.000Z", messageID: "old", requestID: "old",
                      input: 10, output: 1),
            eventLine(timestamp: "2026-07-01T10:00:00.000Z", messageID: "new", requestID: "new",
                      input: 42, output: 8)
        ])
        let cutoff = FlexibleISO8601.date(from: "2026-06-01T00:00:00Z")!

        let windows = ClaudeCostScanner.parseSessionWindows(at: url, since: cutoff)

        XCTAssertEqual(windows.period.input, 42)
        XCTAssertEqual(windows.period.output, 8)
        XCTAssertEqual(windows.lifetime.input, 52)
        XCTAssertEqual(windows.lifetime.output, 9)
        XCTAssertEqual(windows.period.sessions, 1)
        XCTAssertEqual(windows.lifetime.sessions, 1)
    }

    func testParseSessionWindowsMatchesTwoSeparateScans() throws {
        // The whole point of the single-pass rewrite: one traversal must produce
        // exactly what two independently-cutoff traversals used to produce.
        let url = try writeSessionFile(lines: [
            eventLine(timestamp: "2026-05-01T10:00:00.000Z", messageID: "a", requestID: "a",
                      input: 1_000_000, output: 0),
            eventLine(timestamp: "2026-07-01T10:00:00.000Z", messageID: "b", requestID: "b",
                      input: 1_000_000, output: 0)
        ])
        let cutoff = FlexibleISO8601.date(from: "2026-06-01T00:00:00Z")!

        let windows = ClaudeCostScanner.parseSessionWindows(at: url, since: cutoff)
        let period = ClaudeCostScanner.parseSessionFile(at: url, since: cutoff)
        let lifetime = ClaudeCostScanner.parseSessionFile(at: url, since: .distantPast)

        XCTAssertEqual(windows.period.input, period.input)
        XCTAssertEqual(windows.period.estimatedCost, period.estimatedCost, accuracy: 0.0001)
        XCTAssertEqual(windows.lifetime.input, lifetime.input)
        XCTAssertEqual(windows.lifetime.estimatedCost, lifetime.estimatedCost, accuracy: 0.0001)
        // period ⊆ lifetime is structural, not incidental.
        XCTAssertEqual(windows.lifetime.input, 2_000_000)
        XCTAssertEqual(windows.period.input, 1_000_000)
    }

    func testParseSessionWindowsDeduplicatesWithinEachWindow() throws {
        // A retried event whose duplicate straddles the cutoff. Deduplicating
        // once across the whole file and filtering afterwards would let the
        // pre-cutoff copy win and change the period total, so each window keeps
        // its own dedup map.
        let url = try writeSessionFile(lines: [
            eventLine(timestamp: "2026-07-01T10:00:00.000Z", input: 100, output: 50),
            eventLine(timestamp: "2026-05-01T10:00:00.000Z", input: 7, output: 3)
        ])
        let cutoff = FlexibleISO8601.date(from: "2026-06-01T00:00:00Z")!

        let windows = ClaudeCostScanner.parseSessionWindows(at: url, since: cutoff)

        // Period only ever saw the in-window copy.
        XCTAssertEqual(windows.period.input, 100)
        XCTAssertEqual(windows.period.output, 50)
        // Lifetime saw both copies as one event; last line in the file wins,
        // matching what a `.distantPast` scan produces today.
        XCTAssertEqual(windows.lifetime.input, 7)
        XCTAssertEqual(windows.lifetime.output, 3)
    }

    func testParseSessionWindowsTracksEarliestAndLatestPerWindow() throws {
        let url = try writeSessionFile(lines: [
            eventLine(timestamp: "2026-05-01T10:00:00.000Z", messageID: "old", requestID: "old"),
            eventLine(timestamp: "2026-07-01T10:00:00.000Z", messageID: "new", requestID: "new")
        ])
        let cutoff = FlexibleISO8601.date(from: "2026-06-01T00:00:00Z")!

        let windows = ClaudeCostScanner.parseSessionWindows(at: url, since: cutoff)

        XCTAssertEqual(windows.period.earliest, FlexibleISO8601.date(from: "2026-07-01T10:00:00.000Z"))
        XCTAssertEqual(windows.lifetime.earliest, FlexibleISO8601.date(from: "2026-05-01T10:00:00.000Z"))
        XCTAssertEqual(windows.lifetime.latest, FlexibleISO8601.date(from: "2026-07-01T10:00:00.000Z"))
    }

    /// Mirrors the key order of a real Claude transcript record: `content` sits
    /// ahead of `usage` inside `message`, and the top-level `timestamp` trails
    /// the whole message object. Both fields a usage event needs are therefore
    /// past the prefix cut once `content` is large. Nothing pads the line after
    /// its closing brace — padding is what made the older truncation fixtures
    /// salvageable by accident.
    private func oversizedEventLine(
        timestamp: String,
        contentBytes: Int,
        messageID: String = "msg_big",
        requestID: String = "req_big",
        model: String = "claude-sonnet-4-5",
        input: Int = 100,
        output: Int = 50
    ) -> String {
        let blob = String(repeating: "a", count: contentBytes)
        return """
        {"parentUuid": "p-1", "isSidechain": false, "message": {"model": "\(model)", "id": "\(messageID)", \
        "type": "message", "role": "assistant", "content": [{"type": "text", "text": "\(blob)"}], \
        "stop_reason": "end_turn", "stop_sequence": null, \
        "usage": {"input_tokens": \(input), "output_tokens": \(output), \
        "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0}}, \
        "requestId": "\(requestID)", "type": "assistant", "uuid": "u-1", "timestamp": "\(timestamp)"}
        """
    }

    func testParseSessionWindowsCountsUsageStrandedPastTheTruncationCap() throws {
        let url = try writeSessionFile(lines: [
            oversizedEventLine(
                timestamp: "2026-07-01T10:00:00.000Z",
                contentBytes: FileLineReader.defaultMaxLineBytes + 4_096,
                input: 900,
                output: 90
            ),
            eventLine(
                timestamp: "2026-07-01T11:00:00.000Z",
                messageID: "small",
                requestID: "small",
                input: 100,
                output: 10
            )
        ])
        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-06-01T00:00:00Z"))

        let windows = ClaudeCostScanner.parseSessionWindows(at: url, since: cutoff)

        XCTAssertEqual(windows.period.input, 1_000)
        XCTAssertEqual(windows.period.output, 100)
        XCTAssertEqual(windows.lifetime.input, 1_000)
        XCTAssertEqual(windows.period.models["claude-sonnet-4-5"]?.input, 1_000)
    }

    func testSalvagedUsageIsDeduplicatedAgainstItsUntruncatedCopy() throws {
        // A retried record can land once small and once oversized. The salvage
        // path has to recover the same `messageID:requestID` key, or the spend
        // is counted twice.
        let url = try writeSessionFile(lines: [
            eventLine(
                timestamp: "2026-07-01T10:00:00.000Z",
                messageID: "msg_big",
                requestID: "req_big",
                input: 900,
                output: 90
            ),
            oversizedEventLine(
                timestamp: "2026-07-01T10:00:01.000Z",
                contentBytes: FileLineReader.defaultMaxLineBytes + 4_096,
                input: 900,
                output: 90
            )
        ])
        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-06-01T00:00:00Z"))

        let windows = ClaudeCostScanner.parseSessionWindows(at: url, since: cutoff)

        XCTAssertEqual(windows.period.input, 900)
        XCTAssertEqual(windows.period.output, 90)
    }

    func testTruncatedLineWithNoRecoverableUsageIsSkippedWithoutDisturbingTheScan() throws {
        let blob = String(repeating: "a", count: FileLineReader.defaultMaxLineBytes + 4_096)
        let url = try writeSessionFile(lines: [
            #"{"type": "user", "message": {"role": "user", "content": "\#(blob)"}}"#,
            eventLine(
                timestamp: "2026-07-01T11:00:00.000Z",
                messageID: "after",
                requestID: "after",
                input: 12,
                output: 3
            )
        ])
        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-06-01T00:00:00Z"))

        let windows = ClaudeCostScanner.parseSessionWindows(at: url, since: cutoff)

        XCTAssertEqual(windows.period.input, 12)
        XCTAssertEqual(windows.period.output, 3)
    }

    func testBudgetedScanCountsUsageStrandedPastTheTruncationCap() throws {
        let root = try makeTranscriptRoot()
        try writeTranscript(in: root, name: "session.jsonl", modifiedAgo: 0, lines: [
            oversizedEventLine(
                timestamp: "2026-07-01T10:00:00.000Z",
                contentBytes: FileLineReader.defaultMaxLineBytes + 4_096,
                input: 900,
                output: 90
            )
        ])
        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-06-01T00:00:00Z"))
        let session = CostScanSession(cutoff: cutoff, options: .unlimited)

        let windows = ClaudeCostScanner.scanRoots([root], session: session)

        XCTAssertEqual(windows.period.input, 900)
        XCTAssertEqual(windows.period.output, 90)
    }

    func testScanCodexRolloutWindowsSplitPeriodFromLifetime() throws {
        let dir = try writeCodexArchive(lines: [
            codexTokenLine(timestamp: "2025-01-01T00:00:00Z", conversationID: "old", input: 9_000),
            codexTokenLine(timestamp: "2026-06-15T10:00:00Z", conversationID: "new", input: 100)
        ])
        let cutoff = FlexibleISO8601.date(from: "2026-01-01T00:00:00Z")!
        var windows = CostScanWindowContext.scanWindows(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, windows: &windows)

        XCTAssertEqual(windows.period.totals.input, 100)
        XCTAssertEqual(windows.period.sessionIDs, ["new"])
        XCTAssertEqual(windows.lifetime.totals.input, 9_100)
        XCTAssertEqual(windows.lifetime.sessionIDs, ["new", "old"])
    }

    func testScanCodexRolloutWindowsDeduplicateIndependently() throws {
        let line = codexTokenLine(timestamp: "2026-06-15T10:00:00Z")
        let dir = try writeCodexArchive(lines: [line, line])
        let cutoff = FlexibleISO8601.date(from: "2026-01-01T00:00:00Z")!
        var windows = CostScanWindowContext.scanWindows(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, windows: &windows)

        XCTAssertEqual(windows.period.totals.input, 1_000)
        XCTAssertEqual(windows.lifetime.totals.input, 1_000)
    }
}
