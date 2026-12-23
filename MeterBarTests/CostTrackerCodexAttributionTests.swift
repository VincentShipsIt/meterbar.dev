import XCTest
@testable import MeterBar
import MeterBarShared

/// Model, origin and project attribution for Codex rollouts.
final class CostTrackerCodexAttributionTests: CostTrackerTestCase {
    // MARK: - Codex model + origin attribution

    func testScanCodexRolloutsAttributesTurnContextModelAndSessionOriginator() throws {
        // Real `token_count` events carry no model, so the whole Codex spend used
        // to land under "Unknown model"/"Codex CLI". The model lives on the
        // preceding `turn_context`, the front end on the opening `session_meta`.
        let dir = try writeCodexArchive(lines: [
            codexSessionMetaLine(timestamp: "2026-06-15T09:59:00Z", originator: "Codex Desktop"),
            codexTurnContextLine(timestamp: "2026-06-15T09:59:30Z", model: "gpt-5.6-sol"),
            codexUsageLine(timestamp: "2026-06-15T10:00:00Z")
        ])
        let cutoff = FlexibleISO8601.date(from: "2026-01-01T00:00:00Z")!
        var context = makeContext(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, since: cutoff, context: &context)

        XCTAssertEqual(Array(context.modelTotals.keys), ["gpt-5.6-sol"])
        XCTAssertEqual(Array(context.originTotals.keys), ["Codex Desktop"])
        XCTAssertEqual(context.modelTotals["gpt-5.6-sol"]?.input, 1_000)
    }

    /// `session_meta.payload.cwd` is the real, unencoded working directory —
    /// legitimate non-prompt-content field, distinct from anything the user
    /// typed. It's read once per file, same as Claude's directory-derived ID.
    private func codexSessionMetaLineWithCwd(timestamp: String, cwd: String) -> String {
        """
        {"timestamp": "\(timestamp)", "type": "session_meta", "payload": \
        {"id": "conv-1", "originator": "Codex CLI", "cwd": "\(cwd)", "cli_version": "0.0.0"}}
        """
    }

    // MARK: - Codex project attribution (issue #270)

    func testScanCodexRolloutsAttributesUsageToTheSessionMetaCwd() throws {
        let home = ServiceSupport.realHomeDirectory()
        let cwd = "\(home)/www/genfeed/apps/admin"
        let dir = try writeCodexArchive(lines: [
            codexSessionMetaLineWithCwd(timestamp: "2026-06-15T09:59:00Z", cwd: cwd),
            codexUsageLine(timestamp: "2026-06-15T10:00:00Z")
        ])
        let cutoff = FlexibleISO8601.date(from: "2026-01-01T00:00:00Z")!
        var context = makeContext(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, since: cutoff, context: &context)

        XCTAssertEqual(context.projectTotals["www/genfeed/apps/admin"]?.input, 1_000)
        XCTAssertNil(context.projectTotals[CostProjectAttribution.unknownProjectID])
    }

    func testScanCodexRolloutsFallBackToUnknownProjectWithoutSessionMetaCwd() throws {
        // No session_meta at all: nothing to derive a project from.
        let dir = try writeCodexArchive(lines: [
            codexUsageLine(timestamp: "2026-06-15T10:00:00Z")
        ])
        let cutoff = FlexibleISO8601.date(from: "2026-01-01T00:00:00Z")!
        var context = makeContext(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, since: cutoff, context: &context)

        XCTAssertEqual(context.projectTotals[CostProjectAttribution.unknownProjectID]?.input, 1_000)
    }

