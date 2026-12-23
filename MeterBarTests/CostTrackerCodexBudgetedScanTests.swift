import XCTest
@testable import MeterBar
import MeterBarShared

/// Byte-budgeted, resumable Codex rollout scans.
final class CostTrackerCodexBudgetedScanTests: CostTrackerTestCase {
    // MARK: - Budgeted Codex rollout scan

    func testRolloutSessionIDIdentifiesTheArchivedCopyOfALiveRollout() {
        let id = UUID()
        let live = URL(fileURLWithPath: "/codex/sessions/2026/06/15/\(codexRolloutName(sessionID: id))")
        let archived = URL(fileURLWithPath: "/codex/archived_sessions/\(codexRolloutName(sessionID: id))")

        XCTAssertEqual(
            CodexCostScanner.rolloutSessionID(for: live),
            CodexCostScanner.rolloutSessionID(for: archived)
        )
        XCTAssertEqual(CodexCostScanner.rolloutSessionID(for: live), id.uuidString.lowercased())
    }

    func testRolloutSessionIDFallsBackToTheWholeStemWithoutAUUIDSuffix() {
        let legacy = URL(fileURLWithPath: "/codex/archived_sessions/rollout-conv-x.jsonl")

        XCTAssertEqual(CodexCostScanner.rolloutSessionID(for: legacy), "rollout-conv-x")
    }

    /// The duplicate the fold fallback exists for. Reading only one copy is what
    /// keeps the fallback — and its unbudgeted re-parse — off the hot path
    /// entirely.
    func testBudgetedCodexScanReadsOnlyOneCopyOfADuplicatedRollout() throws {
        let root = try makeCodexHome()
        let name = codexRolloutName(sessionID: UUID())
        let lines = [
            codexTurnContextLine(timestamp: "2026-06-15T09:01:00Z", model: "gpt-5.6-sol"),
            codexUsageLine(timestamp: "2026-06-15T09:02:00Z", conversationID: "conv-x", input: 100)
        ]
        try writeCodexRollout(in: root, path: "archived_sessions/\(name)", modifiedAgo: 60, lines: lines)
        let live = try writeCodexRollout(
            in: root, path: "sessions/2026/06/15/\(name)", modifiedAgo: 0, lines: lines
        )
        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-01-01T00:00:00Z"))
        let session = CostScanSession(cutoff: cutoff, options: .unlimited)

        let windows = CodexCostScanner.scanRollouts(
            directories: CodexCostScanner.rolloutDirectories(in: root), session: session
        )

        XCTAssertTrue(session.isComplete)
        XCTAssertEqual(windows.period.totals.input, 100)
        // The copy still being appended to is the one worth caching an offset
        // against.
        XCTAssertEqual(Set(session.codex.records.keys), [live.standardizedFileURL.path])
    }

    /// A live rollout keeps growing after it is archived, so the longer copy is
    /// the one that carries every event.
    func testBudgetedCodexScanKeepsTheLongerCopyOfADuplicatedRollout() throws {
        let root = try makeCodexHome()
        let name = codexRolloutName(sessionID: UUID())
        let shared = [
            codexTurnContextLine(timestamp: "2026-06-15T09:01:00Z", model: "gpt-5.6-sol"),
            codexUsageLine(timestamp: "2026-06-15T09:02:00Z", conversationID: "conv-x", input: 100)
        ]
        try writeCodexRollout(in: root, path: "archived_sessions/\(name)", modifiedAgo: 60, lines: shared)
        try writeCodexRollout(
            in: root,
            path: "sessions/2026/06/15/\(name)",
            modifiedAgo: 0,
            lines: shared + [
                codexUsageLine(timestamp: "2026-06-15T09:03:00Z", conversationID: "conv-x", input: 25)
            ]
        )
        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-01-01T00:00:00Z"))
        let session = CostScanSession(cutoff: cutoff, options: .unlimited)

        let windows = CodexCostScanner.scanRollouts(
            directories: CodexCostScanner.rolloutDirectories(in: root), session: session
        )

        XCTAssertEqual(windows.period.totals.input, 125)
        XCTAssertEqual(session.codex.records.count, 1)
    }

