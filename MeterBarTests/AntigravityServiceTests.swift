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

    func testLiveEnvironmentAugmentsPathAndSuppressesAutoUpdate() {
        let environment = AntigravityLiveProcess.environment(base: ["PATH": "/usr/bin", "HOME": "/Users/x"])
        XCTAssertEqual(environment["AGY_CLI_DISABLE_AUTO_UPDATE"], "true")
        XCTAssertEqual(environment["NO_COLOR"], "1")
        XCTAssertTrue(environment["PATH"]?.hasPrefix("/usr/bin") == true)
        XCTAssertTrue(environment["PATH"]?.contains("/opt/homebrew/bin") == true)
        XCTAssertEqual(environment["HOME"], "/Users/x")
    }

    // MARK: Helpers

    private func assertAPIError(_ error: Error, _ expected: String, line: UInt = #line) {
        guard case let ServiceError.apiError(message) = error else {
            return XCTFail("expected apiError, got \(error)", line: line)
        }
        XCTAssertEqual(message, expected, line: line)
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
    private var binaryPath: String?
    private var lookups = 0
    private var storedCalls: [Call] = []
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

    var calls: [Call] { locked { storedCalls } }
    var binaryLookups: Int { locked { lookups } }

    func enqueue(_ output: AntigravityProcessOutput) {
        locked { queued.append(output) }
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

    fileprivate func run(_ binary: String, _ arguments: [String]) -> AntigravityProcessOutput {
        locked {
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
                now: { self.harness?.now ?? Date() },
                minimumInterval: AntigravityService.minimumRequestInterval,
                run: { binary, arguments in
                    self.harness?.run(binary, arguments)
                        ?? AntigravityProcessOutput(termination: .launchFailed, stdout: Data(), stderr: Data())
                }
            )
        }
    }
}
