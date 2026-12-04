import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// `agy` client. No test launches a real binary: the process, clock and binary
/// lookup are injected, and the fake output carries placeholder secrets so a
/// note, error or cached metric that copies them fails the test.
final class AntigravityServiceTests: XCTestCase {
    private let origin = Date(timeIntervalSince1970: 1_800_000_000)

    func testRunsThePrintModeUsageCommandAndMapsTheWindows() async throws {
        let harness = Harness(now: origin)
        harness.enqueue(harness.quota())

        let metrics = try await harness.service.fetchUsageMetrics()

        XCTAssertEqual(harness.calls.count, 1)
        XCTAssertEqual(harness.calls.first?.binary, Harness.binary)
        XCTAssertEqual(harness.calls.first?.arguments, ["-p", "/usage", "--output-format", "json"])
        XCTAssertEqual(metrics.sessionLimit?.used ?? -1, 25, accuracy: 0.001)
        XCTAssertEqual(metrics.weeklyLimit?.used ?? -1, 40, accuracy: 0.001)
        XCTAssertNil(harness.service.lastError)
        XCTAssertNil(harness.service.statusNote)
        assertNoSecrets(in: [try encoded(metrics)])
    }

    func testDisabledProviderNeverResolvesOrLaunchesTheBinary() async {
        let harness = Harness(now: origin)
        harness.enabled = false

        XCTAssertFalse(harness.service.hasAccess)
        do {
            _ = try await harness.service.fetchUsageMetrics()
            XCTFail("a disabled provider must not poll")
        } catch {
            guard case ServiceError.notAuthenticated = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(harness.calls.count, 0)
        XCTAssertEqual(harness.binaryLookups, 0)
    }

    func testProviderSwitchedOffDuringTheVersionCheckNeverLaunchesTheUsageRun() async {
        let harness = Harness(now: origin)
        harness.enqueue(harness.quota())
        harness.disablesDuringVersionCheck = true

        do {
            _ = try await harness.service.fetchUsageMetrics()
            XCTFail("a provider switched off mid-fetch must not poll")
        } catch {
            guard case ServiceError.notAuthenticated = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(harness.versionCalls.count, 1)
        XCTAssertEqual(harness.calls.count, 0)
        guard case .notAuthenticated? = harness.service.lastError else {
            return XCTFail("\(String(describing: harness.service.lastError))")
        }
    }

    func testMissingBinaryIsAnAnswerWithAuthoredCopy() async {
        let harness = Harness(now: origin, binary: nil)

        XCTAssertFalse(harness.service.hasAccess)
        do {
            _ = try await harness.service.fetchUsageMetrics()
            XCTFail("expected notAuthenticated")
        } catch {
            guard case ServiceError.notAuthenticated = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(harness.service.statusNote, AntigravityCopy.notInstalled)
        XCTAssertEqual(harness.calls.count, 0)
    }

    func testRefreshesWithinTheIntervalReplayWithoutLaunching() async throws {
        let harness = Harness(now: origin)
        harness.enqueue(harness.quota())
        _ = try await harness.service.fetchUsageMetrics()

        harness.now = origin.addingTimeInterval(AntigravityService.minimumRequestInterval - 1)
        let replayed = try await harness.service.fetchUsageMetrics()
        XCTAssertEqual(harness.calls.count, 1)
        XCTAssertEqual(replayed.sessionLimit?.used ?? -1, 25, accuracy: 0.001)

        harness.now = origin.addingTimeInterval(AntigravityService.minimumRequestInterval + 1)
        harness.enqueue(harness.quota(sessionRemaining: 0.5))
        let fresh = try await harness.service.fetchUsageMetrics()
        XCTAssertEqual(harness.calls.count, 2)
        XCTAssertEqual(fresh.sessionLimit?.used ?? -1, 50, accuracy: 0.001)
    }

    func testSignInComplaintBecomesNotSignedInAndKeepsNoOutput() async {
        let harness = Harness(now: origin)
        harness.enqueue(AntigravityProcessOutput(
            termination: .exited(1),
            stdout: Data(),
            stderr: Data("Error: not signed in. \(Harness.secret)".utf8)
        ))

        do {
            _ = try await harness.service.fetchUsageMetrics()
            XCTFail("expected notAuthenticated")
        } catch {
            guard case ServiceError.notAuthenticated = error else { return XCTFail("\(error)") }
            assertNoSecrets(in: [error.localizedDescription, String(describing: error)])
        }
        XCTAssertEqual(harness.service.statusNote, AntigravityCopy.notSignedIn)
        assertNoSecrets(in: [harness.service.statusNote])
    }

    func testOutdatedCLIFlagComplaintNamesTheMinimumVersion() async {
        let harness = Harness(now: origin)
        harness.enqueue(AntigravityProcessOutput(
            termination: .exited(2),
            stdout: Data(),
            stderr: Data("error: unknown flag: --output-format".utf8)
        ))

        do {
            _ = try await harness.service.fetchUsageMetrics()
            XCTFail("expected an error")
        } catch {
            assertAPIError(error, "Request failed")
        }
        XCTAssertEqual(harness.service.statusNote, AntigravityCopy.outdated)
    }

    func testUnclassifiedNonZeroExitIsAGenericFailureWithoutProviderText() async {
        let harness = Harness(now: origin)
        harness.enqueue(AntigravityProcessOutput(
            termination: .exited(3),
            stdout: Data(),
            stderr: Data("boom \(Harness.secret)".utf8)
        ))

        do {
            _ = try await harness.service.fetchUsageMetrics()
            XCTFail("expected an error")
        } catch {
            assertAPIError(error, "Request failed")
            assertNoSecrets(in: [error.localizedDescription, String(describing: error)])
        }
        XCTAssertNil(harness.service.statusNote)
    }

    func testTimeoutAndLaunchFailureAreReported() async {
        let timedOut = Harness(now: origin)
        timedOut.enqueue(AntigravityProcessOutput(termination: .timedOut, stdout: Data(), stderr: Data()))
        do {
            _ = try await timedOut.service.fetchUsageMetrics()
            XCTFail("expected a timeout")
        } catch {
            assertAPIError(error, "Request timed out")
        }

        let failed = Harness(now: origin)
        failed.enqueue(AntigravityProcessOutput(termination: .launchFailed, stdout: Data(), stderr: Data()))
        do {
            _ = try await failed.service.fetchUsageMetrics()
            XCTFail("expected a launch failure")
        } catch {
            assertAPIError(error, "Request failed")
        }
        XCTAssertEqual(failed.service.statusNote, AntigravityCopy.notInstalled)
    }

    func testDriftedOutputIsAParsingErrorWithAuthoredCopyAndNoRawText() async {
        let harness = Harness(now: origin)
        harness.enqueue(AntigravityProcessOutput(
            termination: .exited(0),
            stdout: Data(#"{"unexpected":"\#(Harness.secret)"}"#.utf8),
            stderr: Data()
        ))

        do {
            _ = try await harness.service.fetchUsageMetrics()
            XCTFail("expected a parsing error")
        } catch {
            guard case ServiceError.parsingError = error else { return XCTFail("\(error)") }
            assertNoSecrets(in: [error.localizedDescription, String(describing: error)])
        }
        XCTAssertEqual(harness.service.statusNote, AntigravityCopy.unreadable)
        assertNoSecrets(in: [harness.service.statusNote])
    }

    func testPlainTextSignInComplaintOnAZeroExitIsNotSignedIn() async {
        let harness = Harness(now: origin)
        harness.enqueue(AntigravityProcessOutput(
            termination: .exited(0),
            stdout: Data("Please sign in to continue.".utf8),
            stderr: Data()
        ))

        do {
            _ = try await harness.service.fetchUsageMetrics()
            XCTFail("expected notAuthenticated")
        } catch {
            guard case ServiceError.notAuthenticated = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(harness.service.statusNote, AntigravityCopy.notSignedIn)
    }

    func testIncidentalSubstringsAreNotSignInComplaints() async {
        let harness = Harness(now: origin)
        harness.enqueue(AntigravityProcessOutput(
            termination: .exited(1),
            stdout: Data(),
            stderr: Data("connection failed on port 4010 while reading design input".utf8)
        ))
        do {
            _ = try await harness.service.fetchUsageMetrics()
            XCTFail("expected a failure")
        } catch {
            if case ServiceError.notAuthenticated = error { XCTFail("not a sign-in failure") }
        }
        XCTAssertNotEqual(harness.service.statusNote, AntigravityCopy.notSignedIn)
    }

    func testReadableJSONInAnotherShapeIsDriftEvenWhenItMentionsLogin() async {
        let harness = Harness(now: origin)
        harness.enqueue(AntigravityProcessOutput(
            termination: .exited(0),
            stdout: Data(#"{"loginMethod":"oauth","models":[]}"#.utf8),
            stderr: Data()
        ))

        do {
            _ = try await harness.service.fetchUsageMetrics()
            XCTFail("expected a parsing error")
        } catch {
            guard case ServiceError.parsingError = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(harness.service.statusNote, AntigravityCopy.unreadable)
    }

    func testAFailedRefreshReplaysTheFailureUntilTheIntervalPasses() async throws {
        let harness = Harness(now: origin)
        harness.enqueue(AntigravityProcessOutput(termination: .timedOut, stdout: Data(), stderr: Data()))
        _ = try? await harness.service.fetchUsageMetrics()

        harness.now = origin.addingTimeInterval(10)
        do {
            _ = try await harness.service.fetchUsageMetrics()
            XCTFail("the failure should replay")
        } catch {
            assertAPIError(error, "Request timed out")
        }
        XCTAssertEqual(harness.calls.count, 1)

        harness.now = origin.addingTimeInterval(AntigravityService.minimumRequestInterval + 1)
        harness.enqueue(harness.quota())
        let recovered = try await harness.service.fetchUsageMetrics()
        XCTAssertEqual(harness.calls.count, 2)
        XCTAssertNotNil(recovered.sessionLimit)
        XCTAssertNil(harness.service.lastError)
    }

    func testSigningInIsNoticedByTheNextRefreshInsideTheInterval() async throws {
        let harness = Harness(now: origin)
        harness.enqueue(AntigravityProcessOutput(
            termination: .exited(1),
            stdout: Data(),
            stderr: Data("Error: not signed in.".utf8)
        ))
        _ = try? await harness.service.fetchUsageMetrics()
        XCTAssertEqual(harness.service.statusNote, AntigravityCopy.notSignedIn)

        harness.now = origin.addingTimeInterval(10)
        harness.enqueue(harness.quota())
        let recovered = try await harness.service.fetchUsageMetrics()

        XCTAssertEqual(harness.calls.count, 2)
        XCTAssertNotNil(recovered.sessionLimit)
        XCTAssertNil(harness.service.statusNote)
        XCTAssertNil(harness.service.lastError)
    }

    func testAnUpgradeIsNoticedInsideTheInterval() async throws {
        let harness = Harness(now: origin)
        harness.versionAnswer = Harness.version("1.1.2\n")
        harness.enqueue(harness.quota())
        await assertRefusedAsOutdated(harness, "1.1.2")

        harness.versionAnswer = Harness.version("1.1.11\n")
        harness.modificationDate = Date(timeIntervalSince1970: 1_700_000_001)
        harness.now = origin.addingTimeInterval(10)
        _ = try await harness.service.fetchUsageMetrics()

        XCTAssertEqual(harness.calls.count, 1)
        XCTAssertNil(harness.service.statusNote)
    }

    func testARefusalIsNeverCachedSoABadAnswerHealsWithoutAnUpgrade() async throws {
        let harness = Harness(now: origin)
        harness.versionAnswer = Harness.version("1.1.2\n")
        harness.enqueue(harness.quota())
        await assertRefusedAsOutdated(harness, "first")

        // Same file, same modification date: only a fresh answer can correct
        // a refusal that was wrong, such as a `--version` that glitched.
        harness.versionAnswer = Harness.version("1.1.11\n")
        harness.now = origin.addingTimeInterval(10)
        _ = try await harness.service.fetchUsageMetrics()

        XCTAssertEqual(harness.versionCalls.count, 2)
        XCTAssertEqual(harness.calls.count, 1)
        XCTAssertNil(harness.service.statusNote)
    }

    func testAnOldBinaryIsAskedAgainOnEveryRefreshButNeverReceivesUsage() async {
        let harness = Harness(now: origin)
        harness.versionAnswer = Harness.version("1.1.2\n")
        await assertRefusedAsOutdated(harness, "first")

        harness.now = origin.addingTimeInterval(10)
        await assertRefusedAsOutdated(harness, "second")

        XCTAssertEqual(harness.versionCalls.count, 2)
        XCTAssertEqual(harness.calls.count, 0)
    }

    func testALaunchFailureIsNotReplayed() async throws {
        let launchFailed = AntigravityProcessOutput(termination: .launchFailed, stdout: Data(), stderr: Data())
        for failsOnVersion in [true, false] {
            let harness = Harness(now: origin)
            if failsOnVersion {
                harness.versionAnswer = launchFailed
            } else {
                harness.enqueue(launchFailed)
            }
            _ = try? await harness.service.fetchUsageMetrics()
            XCTAssertEqual(harness.service.statusNote, AntigravityCopy.notInstalled)

            harness.versionAnswer = Harness.version("1.1.11\n")
            harness.now = origin.addingTimeInterval(10)
            harness.enqueue(harness.quota())
            let recovered = try await harness.service.fetchUsageMetrics()

            XCTAssertNotNil(recovered.sessionLimit, "failsOnVersion: \(failsOnVersion)")
        }
    }

    func testUnreadableAndGenericFailuresAreStillReplayed() async {
        let outputs = [
            AntigravityProcessOutput(termination: .exited(0), stdout: Data("nonsense".utf8), stderr: Data()),
            AntigravityProcessOutput(termination: .exited(3), stdout: Data(), stderr: Data("boom".utf8))
        ]
        for output in outputs {
            let harness = Harness(now: origin)
            harness.enqueue(output)
            _ = try? await harness.service.fetchUsageMetrics()

            harness.now = origin.addingTimeInterval(10)
            harness.enqueue(harness.quota())
            do {
                _ = try await harness.service.fetchUsageMetrics()
                XCTFail("the failure should replay")
            } catch {
                XCTAssertEqual(harness.calls.count, 1)
            }
        }
    }

    /// `/bin/sh` and `/bin/echo` stand in for `agy`: no Antigravity install.
    func testTheLiveRunnerCapturesOutputAndTermination() async {
        let echoed = await AntigravityLiveProcess.run(binaryPath: "/bin/echo", arguments: ["1.1.11"])
        XCTAssertEqual(echoed.termination, .exited(0))
        XCTAssertEqual(String(bytes: echoed.stdout, encoding: .utf8), "1.1.11\n")

        let failed = await AntigravityLiveProcess.run(
            binaryPath: "/bin/sh",
            arguments: ["-c", "echo nope >&2; exit 3"]
        )
        XCTAssertEqual(failed.termination, .exited(3))
        XCTAssertEqual(String(bytes: failed.stderr, encoding: .utf8), "nope\n")

        let signalled = await AntigravityLiveProcess.run(binaryPath: "/bin/sh", arguments: ["-c", "kill -TERM $$"])
        XCTAssertEqual(signalled.termination, .exited(-1))

        let missing = await AntigravityLiveProcess.run(binaryPath: "/nonexistent/agy", arguments: [])
        XCTAssertEqual(missing.termination, .launchFailed)
    }

    func testTheLiveRunnerStopsAHungProcessAtTheGivenTimeout() async {
        let started = Date()
        let hung = await AntigravityLiveProcess.run(
            binaryPath: "/bin/sleep",
            arguments: ["30"],
            timeout: 0.3
        )
        XCTAssertEqual(hung.termination, .timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    func testLiveEnvironmentAugmentsPathAndSuppressesAutoUpdate() {
        let environment = AntigravityLiveProcess.environment(base: ["PATH": "/usr/bin", "HOME": "/Users/x"])
        XCTAssertEqual(environment["AGY_CLI_DISABLE_AUTO_UPDATE"], "true")
        XCTAssertEqual(environment["NO_COLOR"], "1")
        XCTAssertTrue(environment["PATH"]?.hasPrefix("/usr/bin") == true)
        XCTAssertTrue(environment["PATH"]?.contains("/opt/homebrew/bin") == true)
        XCTAssertEqual(environment["HOME"], "/Users/x")
    }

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

    // MARK: Opt-in outside the app process

    func testTheCLIReadsTheOptInFromTheSharedProjection() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AntigravityEnablement-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "AntigravityEnablement-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        func enabled(isAppProcess: Bool) -> Bool {
            AntigravityService.isEnabled(
                userDefaults: defaults,
                sharedDirectory: directory,
                isAppProcess: isAppProcess
            )
        }

        XCTAssertFalse(enabled(isAppProcess: false), "no projection yet")

        UsageRefreshConfigurationStore.saveVisibility([], directory: directory)
        XCTAssertFalse(enabled(isAppProcess: false), "a visibility file alone, e.g. from an older app, is not an opt-in")

        UsageRefreshConfigurationStore.saveOptedInServices([.antigravity], directory: directory)
        XCTAssertTrue(enabled(isAppProcess: false))
        XCTAssertFalse(enabled(isAppProcess: true), "the app reads its own opt-in")

        defaults.set(true, forKey: StorageKeys.antigravityProviderEnabled)
        UsageRefreshConfigurationStore.saveVisibility([.antigravity], directory: directory)
        XCTAssertFalse(enabled(isAppProcess: false))
        XCTAssertTrue(enabled(isAppProcess: true))
    }

    // MARK: Output around the JSON and sign-in wording

    func testBannerLinesBeforeTheJSONStillMapTheWindows() async throws {
        let harness = Harness(now: origin)
        let quota = harness.quota()
        var stdout = Data("Update available: agy 1.2.0\n[info] loading {profile}\n".utf8)
        stdout.append(quota.stdout)
        harness.enqueue(AntigravityProcessOutput(termination: .exited(0), stdout: stdout, stderr: Data()))

        let metrics = try await harness.service.fetchUsageMetrics()

        XCTAssertEqual(metrics.sessionLimit?.used ?? -1, 25, accuracy: 0.001)
        XCTAssertNil(harness.service.statusNote)
    }

    func testJSONAfterASignInBannerIsDriftNotASignInComplaint() async {
        let harness = Harness(now: origin)
        harness.enqueue(AntigravityProcessOutput(
            termination: .exited(0),
            stdout: Data("Please sign in for more quota.\n{\"hello\":1}\n".utf8),
            stderr: Data()
        ))

        do {
            _ = try await harness.service.fetchUsageMetrics()
            XCTFail("expected a parsing error")
        } catch {
            guard case ServiceError.parsingError = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(harness.service.statusNote, AntigravityCopy.unreadable)
    }

    func testMentioningASignedInSessionIsNotASignInComplaint() async {
        let messages = [
            "Signed in. error: quota backend unavailable",
            "Authenticated session established; request failed",
            "error: could not write the login keychain cache",
            "authentication service latency is high"
        ]
        for message in messages {
            let failed = Harness(now: origin)
            failed.enqueue(AntigravityProcessOutput(
                termination: .exited(1),
                stdout: Data(),
                stderr: Data(message.utf8)
            ))
            do {
                _ = try await failed.service.fetchUsageMetrics()
                XCTFail("expected a failure")
            } catch {
                assertAPIError(error, "Request failed")
            }
            XCTAssertNil(failed.service.statusNote, message)

            let plain = Harness(now: origin)
            plain.enqueue(AntigravityProcessOutput(
                termination: .exited(0),
                stdout: Data(message.utf8),
                stderr: Data()
            ))
            do {
                _ = try await plain.service.fetchUsageMetrics()
                XCTFail("expected a parsing error")
            } catch {
                guard case ServiceError.parsingError = error else { return XCTFail("\(error)") }
            }
            XCTAssertEqual(plain.service.statusNote, AntigravityCopy.unreadable, message)
        }
    }

    func testRealSignInComplaintsAreStillRecognized() async {
        let messages = [
            "Error: not signed in.",
            "You are not logged in.",
            "Please sign in to continue.",
            "Run `agy` to log in.",
            "Please login first",
            "error: authentication required",
            "Authentication failed",
            "request failed: 401 Unauthorized",
            "UNAUTHENTICATED"
        ]
        for message in messages {
            let harness = Harness(now: origin)
            harness.enqueue(AntigravityProcessOutput(
                termination: .exited(1),
                stdout: Data(),
                stderr: Data(message.utf8)
            ))
            do {
                _ = try await harness.service.fetchUsageMetrics()
                XCTFail("expected notAuthenticated")
            } catch {
                guard case ServiceError.notAuthenticated = error else {
                    XCTFail("\(message): \(error)")
                    continue
                }
            }
            XCTAssertEqual(harness.service.statusNote, AntigravityCopy.notSignedIn, message)
        }
    }

    func testASupportedAnswerIsStillReusedUntilTheBinaryChanges() async throws {
        let harness = Harness(now: origin)
        for _ in 0..<3 { harness.enqueue(harness.quota()) }

        for step in 1...3 {
            harness.now = origin.addingTimeInterval(Double(step) * 121)
            _ = try await harness.service.fetchUsageMetrics()
        }

        XCTAssertEqual(harness.versionCalls.count, 1)
    }

    func testASignedOutAnswerReportedThroughTheStatusFieldIsNotSignedIn() async {
        for code in [Int32(0), 1] {
            let harness = Harness(now: origin)
            harness.enqueue(AntigravityProcessOutput(
                termination: .exited(code),
                stdout: Data(Harness.signedOutDocument(response: "You are not signed in. Run agy to log in.").utf8),
                stderr: Data()
            ))

            do {
                _ = try await harness.service.fetchUsageMetrics()
                XCTFail("expected notAuthenticated (exit \(code))")
            } catch {
                guard case ServiceError.notAuthenticated = error else { return XCTFail("\(code): \(error)") }
                assertNoSecrets(in: [error.localizedDescription, String(describing: error)])
            }
            XCTAssertEqual(harness.service.statusNote, AntigravityCopy.notSignedIn, "exit \(code)")
        }
    }

    func testASignedOutStatusWithoutWordsIsStillNotSignedIn() async {
        for status in ["SIGNED_OUT", "UNAUTHENTICATED", "unauthorized"] {
            let harness = Harness(now: origin)
            harness.enqueue(AntigravityProcessOutput(
                termination: .exited(0),
                stdout: Data(Harness.signedOutDocument(status: status, response: "").utf8),
                stderr: Data()
            ))

            do {
                _ = try await harness.service.fetchUsageMetrics()
                XCTFail("expected notAuthenticated for \(status)")
            } catch {
                guard case ServiceError.notAuthenticated = error else { return XCTFail("\(status): \(error)") }
            }
            XCTAssertEqual(harness.service.statusNote, AntigravityCopy.notSignedIn, status)
        }
    }

    func testAnotherNonSuccessStatusIsAGenericFailureNotDrift() async {
        let harness = Harness(now: origin)
        harness.enqueue(AntigravityProcessOutput(
            termination: .exited(0),
            stdout: Data(Harness.signedOutDocument(status: "ERROR", response: "backend unavailable \(Harness.secret)").utf8),
            stderr: Data()
        ))

        do {
            _ = try await harness.service.fetchUsageMetrics()
            XCTFail("expected a failure")
        } catch {
            assertAPIError(error, "Request failed")
            assertNoSecrets(in: [error.localizedDescription, String(describing: error)])
        }
        XCTAssertNil(harness.service.statusNote)
        assertNoSecrets(in: [harness.service.statusNote])
    }

    func testASuccessStatusWithoutQuotaIsStillDrift() async {
        let harness = Harness(now: origin)
        harness.enqueue(AntigravityProcessOutput(
            termination: .exited(0),
            stdout: Data(Harness.signedOutDocument(status: "SUCCESS", response: "You are not signed in.").utf8),
            stderr: Data()
        ))

        do {
            _ = try await harness.service.fetchUsageMetrics()
            XCTFail("expected a parsing error")
        } catch {
            guard case ServiceError.parsingError = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(harness.service.statusNote, AntigravityCopy.unreadable)
    }

    func testASignInComplaintCutMidCharacterByTheCaptureLimitIsStillRead() async {
        // The classifier reads the first 4,096 bytes. Land a two-byte
        // character across that edge: strict UTF-8 decoding of the slice
        // would fail and throw the whole complaint away.
        let complaint = "Error: not signed in. "
        let filler = String(repeating: "x", count: 4_096 - complaint.utf8.count - 1)
        let stdout = Data((complaint + filler + "é tail").utf8)
        XCTAssertNil(String(bytes: stdout.prefix(4_096), encoding: .utf8), "the slice must end inside a character")

        let harness = Harness(now: origin)
        harness.enqueue(AntigravityProcessOutput(termination: .exited(1), stdout: stdout, stderr: Data()))

        do {
            _ = try await harness.service.fetchUsageMetrics()
            XCTFail("expected notAuthenticated")
        } catch {
            guard case ServiceError.notAuthenticated = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(harness.service.statusNote, AntigravityCopy.notSignedIn)
    }

    func testAnInvalidByteInStderrDoesNotHideAComplaintAroundIt() async {
        let harness = Harness(now: origin)
        var stderr = Data("warning: ".utf8)
        stderr.append(0xFF)
        stderr.append(Data(" not signed in".utf8))
        harness.enqueue(AntigravityProcessOutput(termination: .exited(1), stdout: Data(), stderr: stderr))

        do {
            _ = try await harness.service.fetchUsageMetrics()
            XCTFail("expected notAuthenticated")
        } catch {
            guard case ServiceError.notAuthenticated = error else { return XCTFail("\(error)") }
        }
    }

    // MARK: Helpers

    private func assertRefusedAsOutdated(_ harness: Harness, _ context: String, line: UInt = #line) async {
        do {
            _ = try await harness.service.fetchUsageMetrics()
            XCTFail("an old agy must not be asked for usage: \(context)", line: line)
        } catch {
            assertAPIError(error, "Request failed", line: line)
        }
        XCTAssertEqual(harness.calls.count, 0, context, line: line)
        XCTAssertEqual(harness.service.statusNote, AntigravityCopy.outdated, context, line: line)
    }

    private func assertAPIError(_ error: Error, _ expected: String, line: UInt = #line) {
        guard case let ServiceError.apiError(message) = error else {
            return XCTFail("expected apiError, got \(error)", line: line)
        }
        XCTAssertEqual(message, expected, line: line)
    }

    func testCancellingTheFetchStopsTheRunningProcessAndIsNotRemembered() async throws {
        let harness = Harness(now: origin)
        harness.blocksUsageRunUntilCancelled = true

        let fetch = Task { try await harness.service.fetchUsageMetrics() }
        for _ in 0..<400 where !harness.usageRunStarted {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(harness.usageRunStarted)

        fetch.cancel()
        do {
            _ = try await fetch.value
            XCTFail("a cancelled fetch must not return metrics")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertTrue(harness.usageRunSawCancellation, "the cancel must reach the running process")

        // The cancelled run is not an answer: the next refresh asks again
        // instead of replaying a timeout for two minutes.
        harness.blocksUsageRunUntilCancelled = false
        harness.enqueue(harness.quota())
        let metrics = try await harness.service.fetchUsageMetrics()
        XCTAssertEqual(metrics.sessionLimit?.used ?? -1, 25, accuracy: 0.001)
        XCTAssertNil(harness.service.lastError)
    }

    func testRunTimeoutsFitInsideTheCLIDefaultTimeout() async throws {
        let harness = Harness(now: origin)
        harness.enqueue(harness.quota())

        _ = try await harness.service.fetchUsageMetrics()

        XCTAssertEqual(
            harness.timeouts,
            [AntigravityLiveProcess.versionTimeout, AntigravityLiveProcess.usageTimeout]
        )
        XCTAssertLessThan(
            AntigravityLiveProcess.versionTimeout + AntigravityLiveProcess.usageTimeout,
            UsageRefreshCLI.defaultTimeout
        )
    }

    private func assertNoSecrets(in values: [String?], line: UInt = #line) {
        for value in values.compactMap({ $0 }) {
            XCTAssertFalse(value.contains(Harness.secret), line: line)
        }
    }

    private func encoded(_ metrics: UsageMetrics) throws -> String {
        String(decoding: try JSONEncoder().encode(metrics), as: UTF8.self)
    }
}

private nonisolated final class Harness: @unchecked Sendable {
    static let binary = "/opt/test/bin/agy"
    static let secret = "secret-token-value"

    struct Call: Equatable {
        var binary: String
        var arguments: [String]
    }

    let service: AntigravityService

    private let lock = NSLock()
    private var instant: Date
    private var isEnabled = true
    private var switchOffOnVersionCheck = false
    private var binaryPath: String?
    private var lookups = 0
    private var storedCalls: [Call] = []
    private var storedVersionCalls: [Call] = []
    private var storedArguments: [[String]] = []
    private var storedTimeouts: [TimeInterval] = []
    private var blocksUsage = false
    private var usageStarted = false
    private var usageSawCancellation = false
    private var storedVersionAnswer = Harness.version("1.1.11")
    private var modified: Date? = Date(timeIntervalSince1970: 1_700_000_000)
    private var queued: [AntigravityProcessOutput] = []

    init(now: Date, binary: String? = Harness.binary) {
        instant = now
        binaryPath = binary
        let box = Box()
        service = AntigravityService(dependencies: box.dependencies)
        box.harness = self
    }

    var now: Date {
        get { locked { instant } }
        set { locked { instant = newValue } }
    }

    var enabled: Bool {
        get { locked { isEnabled } }
        set { locked { isEnabled = newValue } }
    }

    /// Models the user turning the provider off while `--version` is running.
    var disablesDuringVersionCheck: Bool {
        get { locked { switchOffOnVersionCheck } }
        set { locked { switchOffOnVersionCheck = newValue } }
    }

    var binary: String? {
        get { locked { binaryPath } }
        set { locked { binaryPath = newValue } }
    }

    var modificationDate: Date? {
        get { locked { modified } }
        set { locked { modified = newValue } }
    }

    var versionAnswer: AntigravityProcessOutput {
        get { locked { storedVersionAnswer } }
        set { locked { storedVersionAnswer = newValue } }
    }

    /// Usage runs only. `--version` runs are in `versionCalls`.
    var calls: [Call] { locked { storedCalls } }
    var versionCalls: [Call] { locked { storedVersionCalls } }
    var allArguments: [[String]] { locked { storedArguments } }
    /// The timeout each run was given, `--version` and usage alike.
    var timeouts: [TimeInterval] { locked { storedTimeouts } }

    /// Makes the usage run hang like a stuck `agy` until its task is cancelled.
    var blocksUsageRunUntilCancelled: Bool {
        get { locked { blocksUsage } }
        set { locked { blocksUsage = newValue } }
    }

    var usageRunStarted: Bool { locked { usageStarted } }
    var usageRunSawCancellation: Bool { locked { usageSawCancellation } }

    fileprivate func hangUntilCancelled() async -> AntigravityProcessOutput {
        locked { usageStarted = true }
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        locked { usageSawCancellation = true }
        // What the live process reports once it has been killed.
        return AntigravityProcessOutput(termination: .timedOut, stdout: Data(), stderr: Data())
    }
    var binaryLookups: Int { locked { lookups } }

    func enqueue(_ output: AntigravityProcessOutput) {
        locked { queued.append(output) }
    }

    static func version(
        _ stdout: String,
        stderr: String = "",
        termination: AntigravityProcessOutput.Termination = .exited(0)
    ) -> AntigravityProcessOutput {
        AntigravityProcessOutput(
            termination: termination,
            stdout: Data(stdout.utf8),
            stderr: Data(stderr.utf8)
        )
    }

    /// The live envelope of `agy -p /usage --output-format json` (agy 1.5.23),
    /// with the status and response a signed-out run is assumed to carry. It
    /// has no `command.data.groups`, which is what makes it not a quota.
    static func signedOutDocument(status: String = "ERROR", response: String) -> String {
        """
        {"conversation_id":"","status":"\(status)","response":"\(response)","duration_seconds":0,\
        "num_turns":0,"usage":{"input_tokens":0,"output_tokens":0,"thinking_tokens":0,\
        "cache_read_tokens":0,"total_tokens":0},"command":{"name":"usage","data":{}}}
        """
    }

    func quota(sessionRemaining: Double = 0.75) -> AntigravityProcessOutput {
        let json = """
        {"groups":[{"displayName":"Gemini Models","buckets":[\
        {"bucketId":"gemini-5h","remaining":{"remainingFraction":\(sessionRemaining)},\
        "resetTime":"2026-12-01T10:00:00Z"},\
        {"bucketId":"gemini-weekly","remaining":{"remainingFraction":0.6},\
        "resetTime":"2026-12-05T00:00:00Z"}]}],\
        "account":{"email":"\(Self.secret)@example.invalid"}}
        """
        return AntigravityProcessOutput(termination: .exited(0), stdout: Data(json.utf8), stderr: Data())
    }

    fileprivate func resolve() -> String? {
        locked {
            lookups += 1
            return binaryPath
        }
    }

    fileprivate func run(
        _ binary: String,
        _ arguments: [String],
        _ timeout: TimeInterval
    ) -> AntigravityProcessOutput {
        locked {
            storedArguments.append(arguments)
            storedTimeouts.append(timeout)
            if arguments == AntigravityService.versionArguments {
                storedVersionCalls.append(Call(binary: binary, arguments: arguments))
                if switchOffOnVersionCheck { isEnabled = false }
                return storedVersionAnswer
            }
            storedCalls.append(Call(binary: binary, arguments: arguments))
            return queued.isEmpty
                ? AntigravityProcessOutput(termination: .launchFailed, stdout: Data(), stderr: Data())
                : queued.removeFirst()
        }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// Breaks the init cycle: the dependencies need the harness, the harness
    /// needs the service those dependencies build. The closures hold the box
    /// strongly (it must outlive `init`); the box holds the harness weakly.
    private final class Box: @unchecked Sendable {
        weak var harness: Harness?

        var dependencies: AntigravityServiceDependencies {
            AntigravityServiceDependencies(
                isEnabled: { self.harness?.enabled ?? false },
                resolveBinary: { self.harness?.resolve() },
                binaryModificationDate: { _ in self.harness?.modificationDate },
                now: { self.harness?.now ?? Date() },
                minimumInterval: AntigravityService.minimumRequestInterval,
                run: { binary, arguments, timeout in
                    if arguments == AntigravityService.usageArguments,
                       self.harness?.blocksUsageRunUntilCancelled == true {
                        return await self.harness?.hangUntilCancelled()
                            ?? AntigravityProcessOutput(termination: .launchFailed, stdout: Data(), stderr: Data())
                    }
                    return self.harness?.run(binary, arguments, timeout)
                        ?? AntigravityProcessOutput(termination: .launchFailed, stdout: Data(), stderr: Data())
                }
            )
        }
    }
}
