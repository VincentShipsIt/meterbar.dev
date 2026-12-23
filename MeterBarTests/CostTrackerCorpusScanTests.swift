import XCTest
@testable import MeterBar
import MeterBarShared

/// Budgeted, resumable scans over a whole Claude transcript corpus.
final class CostTrackerCorpusScanTests: CostTrackerTestCase {
    // MARK: - Budgeted, resumable corpus scan

    /// One event copied into a second project directory — a sync conflict copy,
    /// a restored backup, a project folder duplicated under a new path — must
    /// be billed once. `messageID:requestID` identifies the event globally, so
    /// the second file adds nothing no matter which project it lands under.
    func testClaudeScanCountsAnEventCopiedIntoASecondProjectOnce() throws {
        let root = try makeTranscriptRoot()
        let line = eventLine(
            timestamp: "2026-07-01T10:00:00.000Z",
            messageID: "msg_a",
            requestID: "req_a",
            input: 100,
            output: 10
        )
        try writeTranscript(
            in: try makeProjectDirectory(in: root, named: "-Users-me-alpha"),
            name: "session.jsonl",
            modifiedAgo: 0,
            lines: [line]
        )
        try writeTranscript(
            in: try makeProjectDirectory(in: root, named: "-Users-me-alpha-conflict"),
            name: "session.jsonl",
            modifiedAgo: 60,
            lines: [line]
        )
        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-06-01T00:00:00Z"))

        let windows = ClaudeCostScanner.scanRoots(
            [root],
            session: CostScanSession(cutoff: cutoff, options: .unlimited)
        )

        XCTAssertEqual(windows.period.input, 100)
        XCTAssertEqual(windows.period.output, 10)
        XCTAssertEqual(windows.period.sessions, 1)
        XCTAssertEqual(windows.lifetime.input, 100)
    }

    /// The harder half: a stale copy holds a prefix of the live transcript, so
    /// the two overlap without either containing the other. No aggregate merge
    /// can resolve that — the union has to be assembled event by event.
    func testClaudeScanCountsTheUnionOfPartiallyOverlappingCopiesOnce() throws {
        let root = try makeTranscriptRoot()
        let shared = eventLine(
            timestamp: "2026-07-01T10:00:00.000Z",
            messageID: "msg_a",
            requestID: "req_a",
            input: 100,
            output: 10
        )
        let onlyInLive = eventLine(
            timestamp: "2026-07-01T11:00:00.000Z",
            messageID: "msg_b",
            requestID: "req_b",
            input: 7,
            output: 3
        )
        try writeTranscript(
            in: try makeProjectDirectory(in: root, named: "-Users-me-alpha"),
            name: "session.jsonl",
            modifiedAgo: 0,
            lines: [shared, onlyInLive]
        )
        try writeTranscript(
            in: try makeProjectDirectory(in: root, named: "-Users-me-alpha-conflict"),
            name: "session.jsonl",
            modifiedAgo: 60,
            lines: [shared]
        )
        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-06-01T00:00:00Z"))

        let windows = ClaudeCostScanner.scanRoots(
            [root],
            session: CostScanSession(cutoff: cutoff, options: .unlimited)
        )

        XCTAssertEqual(windows.period.input, 107)
        XCTAssertEqual(windows.period.output, 13)
        XCTAssertEqual(windows.lifetime.input, 107)
    }

    /// The overlap guard reads its key sets off the per-file cache, so a warm
    /// refresh — every file answered from disk, not a single byte re-read —
    /// has to reject the copy exactly as the cold scan did.
    func testClaudeScanRejectsACopiedEventOnAWarmCachedRefresh() throws {
        let root = try makeTranscriptRoot()
        let line = eventLine(
            timestamp: "2026-07-01T10:00:00.000Z",
            messageID: "msg_a",
            requestID: "req_a",
            input: 100,
            output: 10
        )
        try writeTranscript(
            in: try makeProjectDirectory(in: root, named: "-Users-me-alpha"),
            name: "session.jsonl",
            modifiedAgo: 0,
            lines: [line]
        )
        try writeTranscript(
            in: try makeProjectDirectory(in: root, named: "-Users-me-alpha-conflict"),
            name: "session.jsonl",
            modifiedAgo: 60,
            lines: [line]
        )
        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-06-01T00:00:00Z"))
        let store = try makeScanCacheStore()

        let cold = CostScanSession(cutoff: cutoff, options: .unlimited, store: store)
        _ = ClaudeCostScanner.scanRoots([root], session: cold)
        XCTAssertEqual(cold.persist(), .persisted)

        let warm = CostScanSession(cutoff: cutoff, options: .unlimited, store: store)
        let windows = ClaudeCostScanner.scanRoots([root], session: warm)

        XCTAssertEqual(windows.period.input, 100)
        XCTAssertEqual(windows.lifetime.input, 100)
    }

