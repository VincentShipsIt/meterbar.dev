import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// No usage prompt is sent to an `agy` older than the minimum version.
final class AntigravityServiceVersionGateTests: AntigravityServiceTestCase {
    // MARK: Version gate

    func testAsksForTheVersionBeforeTheFirstUsagePrompt() async throws {
        let harness = Harness(now: origin)
        harness.enqueue(harness.quota())

        _ = try await harness.service.fetchUsageMetrics()

        XCTAssertEqual(harness.allArguments, [["--version"], AntigravityService.usageArguments])
        XCTAssertEqual(harness.versionCalls.first?.binary, Harness.binary)
    }

    func testAnOldCLINeverReceivesTheUsagePrompt() async {
        for version in ["1.1.10", "1.1.9", "1.0.99", "0.9.0", "agy 1.1.2 (go1.22.1, darwin/arm64)"] {
            let harness = Harness(now: origin)
            harness.versionAnswer = Harness.version(version + "\n")
            harness.enqueue(harness.quota())

            await assertRefusedAsOutdated(harness, version)
        }
    }

    func testAnUnreadableVersionAnswerRefusesTheUsagePrompt() async {
        let answers = [
            Harness.version(""),
            Harness.version("agy: unknown flag --version\n"),
            Harness.version("1.1\n"),
            Harness.version("1.1.11\n", termination: .exited(1)),
            Harness.version("", stderr: "error: unrecognized argument\n", termination: .exited(2)),
            Harness.version("Update available: 1.2.0\n")
        ]
        for answer in answers {
            let harness = Harness(now: origin)
            harness.versionAnswer = answer
            harness.enqueue(harness.quota())

            await assertRefusedAsOutdated(harness, String(bytes: answer.stdout, encoding: .utf8) ?? "")
        }
    }

    func testSupportedVersionSpellingsAreAccepted() async throws {
        let answers = [
            Harness.version("1.1.11"),
            Harness.version("1.1.12\n"),
            Harness.version("1.2.0\n"),
            Harness.version("1.5.23\n"),
            Harness.version("10.0.0\n"),
            Harness.version("agy 2.0.0\n"),
            Harness.version("agy version 1.1.11\n"),
            Harness.version("Antigravity CLI v1.1.11\n"),
            Harness.version("v1.1.11\n"),
            Harness.version("agy 1.1.11 (go1.22.1, darwin/arm64)\n"),
            Harness.version("1.1.11+build.4\r\n"),
            Harness.version("", stderr: "agy 1.1.11\n")
        ]
        for answer in answers {
            let harness = Harness(now: origin)
            harness.versionAnswer = answer
            harness.enqueue(harness.quota())

            let metrics = try await harness.service.fetchUsageMetrics()

            XCTAssertNotNil(metrics.sessionLimit)
            XCTAssertEqual(harness.calls.count, 1)
        }
    }

    func testAVersionAnswerCutMidCharacterByTheReadLimitIsStillRead() async throws {
        let line = "1.1.11\n"
        let filler = String(repeating: "x", count: 4_096 - line.utf8.count - 1)
        let stdout = Data((line + filler + "é").utf8)
        XCTAssertNil(String(bytes: stdout.prefix(4_096), encoding: .utf8), "the slice must end inside a character")
        let harness = Harness(now: origin)
        harness.versionAnswer = AntigravityProcessOutput(termination: .exited(0), stdout: stdout, stderr: Data())
        harness.enqueue(harness.quota())

        _ = try await harness.service.fetchUsageMetrics()

        XCTAssertEqual(harness.calls.count, 1)
    }

    func testAnUpdateNoticeDoesNotMakeAnOldCLILookNew() async {
        for version in ["agy 1.1.2\nUpdate available: 1.2.0\n", "agy 1.2.0\nagy 1.1.2\n"] {
            let harness = Harness(now: origin)
            harness.versionAnswer = Harness.version(version)
            harness.enqueue(harness.quota())

            await assertRefusedAsOutdated(harness, version)
        }
    }