    func testBudgetedCodexScanResumesCumulativeBaselineWithoutRecounting() throws {
        let root = try makeCodexHome()
        let directory = root.appendingPathComponent("sessions", isDirectory: true)
        let lines = [
            codexTurnContextLine(timestamp: "2026-06-15T09:00:00Z", model: "gpt-5.6-sol"),
            codexUsageSelectionLine(
                timestamp: "2026-06-15T09:01:00Z", model: nil, totalInput: 100
            ),
            codexUsageSelectionLine(
                timestamp: "2026-06-15T09:02:00Z", model: nil, totalInput: 150
            )
        ]
        try writeCodexRollout(in: directory, path: "rollout.jsonl", lines: lines)
        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-01-01T00:00:00Z"))
        let store = try makeScanCacheStore()
        let firstSliceBytes = (lines.prefix(2).joined(separator: "\n") + "\n").utf8.count
        let budget = CostScanBudgetOptions(
            maxBytesPerFile: .max,
            maxNewBytesPerRefresh: firstSliceBytes,
            wallClock: nil
        )

        let first = CostScanSession(cutoff: cutoff, options: budget, store: store)
        let firstWindows = CodexCostScanner.scanRollouts(directories: [directory], session: first)
        XCTAssertEqual(first.persist(), .persisted)

        XCTAssertFalse(first.isComplete)
        XCTAssertEqual(firstWindows.period.totals.input, 100)
        let firstProgress = first.progress(windowDays: 30)
        XCTAssertEqual(firstProgress.listedFiles, 1)
        XCTAssertEqual(firstProgress.processedFiles, 0)
        XCTAssertFalse(firstProgress.isComplete)
        XCTAssertFalse(firstProgress.statusText.contains("1 of 1"))
        XCTAssertLessThan(try XCTUnwrap(firstProgress.fraction), 1)

        let second = CostScanSession(cutoff: cutoff, options: .unlimited, store: store)
        let resumed = CodexCostScanner.scanRollouts(directories: [directory], session: second)

        XCTAssertTrue(second.isComplete)
        XCTAssertEqual(resumed.period.totals.input, 150)
        let completed = second.progress(windowDays: 30)
        XCTAssertEqual(completed.processedFiles, 1)
        XCTAssertTrue(completed.isComplete)
        XCTAssertEqual(try XCTUnwrap(completed.fraction), 1.0, accuracy: 0.000_001)
    }

    func testUnreadCodexFilesAreNotCountedAsProcessed() throws {
        let root = try makeCodexHome()
        let newestLines = [
            codexTurnContextLine(timestamp: "2026-06-15T09:01:00Z", model: "gpt-5.6-sol"),
            codexUsageLine(timestamp: "2026-06-15T09:02:00Z", conversationID: "conv-new", input: 100)
        ]
        let oldestLines = [
            codexTurnContextLine(timestamp: "2026-06-15T08:01:00Z", model: "gpt-5.6-sol"),
            codexUsageLine(timestamp: "2026-06-15T08:02:00Z", conversationID: "conv-old", input: 25)
        ]
        let newest = try writeCodexRollout(
            in: root,
            path: "sessions/\(codexRolloutName(sessionID: UUID()))",
            modifiedAgo: 0,
            lines: newestLines
        )
        try writeCodexRollout(
            in: root,
            path: "archived_sessions/\(codexRolloutName(sessionID: UUID()))",
            modifiedAgo: 60,
            lines: oldestLines
        )
        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-01-01T00:00:00Z"))
        let budget = CostScanBudgetOptions(
            maxBytesPerFile: .max,
            maxNewBytesPerRefresh: try fileSize(newest),
            wallClock: nil
        )
        let session = CostScanSession(cutoff: cutoff, options: budget)

        _ = CodexCostScanner.scanRollouts(
            directories: CodexCostScanner.rolloutDirectories(in: root),
            session: session
        )
        let progress = session.progress(windowDays: 30)

        XCTAssertFalse(session.isComplete)
        XCTAssertEqual(progress.listedFiles, 2)
        XCTAssertEqual(progress.processedFiles, 1)
        XCTAssertEqual(try XCTUnwrap(progress.fraction), 0.5, accuracy: 0.000_001)
        XCTAssertFalse(progress.isComplete)
    }

    func testBudgetedCodexScanRollsBackCumulativeBaselineWithDeferredUsage() throws {
        let root = try makeCodexHome()
        let directory = root.appendingPathComponent("sessions", isDirectory: true)
        let lines = [
            codexSessionMetaLine(timestamp: "2026-06-15T09:00:00Z"),
            codexUsageSelectionLine(
                timestamp: "2026-06-15T09:00:30Z", model: nil, totalInput: 100
            ),
            codexTurnContextLine(timestamp: "2026-06-15T09:01:00Z", model: "gpt-5.6-sol"),
            codexUsageSelectionLine(
                timestamp: "2026-06-15T09:02:00Z", model: nil, totalInput: 150
            )
        ]
        try writeCodexRollout(in: directory, path: "rollout.jsonl", lines: lines)
        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-01-01T00:00:00Z"))
        let store = try makeScanCacheStore()
        let firstSliceBytes = (lines.prefix(2).joined(separator: "\n") + "\n").utf8.count
        let budget = CostScanBudgetOptions(
            maxBytesPerFile: .max,
            maxNewBytesPerRefresh: firstSliceBytes,
            wallClock: nil
        )

        let first = CostScanSession(cutoff: cutoff, options: budget, store: store)
        let firstWindows = CodexCostScanner.scanRollouts(directories: [directory], session: first)
        XCTAssertEqual(first.persist(), .persisted)

        XCTAssertFalse(first.isComplete)
        XCTAssertEqual(firstWindows.period.totals.input, 0)

        let second = CostScanSession(cutoff: cutoff, options: .unlimited, store: store)
        let resumed = CodexCostScanner.scanRollouts(directories: [directory], session: second)

        XCTAssertTrue(second.isComplete)
        XCTAssertEqual(resumed.period.totals.input, 150)
    }