    func testBudgetedClaudeScanMatchesWholeFileForDuplicateUnkeyedEvents() throws {
        let root = try makeTranscriptRoot()
        let line = eventLine(
            timestamp: "2026-07-01T10:00:00.000Z",
            messageID: nil,
            requestID: nil,
            input: 120,
            output: 30
        )
        let url = try writeTranscript(in: root, name: "session.jsonl", modifiedAgo: 0, lines: [line, line])
        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-06-01T00:00:00Z"))
        let store = try makeScanCacheStore()
        let firstLineBytes = (line + "\n").utf8.count
        let firstSliceOptions = CostScanBudgetOptions(
            maxBytesPerFile: firstLineBytes,
            maxNewBytesPerRefresh: firstLineBytes,
            wallClock: nil
        )

        let firstSlice = CostScanSession(cutoff: cutoff, options: firstSliceOptions, store: store)
        _ = ClaudeCostScanner.scanRoots([root], session: firstSlice)
        XCTAssertEqual(firstSlice.persist(), .persisted)
        XCTAssertFalse(firstSlice.isComplete)

        let resumed = CostScanSession(cutoff: cutoff, options: .unlimited, store: store)
        let resumedWindows = ClaudeCostScanner.scanRoots([root], session: resumed)
        let wholeFileWindows = ClaudeCostScanner.parseSessionWindows(at: url, since: cutoff)

        XCTAssertTrue(resumed.isComplete)
        XCTAssertEqual(resumedWindows.period.input, 120)
        XCTAssertEqual(resumedWindows.period.output, 30)
        XCTAssertEqual(resumedWindows.period.input, wholeFileWindows.period.input)
        XCTAssertEqual(resumedWindows.period.output, wholeFileWindows.period.output)
        XCTAssertEqual(resumedWindows.lifetime.input, wholeFileWindows.lifetime.input)
        XCTAssertEqual(resumedWindows.lifetime.output, wholeFileWindows.lifetime.output)
    }

    func testByteBudgetSmallerThanTheCorpusDefersTheRestWithoutLosingData() throws {
        let root = try makeTranscriptRoot()
        let newest = try writeTranscript(in: root, name: "newest.jsonl", modifiedAgo: 0, lines: [
            eventLine(timestamp: "2026-07-01T10:00:00.000Z", messageID: "a", requestID: "a", input: 100, output: 10)
        ])
        let older = try writeTranscript(in: root, name: "older.jsonl", modifiedAgo: 3_600, lines: [
            eventLine(timestamp: "2026-07-02T10:00:00.000Z", messageID: "b", requestID: "b", input: 7, output: 3)
        ])
        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-06-01T00:00:00Z"))
        let store = try makeScanCacheStore()
        let budget = CostScanBudgetOptions(
            maxBytesPerFile: .max,
            maxNewBytesPerRefresh: try fileSize(newest),
            wallClock: nil
        )

        let first = CostScanSession(cutoff: cutoff, options: budget, store: store)
        let firstWindows = ClaudeCostScanner.scanRoots([root], session: first)
        XCTAssertEqual(first.persist(), .persisted)

        XCTAssertFalse(first.isComplete)
        XCTAssertEqual(firstWindows.period.input, 100)
        XCTAssertEqual(firstWindows.period.sessions, 1)
        XCTAssertNil(first.claude.records[older.standardizedFileURL.path])

        // A fresh refresh gets a fresh budget and picks up exactly what was left.
        let second = CostScanSession(cutoff: cutoff, options: .unlimited, store: store)
        let secondWindows = ClaudeCostScanner.scanRoots([root], session: second)
        XCTAssertEqual(second.persist(), .persisted)

        XCTAssertTrue(second.isComplete)
        XCTAssertEqual(secondWindows.period.input, 107)
        XCTAssertEqual(secondWindows.period.output, 13)
        XCTAssertEqual(secondWindows.period.sessions, 2)
    }

