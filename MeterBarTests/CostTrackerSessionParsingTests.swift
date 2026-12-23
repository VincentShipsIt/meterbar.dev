import XCTest
@testable import MeterBar
import MeterBarShared

/// Claude session-file parsing: deduplication, oversized lines and project attribution.
final class CostTrackerSessionParsingTests: CostTrackerTestCase {
    // MARK: - Session-file parsing

    func testParseSessionFileDeduplicatesRetriedEvents() throws {
        // Same messageID:requestID twice = one billed event. (The old CLI
        // scanner double-counted these, which is why it disagreed with the app.)
        let url = try writeSessionFile(lines: [
            eventLine(timestamp: "2026-07-01T10:00:00.000Z"),
            eventLine(timestamp: "2026-07-01T10:00:05.000Z"),
            eventLine(timestamp: "2026-07-01T11:00:00.000Z", messageID: "msg_2", requestID: "req_2", input: 7, output: 3)
        ])

        let cutoff = FlexibleISO8601.date(from: "2026-06-01T00:00:00Z")!
        let result = ClaudeCostScanner.parseSessionFile(at: url, since: cutoff)

        XCTAssertEqual(result.input, 107)
        XCTAssertEqual(result.output, 53)
    }

    func testParseSessionFileDeduplicatesIdenticalUnkeyedEvents() throws {
        let line = eventLine(
            timestamp: "2026-07-01T10:00:00.000Z",
            messageID: nil,
            requestID: nil,
            input: 120,
            output: 30
        )
        let url = try writeSessionFile(lines: [line, line])

        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-06-01T00:00:00Z"))
        let result = ClaudeCostScanner.parseSessionFile(at: url, since: cutoff)

        XCTAssertEqual(result.input, 120)
        XCTAssertEqual(result.output, 30)
    }

    func testParseSessionFileCountsUnkeyedEventsThatDifferOnlyInTokenCounts() throws {
        let url = try writeSessionFile(lines: [
            eventLine(
                timestamp: "2026-07-01T10:00:00.000Z",
                messageID: nil,
                requestID: nil,
                input: 120,
                output: 30
            ),
            eventLine(
                timestamp: "2026-07-01T10:00:00.000Z",
                messageID: nil,
                requestID: nil,
                input: 121,
                output: 30
            )
        ])

        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-06-01T00:00:00Z"))
        let result = ClaudeCostScanner.parseSessionFile(at: url, since: cutoff)

        XCTAssertEqual(result.input, 241)
        XCTAssertEqual(result.output, 60)
    }

    func testParseSessionFileKeepsExistingKeyedDeduplicationSemantics() throws {
        let url = try writeSessionFile(lines: [
            eventLine(timestamp: "2026-07-01T10:00:00.000Z", input: 120, output: 30),
            eventLine(timestamp: "2026-07-01T10:01:00.000Z", input: 7, output: 3)
        ])

        let cutoff = try XCTUnwrap(FlexibleISO8601.date(from: "2026-06-01T00:00:00Z"))
        let result = ClaudeCostScanner.parseSessionFile(at: url, since: cutoff)

        XCTAssertEqual(result.input, 7)
        XCTAssertEqual(result.output, 3)
    }

    func testParseSessionFileHonorsPerEventCutoff() throws {
        // Events older than the cutoff are excluded even when the FILE was
        // modified recently. (The old CLI scanner only checked file mtime.)
        let url = try writeSessionFile(lines: [
            eventLine(timestamp: "2026-05-01T10:00:00.000Z", messageID: "old", requestID: "old"),
            eventLine(timestamp: "2026-07-01T10:00:00.000Z", messageID: "new", requestID: "new", input: 42, output: 8)
        ])

        let cutoff = FlexibleISO8601.date(from: "2026-06-01T00:00:00Z")!
        let result = ClaudeCostScanner.parseSessionFile(at: url, since: cutoff)

        XCTAssertEqual(result.input, 42)
        XCTAssertEqual(result.output, 8)
    }

