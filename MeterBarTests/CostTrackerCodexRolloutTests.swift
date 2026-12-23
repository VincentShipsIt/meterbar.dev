import XCTest
@testable import MeterBar
import MeterBarShared

/// Codex rollout token accounting: per-event deltas, deduplication, cutoffs and truncated lines.
final class CostTrackerCodexRolloutTests: CostTrackerTestCase {
    // MARK: - Codex rollout scan

    func testScanCodexRolloutsAccumulatesTokenCounts() throws {
        let dir = try writeCodexArchive(lines: [
            codexTokenLine(timestamp: "2026-06-15T10:00:00Z")
        ])
        let cutoff = FlexibleISO8601.date(from: "2026-01-01T00:00:00Z")!
        var context = makeContext(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, since: cutoff, context: &context)

        XCTAssertEqual(context.totals.input, 1_000)
        // output accumulates the reasoning tokens on the daily/model rollups, but
        // `totals` keeps output and reasoning separate.
        XCTAssertEqual(context.totals.output, 500)
        XCTAssertEqual(context.totals.reasoning, 50)
        XCTAssertEqual(context.totals.cacheRead, 200)
        XCTAssertEqual(context.sessionIDs, ["conv-1"])
    }

    func testScanCodexRolloutsKeepsLastTokenUsageAsPerEventDeltas() throws {
        let dir = try writeCodexArchive(lines: [
            codexUsageSelectionLine(timestamp: "2026-06-15T10:00:00Z", lastInput: 100),
            codexUsageSelectionLine(timestamp: "2026-06-15T10:01:00Z", lastInput: 25)
        ])
        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-01-01T00:00:00Z"))
        var context = makeContext(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, since: cutoff, context: &context)

        XCTAssertEqual(context.totals.input, 125)
    }

    func testScanCodexRolloutsDerivesDeltasFromCumulativeTotals() throws {
        let dir = try writeCodexArchive(lines: [
            codexUsageSelectionLine(timestamp: "2026-06-15T10:00:00Z", totalInput: 100),
            codexUsageSelectionLine(timestamp: "2026-06-15T10:01:00Z", totalInput: 150),
            codexUsageSelectionLine(timestamp: "2026-06-15T10:02:00Z", totalInput: 180)
        ])
        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-01-01T00:00:00Z"))
        var context = makeContext(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, since: cutoff, context: &context)

        XCTAssertEqual(context.totals.input, 180)
    }

    func testScanCodexRolloutsKeepsCumulativeBaselineAcrossMixedUsageLines() throws {
        let dir = try writeCodexArchive(lines: [
            codexUsageSelectionLine(timestamp: "2026-06-15T10:00:00Z", lastInput: 100),
            codexUsageSelectionLine(timestamp: "2026-06-15T10:01:00Z", totalInput: 140),
            codexUsageSelectionLine(
                timestamp: "2026-06-15T10:02:00Z", lastInput: 10, totalInput: 150
            )
        ])
        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-01-01T00:00:00Z"))
        var context = makeContext(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, since: cutoff, context: &context)

        XCTAssertEqual(context.totals.input, 150)
    }

    func testScanCodexRolloutsClampsCumulativeCounterDecreaseToZero() throws {
        let dir = try writeCodexArchive(lines: [
            codexUsageSelectionLine(timestamp: "2026-06-15T10:00:00Z", totalInput: 100),
            codexUsageSelectionLine(timestamp: "2026-06-15T10:01:00Z", totalInput: 90),
            codexUsageSelectionLine(timestamp: "2026-06-15T10:02:00Z", totalInput: 110)
        ])
        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-01-01T00:00:00Z"))
        var context = makeContext(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, since: cutoff, context: &context)

        XCTAssertEqual(context.totals.input, 120)
    }

    func testScanCodexRolloutsKeepsCumulativeBaselinesPerSession() throws {
        let dir = try writeCodexArchive(lines: [
            codexUsageSelectionLine(
                timestamp: "2026-06-15T10:00:00Z", conversationID: "conv-a", totalInput: 100
            ),
            codexUsageSelectionLine(
                timestamp: "2026-06-15T10:01:00Z", conversationID: "conv-b", totalInput: 1_000
            ),
            codexUsageSelectionLine(
                timestamp: "2026-06-15T10:02:00Z", conversationID: "conv-a", totalInput: 150
            ),
            codexUsageSelectionLine(
                timestamp: "2026-06-15T10:03:00Z", conversationID: "conv-b", totalInput: 1_050
            )
        ])
        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-01-01T00:00:00Z"))
        var context = makeContext(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, since: cutoff, context: &context)

        XCTAssertEqual(context.totals.input, 1_200)
        XCTAssertEqual(context.sessionIDs, ["conv-a", "conv-b"])
    }