    func testSecondRefreshResumesFromThePersistedOffsetAndReadsOnlyAppendedBytes() throws {
        let root = try makeTranscriptRoot()
        let url = try writeTranscript(in: root, name: "session.jsonl", modifiedAgo: 0, lines: [
            eventLine(timestamp: "2026-07-01T10:00:00.000Z", messageID: "a", requestID: "a", input: 100, output: 10)
        ])
        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-06-01T00:00:00Z"))
        let store = try makeScanCacheStore()

        let first = CostScanSession(cutoff: cutoff, options: .default, store: store)
        _ = ClaudeCostScanner.scanRoots([root], session: first)
        XCTAssertEqual(first.persist(), .persisted)

        let firstSize = try fileSize(url)
        XCTAssertEqual(first.budget.bytesRead, firstSize)
        XCTAssertEqual(first.claude.records[url.standardizedFileURL.path]?.offset, UInt64(firstSize))

        let appended = eventLine(
            timestamp: "2026-07-02T10:00:00.000Z", messageID: "b", requestID: "b", input: 7, output: 3
        ) + "\n"
        try append(appended, to: url)

        let second = CostScanSession(cutoff: cutoff, options: .default, store: store)
        let windows = ClaudeCostScanner.scanRoots([root], session: second)
        XCTAssertEqual(second.persist(), .persisted)

        XCTAssertEqual(second.budget.bytesRead, appended.utf8.count)
        XCTAssertEqual(windows.period.input, 107)
    }

    func testAppendingBetweenScansCountsTheNewRecordsExactlyOnce() throws {
        let root = try makeTranscriptRoot()
        let url = try writeTranscript(in: root, name: "session.jsonl", modifiedAgo: 0, lines: [
            eventLine(timestamp: "2026-07-01T10:00:00.000Z", messageID: "a", requestID: "a", input: 100, output: 10)
        ])
        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-06-01T00:00:00Z"))
        let store = try makeScanCacheStore()

        let first = CostScanSession(cutoff: cutoff, options: .default, store: store)
        _ = ClaudeCostScanner.scanRoots([root], session: first)
        XCTAssertEqual(first.persist(), .persisted)

        try append(eventLine(
            timestamp: "2026-07-02T10:00:00.000Z", messageID: "b", requestID: "b", input: 7, output: 3
        ) + "\n", to: url)

        let second = CostScanSession(cutoff: cutoff, options: .default, store: store)
        let incremental = ClaudeCostScanner.scanRoots([root], session: second)

        // A cold scan of the finished file is the reference: incremental reads
        // must land on exactly the same totals, not double the appended event.
        let cold = ClaudeCostScanner.parseSessionWindows(at: url, since: cutoff)

        XCTAssertEqual(incremental.period.input, cold.period.input)
        XCTAssertEqual(incremental.period.output, cold.period.output)
        XCTAssertEqual(incremental.period.estimatedCost, cold.period.estimatedCost, accuracy: 0.000_001)
        XCTAssertEqual(incremental.period.sessions, 1)
        XCTAssertEqual(incremental.lifetime.input, cold.lifetime.input)
    }

    func testHalfWrittenTrailingLineIsNotCommittedUntilItIsComplete() throws {
        let root = try makeTranscriptRoot()
        let complete = eventLine(
            timestamp: "2026-07-01T10:00:00.000Z", messageID: "a", requestID: "a", input: 100, output: 10
        )
        let tail = eventLine(
            timestamp: "2026-07-02T10:00:00.000Z", messageID: "b", requestID: "b", input: 7, output: 3
        )
        let url = root.appendingPathComponent("session.jsonl")
        let head = String(tail.prefix(20))
        try (complete + "\n" + head).write(to: url, atomically: true, encoding: .utf8)
        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-06-01T00:00:00Z"))
        let store = try makeScanCacheStore()

        let first = CostScanSession(cutoff: cutoff, options: .default, store: store)
        let firstWindows = ClaudeCostScanner.scanRoots([root], session: first)
        XCTAssertEqual(first.persist(), .persisted)

        XCTAssertEqual(firstWindows.period.input, 100)
        XCTAssertEqual(
            first.claude.records[url.standardizedFileURL.path]?.offset,
            UInt64((complete + "\n").utf8.count)
        )

        try append(String(tail.dropFirst(head.count)) + "\n", to: url)

        let second = CostScanSession(cutoff: cutoff, options: .default, store: store)
        let secondWindows = ClaudeCostScanner.scanRoots([root], session: second)

        XCTAssertEqual(secondWindows.period.input, 107)
        XCTAssertEqual(secondWindows.period.output, 13)
    }