    func testParseSessionFileAppliesPerModelPricing() throws {
        // 1M input on sonnet pricing = $3.00 exactly.
        let url = try writeSessionFile(lines: [
            eventLine(timestamp: "2026-07-01T10:00:00.000Z", input: 1_000_000, output: 0)
        ])

        let cutoff = FlexibleISO8601.date(from: "2026-06-01T00:00:00Z")!
        let result = ClaudeCostScanner.parseSessionFile(at: url, since: cutoff)

        XCTAssertEqual(result.estimatedCost, 3.0, accuracy: 0.0001)
        XCTAssertEqual(Array(result.models.keys), ["claude-sonnet-4-5"])
    }

    func testParseSessionFileSkipsMalformedLines() throws {
        let url = try writeSessionFile(lines: [
            "not json at all",
            "{\"timestamp\": \"garbage\"}",
            eventLine(timestamp: "2026-07-01T10:00:00.000Z", input: 5, output: 5)
        ])

        let cutoff = FlexibleISO8601.date(from: "2026-06-01T00:00:00Z")!
        let result = ClaudeCostScanner.parseSessionFile(at: url, since: cutoff)

        XCTAssertEqual(result.input, 5)
    }

    // MARK: - Oversized transcript lines

    /// A line past `FileLineReader.defaultMaxLineBytes` reaches the scanner as a
    /// bounded prefix rather than being dropped. Length alone must never
    /// suppress a record: this one's usage block survives inside the prefix, so
    /// its spend still counts.
    func testParseSessionFileCountsTruncatedRecordsWhoseUsageSurvived() throws {
        let padding = String(repeating: " ", count: FileLineReader.defaultPrefixBytes)
        let url = try writeSessionFile(lines: [
            eventLine(timestamp: "2026-07-01T10:00:00.000Z", input: 120, output: 30) + padding
        ])

        let cutoff = FlexibleISO8601.date(from: "2026-06-01T00:00:00Z")!
        let result = ClaudeCostScanner.parseSessionFile(at: url, since: cutoff)

        XCTAssertEqual(result.input, 120)
        XCTAssertEqual(result.output, 30)
    }

    /// The other half of the contract: a prefix that does not parse is skipped
    /// like any other malformed line, without stalling the rest of the file.
    /// Before the streaming cap this shape is what put a whole transcript's
    /// worth of spend at risk.
    func testParseSessionFileKeepsScanningPastAnOversizedUnparseableLine() throws {
        let blob = String(repeating: "x", count: FileLineReader.defaultMaxLineBytes + 2_048)
        let url = try writeSessionFile(lines: [
            "{\"timestamp\": \"2026-07-01T10:00:00.000Z\", \"toolUseResult\": \"\(blob)\"}",
            eventLine(timestamp: "2026-07-02T10:00:00.000Z", input: 5, output: 5)
        ])

        let cutoff = FlexibleISO8601.date(from: "2026-06-01T00:00:00Z")!
        let result = ClaudeCostScanner.parseSessionFile(at: url, since: cutoff)

        XCTAssertEqual(result.input, 5)
        XCTAssertEqual(result.output, 5)
    }

    // MARK: - Project attribution (issue #270)

    func testParseSessionFileDefaultsUnattributedEventsToTheUnknownProjectBucket() throws {
        // No projectID argument supplied: every existing call site (and every
        // pre-#270 caller) must keep working exactly as before, landing in the
        // explicit "unknown" bucket rather than silently dropping the totals.
        let url = try writeSessionFile(lines: [
            eventLine(timestamp: "2026-07-01T10:00:00.000Z", input: 10, output: 5)
        ])

        let cutoff = FlexibleISO8601.date(from: "2026-06-01T00:00:00Z")!
        let result = ClaudeCostScanner.parseSessionFile(at: url, since: cutoff)

        XCTAssertEqual(result.projects[CostProjectAttribution.unknownProjectID]?.input, 10)
        XCTAssertEqual(result.projectModels[CostProjectAttribution.unknownProjectID]?["claude-sonnet-4-5"]?.input, 10)
    }