    func testWholeFileAndBudgetedCodexScansMatchForDeferredCumulativeUsage() throws {
        let root = try makeCodexHome()
        let directory = root.appendingPathComponent("sessions", isDirectory: true)
        try writeCodexRollout(in: directory, path: "rollout.jsonl", lines: [
            codexSessionMetaLine(timestamp: "2026-06-15T09:00:00Z"),
            codexUsageSelectionLine(
                timestamp: "2026-06-15T09:00:30Z", model: nil, totalInput: 100
            ),
            codexUsageSelectionLine(
                timestamp: "2026-06-15T09:00:45Z", model: nil, totalInput: 150
            ),
            codexTurnContextLine(timestamp: "2026-06-15T09:01:00Z", model: "gpt-5.6-sol"),
            codexUsageSelectionLine(
                timestamp: "2026-06-15T09:02:00Z", model: nil, totalInput: 180
            )
        ])
        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-01-01T00:00:00Z"))
        var wholeFile = CostScanWindowContext.scanWindows(cutoff: cutoff)
        CostScanFixtureScan.codexRollouts(in: directory, windows: &wholeFile)

        let session = CostScanSession(cutoff: cutoff, options: .unlimited)
        let budgeted = CodexCostScanner.scanRollouts(directories: [directory], session: session)

        XCTAssertEqual(wholeFile.period.totals.input, 180)
        XCTAssertEqual(budgeted.period.totals.input, wholeFile.period.totals.input)
        XCTAssertEqual(budgeted.period.eventKeys, wholeFile.period.eventKeys)
        XCTAssertEqual(budgeted.period.sessionIDs, wholeFile.period.sessionIDs)
    }

    func testScanCodexRolloutsDeduplicatesIdenticalEvents() throws {
        let line = codexTokenLine(timestamp: "2026-06-15T10:00:00Z")
        let dir = try writeCodexArchive(lines: [line, line])
        let cutoff = FlexibleISO8601.date(from: "2026-01-01T00:00:00Z")!
        var context = makeContext(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, since: cutoff, context: &context)

        // Identical events collapse to one via the dedup key.
        XCTAssertEqual(context.totals.input, 1_000)
        XCTAssertEqual(context.totals.output, 500)
    }

    func testScanCodexRolloutsHonorsPerLineCutoff() throws {
        let dir = try writeCodexArchive(lines: [
            codexTokenLine(timestamp: "2025-01-01T00:00:00Z", conversationID: "old", input: 9_999),
            codexTokenLine(timestamp: "2026-06-15T10:00:00Z", conversationID: "new", input: 100)
        ])
        let cutoff = FlexibleISO8601.date(from: "2026-01-01T00:00:00Z")!
        var context = makeContext(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, since: cutoff, context: &context)

        // Only the post-cutoff line is counted.
        XCTAssertEqual(context.totals.input, 100)
        XCTAssertEqual(context.sessionIDs, ["new"])
    }

    /// Rollouts in `~/.codex/sessions` reach 56 MB on a single line. The reader
    /// keeps a bounded prefix of one instead of dropping it, and `token_count`
    /// sits near the front of the record — so the tokens still land. Dropping
    /// the line would silently under-report the session's spend.
    func testScanCodexRolloutsCountsTruncatedTokenCountLines() throws {
        let padding = String(repeating: " ", count: FileLineReader.defaultPrefixBytes)
        let dir = try writeCodexArchive(lines: [
            codexTokenLine(timestamp: "2026-06-15T10:00:00Z") + padding
        ])
        let cutoff = FlexibleISO8601.date(from: "2026-01-01T00:00:00Z")!
        var context = makeContext(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, since: cutoff, context: &context)

        XCTAssertEqual(context.totals.input, 1_000)
        XCTAssertEqual(context.totals.output, 500)
        XCTAssertEqual(context.sessionIDs, ["conv-1"])
    }

    /// An oversized line the prefix cannot explain is skipped, but the rollout
    /// keeps streaming: the usage recorded after it is still counted.
    func testScanCodexRolloutsKeepsScanningPastAnOversizedUnparseableLine() throws {
        let blob = String(repeating: "x", count: FileLineReader.defaultMaxLineBytes + 2_048)
        let oversized = """
        {"timestamp": "2026-06-15T09:00:00Z", "type": "response_item", "payload": \
        {"type": "message", "content": "\(blob)"}}
        """
        let dir = try writeCodexArchive(lines: [
            oversized,
            codexTokenLine(timestamp: "2026-06-15T10:00:00Z", input: 42, output: 7)
        ])
        let cutoff = FlexibleISO8601.date(from: "2026-01-01T00:00:00Z")!
        var context = makeContext(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, since: cutoff, context: &context)

        XCTAssertEqual(context.totals.input, 42)
        XCTAssertEqual(context.totals.output, 7)
    }
}