    func testNewestTranscriptsAreScannedFirstWhenTheBudgetCoversOnlySome() throws {
        let root = try makeTranscriptRoot()
        let oldest = try writeTranscript(in: root, name: "oldest.jsonl", modifiedAgo: 7_200, lines: [
            eventLine(timestamp: "2026-07-01T10:00:00.000Z", messageID: "c", requestID: "c", input: 1, output: 1)
        ])
        let middle = try writeTranscript(in: root, name: "middle.jsonl", modifiedAgo: 3_600, lines: [
            eventLine(timestamp: "2026-07-01T10:00:00.000Z", messageID: "b", requestID: "b", input: 10, output: 1)
        ])
        let newest = try writeTranscript(in: root, name: "newest.jsonl", modifiedAgo: 0, lines: [
            eventLine(timestamp: "2026-07-01T10:00:00.000Z", messageID: "a", requestID: "a", input: 100, output: 1)
        ])
        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-06-01T00:00:00Z"))
        let budget = CostScanBudgetOptions(
            maxBytesPerFile: .max,
            maxNewBytesPerRefresh: try fileSize(newest),
            wallClock: nil
        )

        let session = CostScanSession(cutoff: cutoff, options: budget)
        let windows = ClaudeCostScanner.scanRoots([root], session: session)

        XCTAssertFalse(session.isComplete)
        XCTAssertEqual(windows.period.input, 100)
        XCTAssertNotNil(session.claude.records[newest.standardizedFileURL.path])
        XCTAssertNil(session.claude.records[middle.standardizedFileURL.path])
        XCTAssertNil(session.claude.records[oldest.standardizedFileURL.path])
    }

    func testCancellationMidScanLeavesPersistedOffsetsOnLineBoundaries() async throws {
        let root = try makeTranscriptRoot()
        let fileCount = 40
        let linesPerFile = 40
        for file in 0..<fileCount {
            try writeTranscript(
                in: root,
                name: "session-\(file).jsonl",
                modifiedAgo: TimeInterval(file),
                lines: (0..<linesPerFile).map { line in
                    eventLine(
                        timestamp: "2026-07-01T10:00:00.000Z",
                        messageID: "m-\(file)-\(line)",
                        requestID: "r-\(file)-\(line)",
                        input: 10,
                        output: 1
                    )
                }
            )
        }
        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-06-01T00:00:00Z"))
        let store = try makeScanCacheStore()

        let scan = Task {
            try await CostScanExecutor.run { token in
                let session = CostScanSession(cutoff: cutoff, options: .unlimited, store: store, token: token)
                _ = ClaudeCostScanner.scanRoots([root], session: session)
                _ = session.persist()
            }
        }
        try? await Task.sleep(nanoseconds: 2_000_000)
        scan.cancel()
        _ = try? await scan.value
        // The scan queue is serial, so this only returns once the cancelled work
        // has finished persisting whatever it managed to read.
        _ = try await CostScanExecutor.run { _ in true }

        for (path, record) in store.loadClaude().records {
            let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
            XCTAssertLessThanOrEqual(Int(record.offset), bytes.count, path)
            if record.offset > 0 {
                XCTAssertEqual(bytes[Int(record.offset) - 1], UInt8(ascii: "\n"), path)
            }
        }

        let resumed = CostScanSession(cutoff: cutoff, options: .unlimited, store: store)
        let windows = ClaudeCostScanner.scanRoots([root], session: resumed)

        XCTAssertTrue(resumed.isComplete)
        XCTAssertEqual(windows.period.input, fileCount * linesPerFile * 10)
        XCTAssertEqual(windows.period.output, fileCount * linesPerFile)
        XCTAssertEqual(windows.period.sessions, fileCount)
    }

    /// One project folder under a transcript root, named the way Claude Code
    /// encodes them, so `CostProjectAttribution` derives a distinct project ID
    /// per directory.
    private func makeProjectDirectory(in root: URL, named name: String) throws -> URL {
        let directory = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func append(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }
}