    func testTheVersionAnswerIsReusedUntilTheBinaryChanges() async throws {
        let harness = Harness(now: origin)
        for _ in 0..<4 { harness.enqueue(harness.quota()) }
        func refresh() async throws {
            harness.now = harness.now.addingTimeInterval(121)
            _ = try await harness.service.fetchUsageMetrics()
        }

        try await refresh()
        try await refresh()
        XCTAssertEqual(harness.versionCalls.count, 1)

        harness.modificationDate = Date(timeIntervalSince1970: 1_700_000_001)
        try await refresh()
        XCTAssertEqual(harness.versionCalls.count, 2)

        harness.binary = "/opt/other/bin/agy"
        try await refresh()
        XCTAssertEqual(harness.versionCalls.count, 3)
        XCTAssertEqual(harness.versionCalls.last?.binary, "/opt/other/bin/agy")
    }

    func testAnUpgradeIsNoticedAfterARefusal() async throws {
        let harness = Harness(now: origin)
        harness.versionAnswer = Harness.version("1.1.2\n")
        harness.enqueue(harness.quota())
        await assertRefusedAsOutdated(harness, "1.1.2")

        harness.versionAnswer = Harness.version("1.1.11\n")
        harness.modificationDate = Date(timeIntervalSince1970: 1_700_000_001)
        harness.now = origin.addingTimeInterval(121)
        _ = try await harness.service.fetchUsageMetrics()

        XCTAssertEqual(harness.calls.count, 1)
        XCTAssertNil(harness.service.statusNote)
    }

    func testAnUnknownModificationDateIsNeverCached() async throws {
        let harness = Harness(now: origin)
        harness.modificationDate = nil
        harness.enqueue(harness.quota())
        harness.enqueue(harness.quota())

        _ = try await harness.service.fetchUsageMetrics()
        harness.now = origin.addingTimeInterval(121)
        _ = try await harness.service.fetchUsageMetrics()

        XCTAssertEqual(harness.versionCalls.count, 2)
    }

    func testAVersionTimeoutOrLaunchFailureIsReportedAndNotCached() async throws {
        let cases: [(AntigravityProcessOutput.Termination, String, String?)] = [
            (.timedOut, "Request timed out", nil),
            (.launchFailed, "Request failed", AntigravityCopy.notInstalled)
        ]
        for (termination, message, note) in cases {
            let harness = Harness(now: origin)
            harness.versionAnswer = Harness.version("", termination: termination)
            harness.enqueue(harness.quota())

            do {
                _ = try await harness.service.fetchUsageMetrics()
                XCTFail("expected a failure")
            } catch {
                assertAPIError(error, message)
            }
            XCTAssertEqual(harness.service.statusNote, note)
            XCTAssertEqual(harness.calls.count, 0)

            harness.versionAnswer = Harness.version("1.1.11\n")
            harness.now = origin.addingTimeInterval(121)
            _ = try await harness.service.fetchUsageMetrics()
            XCTAssertEqual(harness.versionCalls.count, 2)
            XCTAssertEqual(harness.calls.count, 1)
        }
    }

    func testTheModificationDateFollowsASymlinkToTheBinary() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AntigravityBinary-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("agy-real")
        let link = directory.appendingPathComponent("agy")
        try Data("x".utf8).write(to: target)
        let stamp = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: target.path)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let date = try XCTUnwrap(AntigravityService.modificationDate(ofBinaryAt: link.path))

        XCTAssertEqual(date.timeIntervalSince1970, stamp.timeIntervalSince1970, accuracy: 1)
        XCTAssertNil(AntigravityService.modificationDate(ofBinaryAt: directory.path + "/missing"))
    }

    // MARK: Output around the JSON and sign-in wording

    func testASupportedAnswerIsStillReusedUntilTheBinaryChanges() async throws {
        let harness = Harness(now: origin)
        for _ in 0..<3 { harness.enqueue(harness.quota()) }

        for step in 1...3 {
            harness.now = origin.addingTimeInterval(Double(step) * 121)
            _ = try await harness.service.fetchUsageMetrics()
        }

        XCTAssertEqual(harness.versionCalls.count, 1)
    }
}