    func testScanCodexRolloutsNestsPerProjectModelBreakdown() throws {
        let home = ServiceSupport.realHomeDirectory()
        let cwd = "\(home)/www/genfeed/apps/admin"
        let dir = try writeCodexArchive(lines: [
            codexSessionMetaLineWithCwd(timestamp: "2026-06-15T09:59:00Z", cwd: cwd),
            codexTurnContextLine(timestamp: "2026-06-15T09:59:30Z", model: "gpt-5.6-sol"),
            codexUsageLine(timestamp: "2026-06-15T10:00:00Z")
        ])
        let cutoff = FlexibleISO8601.date(from: "2026-01-01T00:00:00Z")!
        var context = makeContext(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, since: cutoff, context: &context)

        XCTAssertEqual(context.projectModelTotals["www/genfeed/apps/admin"]?["gpt-5.6-sol"]?.input, 1_000)

        let day = Calendar.current.startOfDay(
            for: try XCTUnwrap(FlexibleISO8601.date(from: "2026-06-15T10:00:00Z"))
        )
        XCTAssertEqual(context.dailyModelTotals[day]?["gpt-5.6-sol"]?.input, 1_000)
        XCTAssertEqual(context.dailyProjectTotals[day]?["www/genfeed/apps/admin"]?.input, 1_000)
        XCTAssertEqual(
            context.dailyProjectModelTotals[day]?["www/genfeed/apps/admin"]?["gpt-5.6-sol"]?.input,
            1_000
        )

        let (_, dailyRows, _) = try XCTUnwrap(CodexCostScanner.makeCost(from: context))
        let daily = try XCTUnwrap(dailyRows.first)
        XCTAssertEqual(daily.modelBreakdowns?.first?.name, "gpt-5.6-sol")
        XCTAssertEqual(daily.projectBreakdowns?.first?.name, "www/genfeed/apps/admin")
        XCTAssertEqual(daily.projectBreakdowns?.first?.modelBreakdowns.first?.name, "gpt-5.6-sol")
    }

    // Note: `scanSQLiteLogs` (the flat SQLite log format) is `private` with no
    // existing fixture-injection seam — it always reads the real Codex home's
    // `logs_2.sqlite` via `scanSessions`. That format carries no cwd/path field
    // at all, so its call site passes `CostProjectAttribution.unknownProjectID`
    // directly (verified by code inspection in `CodexCostScanner.swift`); the
    // "unknown" bucket behavior itself is exercised above via the rollout path,
    // which shares the same `addUsage` attribution logic.

    func testScanCodexRolloutsFollowsMidSessionModelSwitch() throws {
        let dir = try writeCodexArchive(lines: [
            codexSessionMetaLine(timestamp: "2026-06-15T09:00:00Z"),
            codexTurnContextLine(timestamp: "2026-06-15T09:01:00Z", model: "gpt-5.6-sol"),
            codexUsageLine(timestamp: "2026-06-15T09:02:00Z", input: 100),
            codexTurnContextLine(timestamp: "2026-06-15T09:03:00Z", model: "gpt-5.6-luna"),
            codexUsageLine(timestamp: "2026-06-15T09:04:00Z", input: 7)
        ])
        let cutoff = FlexibleISO8601.date(from: "2026-01-01T00:00:00Z")!
        var context = makeContext(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, since: cutoff, context: &context)

        XCTAssertEqual(context.modelTotals["gpt-5.6-sol"]?.input, 100)
        XCTAssertEqual(context.modelTotals["gpt-5.6-luna"]?.input, 7)
    }

    func testScanCodexRolloutsKeepsUnknownLabelsWithoutContextEvents() throws {
        // A truncated rollout with no session_meta/turn_context still counts its
        // tokens; it just can't name the model or the front end.
        let dir = try writeCodexArchive(lines: [
            codexUsageLine(timestamp: "2026-06-15T10:00:00Z")
        ])
        let cutoff = FlexibleISO8601.date(from: "2026-01-01T00:00:00Z")!
        var context = makeContext(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, since: cutoff, context: &context)

        XCTAssertEqual(Array(context.modelTotals.keys), ["Unknown model"])
        XCTAssertEqual(Array(context.originTotals.keys), ["Codex CLI"])
    }

