import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// `muse usage --json`. The no-allowance payload is a live capture (1.5.5); the
/// populated ones are synthetic, from the field names in the CLI's own schema.
final class MuseCodeCLITests: XCTestCase {
    private func parse(_ json: String) -> MuseCodeUsageReading? {
        MuseCodeCLI.parse(Data(json.utf8))
    }

    func testReadsBothWindowsInMilliseconds() throws {
        let reading = parse(#"""
        {"schemaVersion":1,"reason":null,"hint":null,"allowance":{"tier":"High",
         "window":{"usedPercent":22,"windowDurationMins":300,"resetsAtMs":1800018000000},
         "weekly":{"usedPercent":104,"resetsAtMs":1900000000000}}}
        """#)
        guard case let .quota(plan, session, weekly) = reading else { return XCTFail("\(String(describing: reading))") }
        XCTAssertEqual(plan, "High")
        XCTAssertEqual(session?.used, 22)
        XCTAssertEqual(session?.windowSeconds, 18_000)
        XCTAssertEqual(session?.resetTime, Date(timeIntervalSince1970: 1_800_018_000))
        XCTAssertEqual(session?.periodKind, .session)
        XCTAssertEqual(weekly?.used, 104)
        XCTAssertEqual(weekly?.windowSeconds, 7 * 24 * 3_600)
        XCTAssertEqual(weekly?.periodKind, .weekly)
    }

    func testReasonsWithoutAnAllowance() {
        XCTAssertEqual(
            parse(#"{"schemaVersion":1,"allowance":null,"reason":"no_allowance","hint":null}"#), .inactive(plan: nil)
        )
        XCTAssertEqual(parse(#"{"schemaVersion":1,"allowance":null,"reason":"api_key"}"#), .inactive(plan: nil))
        XCTAssertEqual(parse(#"{"schemaVersion":1,"allowance":null,"reason":"server_sent_no_usage"}"#), .idle(plan: nil))
    }

    func testAnythingUnknownIsLeftToTheFallback() {
        for json in [
            "", "not logged in: run `muse login` first", "[]",
            #"{"schemaVersion":2,"allowance":null,"reason":"no_allowance"}"#,
            #"{"allowance":null,"reason":"no_allowance"}"#,
            #"{"schemaVersion":1,"reason":"no_allowance"}"#,
            #"{"schemaVersion":1,"allowance":null,"reason":"brand_new"}"#,
            #"{"schemaVersion":1,"allowance":{}}"#,
            #"{"schemaVersion":1,"allowance":{"window":{"usedPercent":"22"}}}"#,
            #"{"schemaVersion":1,"allowance":{"window":{"usedPercent":true}}}"#,
            #"{"schemaVersion":1,"allowance":{"weekly":{"usedPercent":-1}}}"#,
        ] {
            XCTAssertNil(parse(json), json)
        }
    }

    func testOnlyACheckedVersionIsAskedForUsage() {
        for (text, supported) in [
            ("Muse Code 1.5.5 (1.5.5-R11585.1)\n", true), ("Muse Code 1.10.0", true), ("Muse Code 2.0.0", true),
            ("Muse Code 1.5.4", false), ("Muse Code 1.4.15", false), ("1.5.5", false), ("agy 9.9.9", false), ("", false),
        ] {
            XCTAssertEqual(MuseCodeCLI.isSupported(version: Data(text.utf8)), supported, text)
        }
    }

    func testAnOlderCLIIsNeverSentUsage() async {
        let sent = Calls()
        let reading = await MuseCodeCLI.reading(binary: "/bin/muse") { _, arguments, _ in
            sent.append(arguments)
            return Data("Muse Code 1.4.0".utf8)
        }
        XCTAssertNil(reading)
        XCTAssertEqual(sent.all, [["--version"]])

        let missing = await MuseCodeCLI.reading(binary: nil) { _, arguments, _ in
            sent.append(arguments)
            return nil
        }
        XCTAssertNil(missing)
        XCTAssertEqual(sent.all.count, 1)
    }

    func testOnlyACleanExitIsRead() async {
        let echoed = await MuseCodeCLI.standardOutput(binary: "/bin/echo", arguments: ["hi"], timeout: 5)
        XCTAssertEqual(echoed, Data("hi\n".utf8))
        let failed = await MuseCodeCLI.standardOutput(binary: "/bin/sh", arguments: ["-c", "echo hi; exit 1"], timeout: 5)
        XCTAssertNil(failed)
    }

    func testAPollNeverUpdatesTheInstalledCLI() {
        XCTAssertEqual(MuseCodeCLI.environment(base: ["PATH": "/usr/bin"])["MUSE_NO_AUTO_UPDATE"], "1")
    }

    private nonisolated final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [[String]] = []
        var all: [[String]] { lock.withLock { stored } }
        func append(_ arguments: [String]) { lock.withLock { stored.append(arguments) } }
    }
}
