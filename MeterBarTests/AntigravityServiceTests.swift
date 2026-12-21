import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// `agy` client. No test launches a real binary: the process, clock and binary
/// lookup are injected, and the fake output carries placeholder secrets so a
/// note, error or cached metric that copies them fails the test.
final class AntigravityServiceTests: AntigravityServiceTestCase {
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

    private func encoded(_ metrics: UsageMetrics) throws -> String {
        String(decoding: try JSONEncoder().encode(metrics), as: UTF8.self)
    }
}