    func testScanCodexRolloutsNamesModelFromThreadSettingsWhenTurnContextIsMissing() throws {
        let dir = try writeCodexArchive(lines: [
            codexUsageLine(timestamp: "2026-06-15T10:00:00Z", input: 100),
            """
            {"timestamp": "2026-06-15T10:00:01Z", "type": "event_msg", "payload": \
            {"type": "thread_settings_applied", "thread_settings": {"model": "gpt-5.6-sol"}}}
            """
        ])
        let cutoff = FlexibleISO8601.date(from: "2026-01-01T00:00:00Z")!
        var context = makeContext(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, since: cutoff, context: &context)

        XCTAssertEqual(context.modelTotals["gpt-5.6-sol"]?.input, 100)
        XCTAssertNil(context.modelTotals["Unknown model"])
    }

    func testScanCodexRolloutsNamesModelFromNestedTurnContextWhenTopLevelModelIsMissing() throws {
        let dir = try writeCodexArchive(lines: [
            """
            {"timestamp": "2026-06-15T09:59:30Z", "type": "turn_context", "payload": \
            {"collaboration_mode": {"settings": {"model": "gpt-5.6-luna"}}}}
            """,
            codexUsageLine(timestamp: "2026-06-15T10:00:00Z", input: 7)
        ])
        let cutoff = FlexibleISO8601.date(from: "2026-01-01T00:00:00Z")!
        var context = makeContext(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, since: cutoff, context: &context)

        XCTAssertEqual(context.modelTotals["gpt-5.6-luna"]?.input, 7)
        XCTAssertNil(context.modelTotals["Unknown model"])
    }

    func testScanCodexRolloutsAggregatesPerSessionRowsThatReconcileToTheProject() throws {
        let home = ServiceSupport.realHomeDirectory()
        let cwd = "\(home)/www/meterbardev"
        let dir = try writeCodexArchive(lines: [
            codexSessionMetaLineWithCwd(timestamp: "2026-06-15T09:59:00Z", cwd: cwd),
            codexTurnContextLine(timestamp: "2026-06-15T09:59:30Z", model: "gpt-5.6-sol"),
            codexUsageLine(timestamp: "2026-06-15T10:00:00Z", conversationID: "conv-a", input: 100, cached: 0),
            codexUsageLine(timestamp: "2026-06-15T10:01:00Z", conversationID: "conv-a", input: 50, cached: 0)
        ])
        let cutoff = FlexibleISO8601.date(from: "2026-01-01T00:00:00Z")!
        var context = makeContext(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, since: cutoff, context: &context)

        XCTAssertEqual(context.projectSessions["www/meterbardev"]?["conv-a"]?.input, 150)
        XCTAssertEqual(context.projectTotals["www/meterbardev"]?.input, 150)

        let (cost, dailyRows, _) = try XCTUnwrap(CodexCostScanner.makeCost(from: context))
        XCTAssertEqual(cost.sessionBreakdowns.map(\.name), ["conv-a"])
        XCTAssertEqual(cost.sessionBreakdowns.first?.inputTokens, 150)
        XCTAssertEqual(
            cost.sessionBreakdowns.first?.estimatedCostUSD ?? -1,
            cost.projectBreakdowns.first?.estimatedCostUSD ?? -2,
            accuracy: 0.0001
        )
        XCTAssertEqual(cost.projectBreakdowns.first?.sessionBreakdowns.first?.name, "conv-a")
        XCTAssertEqual(dailyRows.first?.sessionBreakdowns?.first?.name, "conv-a")
    }

