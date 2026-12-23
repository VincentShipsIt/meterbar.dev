import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// Fixtures shared by the `AntigravityService` test classes.
class AntigravityServiceTestCase: XCTestCase {
    let origin = Date(timeIntervalSince1970: 1_800_000_000)

    func assertRefusedAsOutdated(_ harness: Harness, _ context: String, line: UInt = #line) async {
        do {
            _ = try await harness.service.fetchUsageMetrics()
            XCTFail("an old agy must not be asked for usage: \(context)", line: line)
        } catch {
            assertAPIError(error, "Request failed", line: line)
        }
        XCTAssertEqual(harness.calls.count, 0, context, line: line)
        XCTAssertEqual(harness.service.statusNote, AntigravityCopy.outdated, context, line: line)
    }

    func assertAPIError(_ error: Error, _ expected: String, line: UInt = #line) {
        guard case let ServiceError.apiError(message) = error else {
            return XCTFail("expected apiError, got \(error)", line: line)
        }
        XCTAssertEqual(message, expected, line: line)
    }

    func assertNoSecrets(in values: [String?], line: UInt = #line) {
        for value in values.compactMap({ $0 }) {
            XCTAssertFalse(value.contains(Harness.secret), line: line)
        }
    }
}

nonisolated final class Harness: @unchecked Sendable {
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