    /// Deduplication picks one copy per session; it must not also decide the
    /// reading order. `archived_sessions` is enumerated first, so returning
    /// discovery order would put every archived rollout ahead of every live one
    /// and spend a slice's whole budget on the oldest conversations on disk —
    /// the exact inversion of the newest-first walk the budget assumes.
    func testDistinctRolloutsOrdersNewestFirstAcrossDirectories() throws {
        let root = try makeCodexHome()
        let lines = [
            codexTurnContextLine(timestamp: "2026-06-15T09:01:00Z", model: "gpt-5.6-sol"),
            codexUsageLine(timestamp: "2026-06-15T09:02:00Z", conversationID: "conv-x", input: 100)
        ]
        let old = try writeCodexRollout(
            in: root,
            path: "archived_sessions/\(codexRolloutName(sessionID: UUID()))",
            modifiedAgo: 6000,
            lines: lines
        )
        let recent = try writeCodexRollout(
            in: root,
            path: "sessions/2026/06/15/\(codexRolloutName(sessionID: UUID()))",
            modifiedAgo: 60,
            lines: lines
        )

        let files = CodexCostScanner.distinctRollouts(
            in: CodexCostScanner.rolloutDirectories(in: root)
        ).files

        XCTAssertEqual(
            files.map(\.url.standardizedFileURL.path),
            [recent.standardizedFileURL.path, old.standardizedFileURL.path]
        )
    }

    /// Two rollouts that are not copies of one session but still share events.
    /// Aggregates cannot be de-overlapped, so the shorter one is re-read event
    /// by event — and that read has to answer to the same budget as every other.
    func testCodexFoldFallbackCountsTheOverlappingRolloutOnce() throws {
        let root = try makeCodexHome()
        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-01-01T00:00:00Z"))
        try writeOverlappingCodexRollouts(in: root)
        let session = CostScanSession(cutoff: cutoff, options: .unlimited)

        let windows = CodexCostScanner.scanRollouts(
            directories: CodexCostScanner.rolloutDirectories(in: root), session: session
        )

        XCTAssertTrue(session.isComplete)
        XCTAssertEqual(windows.period.totals.input, 150)
    }

    func testCodexFoldFallbackDefersRatherThanReadingPastTheBudget() throws {
        let root = try makeCodexHome()
        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-01-01T00:00:00Z"))
        let sizes = try writeOverlappingCodexRollouts(in: root)
        // Exactly enough to read both files once. The fallback re-read of the
        // second one has to come out of a budget that is already spent.
        let budget = CostScanBudgetOptions(
            maxBytesPerFile: .max,
            maxNewBytesPerRefresh: sizes.reduce(0, +),
            wallClock: nil
        )
        let session = CostScanSession(cutoff: cutoff, options: budget)

        let windows = CodexCostScanner.scanRollouts(
            directories: CodexCostScanner.rolloutDirectories(in: root), session: session
        )

        // 150 would mean the fallback read the overlapping rollout anyway.
        XCTAssertEqual(windows.period.totals.input, 100)
        XCTAssertFalse(session.isComplete)
    }

    /// Two distinct sessions whose events overlap: the newer file holds one
    /// event, the older holds that same event plus one more. Returns each file's
    /// size in scan order.
    @discardableResult
    private func writeOverlappingCodexRollouts(in root: URL) throws -> [Int] {
        let shared = codexUsageLine(timestamp: "2026-06-15T09:02:00Z", conversationID: "conv-x", input: 100)
        let context = codexTurnContextLine(timestamp: "2026-06-15T09:01:00Z", model: "gpt-5.6-sol")
        let newer = try writeCodexRollout(
            in: root,
            path: "sessions/2026/06/15/\(codexRolloutName(sessionID: UUID()))",
            modifiedAgo: 0,
            lines: [context, shared]
        )
        let older = try writeCodexRollout(
            in: root,
            path: "sessions/2026/06/15/\(codexRolloutName(sessionID: UUID(), stamp: "2026-06-15T08-00-00"))",
            modifiedAgo: 60,
            lines: [
                context,
                shared,
                codexUsageLine(timestamp: "2026-06-15T09:05:00Z", conversationID: "conv-x", input: 50)
            ]
        )
        return try [newer, older].map { try fileSize($0) }
    }
}