    func testScanCodexRolloutsDedupsReplayedSessionEvents() throws {
        let dir = try writeCodexArchive(lines: [
            codexTurnContextLine(timestamp: "2026-06-15T09:59:30Z", model: "gpt-5.6-sol"),
            codexUsageLine(timestamp: "2026-06-15T10:00:00Z", conversationID: "conv-a", input: 100, cached: 0),
            codexUsageLine(timestamp: "2026-06-15T10:00:00Z", conversationID: "conv-a", input: 100, cached: 0)
        ])
        let cutoff = FlexibleISO8601.date(from: "2026-01-01T00:00:00Z")!
        var context = makeContext(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, since: cutoff, context: &context)

        XCTAssertEqual(context.projectSessions[CostProjectAttribution.unknownProjectID]?["conv-a"]?.input, 100)
        XCTAssertEqual(context.totals.input, 100)
    }

    func testScanCodexRolloutsPrefersEventModelOverTurnContext() throws {
        // Older rollouts stamped the model onto the event itself; when both are
        // present the event wins because it is the more specific record.
        let dir = try writeCodexArchive(lines: [
            codexTurnContextLine(timestamp: "2026-06-15T09:59:30Z", model: "gpt-5.6-sol"),
            codexTokenLine(timestamp: "2026-06-15T10:00:00Z", model: "gpt-5.5")
        ])
        let cutoff = FlexibleISO8601.date(from: "2026-01-01T00:00:00Z")!
        var context = makeContext(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, since: cutoff, context: &context)

        XCTAssertEqual(Array(context.modelTotals.keys), ["gpt-5.5"])
    }

    func testScanCodexRolloutsResetsAttributionBetweenFiles() throws {
        // Streaming state is per file: one rollout's model must not leak into a
        // sibling that never declares one.
        let root = try makeCodexHome()
        let dir = root.appendingPathComponent("archived_sessions", isDirectory: true)
        try writeCodexRollout(in: dir, path: "a.jsonl", lines: [
            codexSessionMetaLine(timestamp: "2026-06-15T09:00:00Z", originator: "Codex Desktop"),
            codexTurnContextLine(timestamp: "2026-06-15T09:01:00Z", model: "gpt-5.6-sol"),
            codexUsageLine(timestamp: "2026-06-15T09:02:00Z", conversationID: "conv-a", input: 100)
        ])
        try writeCodexRollout(in: dir, path: "b.jsonl", lines: [
            codexUsageLine(timestamp: "2026-06-15T09:05:00Z", conversationID: "conv-b", input: 7)
        ])
        let cutoff = FlexibleISO8601.date(from: "2026-01-01T00:00:00Z")!
        var context = makeContext(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, since: cutoff, context: &context)

        XCTAssertEqual(context.modelTotals["gpt-5.6-sol"]?.input, 100)
        XCTAssertEqual(context.modelTotals["Unknown model"]?.input, 7)
        XCTAssertEqual(context.originTotals["Codex Desktop"]?.input, 100)
        XCTAssertEqual(context.originTotals["Codex CLI"]?.input, 7)
    }

    /// Codex emits the first `token_count` events of a session *before* the
    /// first `turn_context`, so forward-only attribution orphaned them even
    /// though the same file names the model seconds later. Measured against the
    /// 400 most recent live rollouts, that was 100% of the "Unknown model" row.
    func testScanCodexRolloutsBackfillsUsageEmittedBeforeTheFirstTurnContext() throws {
        let dir = try writeCodexArchive(lines: [
            codexSessionMetaLine(timestamp: "2026-06-15T09:00:00Z"),
            codexUsageLine(timestamp: "2026-06-15T09:00:30Z", input: 100),
            codexTurnContextLine(timestamp: "2026-06-15T09:01:00Z", model: "gpt-5.6-sol"),
            codexUsageLine(timestamp: "2026-06-15T09:02:00Z", input: 7)
        ])
        let cutoff = FlexibleISO8601.date(from: "2026-01-01T00:00:00Z")!
        var context = makeContext(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, since: cutoff, context: &context)

        XCTAssertEqual(context.modelTotals["gpt-5.6-sol"]?.input, 107)
        XCTAssertNil(context.modelTotals["Unknown model"], "the file names the model — nothing is unknown")
    }