    func testParseSessionFileAttributesEventsToTheSuppliedProjectID() throws {
        let url = try writeSessionFile(lines: [
            eventLine(timestamp: "2026-07-01T10:00:00.000Z", input: 10, output: 5),
            eventLine(
                timestamp: "2026-07-01T11:00:00.000Z", messageID: "msg_2", requestID: "req_2",
                model: "claude-opus-4-5", input: 7, output: 3
            )
        ])

        let cutoff = FlexibleISO8601.date(from: "2026-06-01T00:00:00Z")!
        let result = ClaudeCostScanner.parseSessionFile(at: url, since: cutoff, projectID: "meterbardev")

        XCTAssertEqual(result.projects["meterbardev"]?.input, 17)
        XCTAssertEqual(result.projectModels["meterbardev"]?["claude-sonnet-4-5"]?.input, 10)
        XCTAssertEqual(result.projectModels["meterbardev"]?["claude-opus-4-5"]?.input, 7)
        // No stray "unknown" bucket once a real projectID is threaded through.
        XCTAssertNil(result.projects[CostProjectAttribution.unknownProjectID])

        let day = Calendar.current.startOfDay(
            for: try XCTUnwrap(FlexibleISO8601.date(from: "2026-07-01T10:00:00.000Z"))
        )
        XCTAssertEqual(result.dailyModels[day]?["claude-sonnet-4-5"]?.input, 10)
        XCTAssertEqual(result.dailyModels[day]?["claude-opus-4-5"]?.input, 7)
        XCTAssertEqual(result.dailyProjects[day]?["meterbardev"]?.input, 17)
        XCTAssertEqual(
            result.dailyProjectModels[day]?["meterbardev"]?["claude-opus-4-5"]?.input,
            7
        )

        let (_, dailyRows, _) = try XCTUnwrap(
            ClaudeCostScanner.makeCost(from: result, windowStart: cutoff)
        )
        let daily = try XCTUnwrap(dailyRows.first)
        XCTAssertEqual(daily.modelBreakdowns?.count, 2)
        XCTAssertEqual(daily.projectBreakdowns?.first?.name, "meterbardev")
        XCTAssertEqual(daily.projectBreakdowns?.first?.modelBreakdowns.count, 2)
    }

    func testParseSessionWindowsAppliesTheSameProjectIDToBothWindows() throws {
        let url = try writeSessionFile(lines: [
            eventLine(timestamp: "2026-05-01T10:00:00.000Z", messageID: "old", requestID: "old", input: 4, output: 1),
            eventLine(timestamp: "2026-07-01T10:00:00.000Z", messageID: "new", requestID: "new", input: 10, output: 5)
        ])

        let cutoff = FlexibleISO8601.date(from: "2026-06-01T00:00:00Z")!
        let windows = ClaudeCostScanner.parseSessionWindows(at: url, since: cutoff, projectID: "meterbardev")

        XCTAssertEqual(windows.period.projects["meterbardev"]?.input, 10)
        XCTAssertEqual(windows.lifetime.projects["meterbardev"]?.input, 14)
    }

    func testScanSessionsDerivesProjectIDFromTheEncodedSessionDirectory() throws {
        // Mirrors how Claude Code actually lays transcripts out on disk:
        // <configDir>/projects/<encoded-cwd>/session.jsonl.
        let configDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CostTrackerTests-account-\(UUID().uuidString)", isDirectory: true)
        let home = ServiceSupport.realHomeDirectory()
        let encodedHome = "-" + home.split(separator: "/").joined(separator: "-")
        let encodedProjectDir = configDir
            .appendingPathComponent("projects", isDirectory: true)
            .appendingPathComponent("\(encodedHome)-www-demo-project", isDirectory: true)
        try FileManager.default.createDirectory(at: encodedProjectDir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: configDir) }

        let sessionURL = encodedProjectDir.appendingPathComponent("session.jsonl")
        try eventLine(timestamp: "2026-07-01T10:00:00.000Z", input: 10, output: 5)
            .write(to: sessionURL, atomically: true, encoding: .utf8)

        let cutoff = FlexibleISO8601.date(from: "2026-06-01T00:00:00Z")!
        let session = CostScanSession(cutoff: cutoff, options: .unlimited)
        let windows = ClaudeCostScanner.scanRoots(
            [configDir.appendingPathComponent("projects", isDirectory: true)],
            session: session
        )

        XCTAssertEqual(windows.period.projects["www/demo/project"]?.input, 10)
    }
}