    /// Back-fill reaches backwards only as far as the *first* model the file
    /// declares. A later switch must not relabel the events that preceded it.
    func testScanCodexRolloutsBackfillStopsAtTheFirstModel() throws {
        let dir = try writeCodexArchive(lines: [
            codexSessionMetaLine(timestamp: "2026-06-15T09:00:00Z"),
            codexUsageLine(timestamp: "2026-06-15T09:00:30Z", input: 100),
            codexTurnContextLine(timestamp: "2026-06-15T09:01:00Z", model: "gpt-5.6-sol"),
            codexUsageLine(timestamp: "2026-06-15T09:02:00Z", input: 7),
            codexTurnContextLine(timestamp: "2026-06-15T09:03:00Z", model: "gpt-5.6-luna"),
            codexUsageLine(timestamp: "2026-06-15T09:04:00Z", input: 3)
        ])
        let cutoff = FlexibleISO8601.date(from: "2026-01-01T00:00:00Z")!
        var context = makeContext(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, since: cutoff, context: &context)

        XCTAssertEqual(context.modelTotals["gpt-5.6-sol"]?.input, 107)
        XCTAssertEqual(context.modelTotals["gpt-5.6-luna"]?.input, 3)
    }

    /// The pending buffer is per file, like the rollout context itself: a
    /// sibling's model must not name events the truncated file never explained.
    func testScanCodexRolloutsDoesNotBackfillAcrossFiles() throws {
        let root = try makeCodexHome()
        let dir = root.appendingPathComponent("archived_sessions", isDirectory: true)
        try writeCodexRollout(in: dir, path: "a.jsonl", lines: [
            codexUsageLine(timestamp: "2026-06-15T09:02:00Z", conversationID: "conv-a", input: 100)
        ])
        try writeCodexRollout(in: dir, path: "b.jsonl", lines: [
            codexTurnContextLine(timestamp: "2026-06-15T09:04:00Z", model: "gpt-5.6-sol"),
            codexUsageLine(timestamp: "2026-06-15T09:05:00Z", conversationID: "conv-b", input: 7)
        ])
        let cutoff = FlexibleISO8601.date(from: "2026-01-01T00:00:00Z")!
        var context = makeContext(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, since: cutoff, context: &context)

        XCTAssertEqual(context.modelTotals["Unknown model"]?.input, 100)
        XCTAssertEqual(context.modelTotals["gpt-5.6-sol"]?.input, 7)
    }

    /// Back-filled events keep their own timestamps, so the daily rollups the
    /// charts read must land on each event's day rather than the flush's.
    func testScanCodexRolloutsBackfillKeepsPerEventDayPlacement() throws {
        let dir = try writeCodexArchive(lines: [
            codexUsageLine(timestamp: "2026-06-14T12:00:00Z", input: 100),
            codexTurnContextLine(timestamp: "2026-06-16T11:00:00Z", model: "gpt-5.6-sol"),
            codexUsageLine(timestamp: "2026-06-16T12:00:00Z", input: 7)
        ])
        let cutoff = FlexibleISO8601.date(from: "2026-01-01T00:00:00Z")!
        var context = makeContext(cutoff: cutoff)

        CostScanFixtureScan.codexRollouts(in: dir, since: cutoff, context: &context)

        let firstDay = Calendar.current.startOfDay(
            for: try XCTUnwrap(FlexibleISO8601.date(from: "2026-06-14T12:00:00Z"))
        )
        let secondDay = Calendar.current.startOfDay(
            for: try XCTUnwrap(FlexibleISO8601.date(from: "2026-06-16T12:00:00Z"))
        )
        XCTAssertNotEqual(firstDay, secondDay)
        XCTAssertEqual(context.dailyModelTotals[firstDay]?["gpt-5.6-sol"]?.input, 100)
        XCTAssertEqual(context.dailyModelTotals[secondDay]?["gpt-5.6-sol"]?.input, 7)
    }
}
