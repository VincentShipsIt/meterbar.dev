import Combine
import Foundation
import MeterBarShared

/// What one `agy` run produced. The captured text is classified immediately
/// and never stored, logged or copied into an error.
struct AntigravityProcessOutput: Sendable, Equatable {
    enum Termination: Sendable, Equatable {
        case exited(Int32)
        case timedOut
        case launchFailed
    }

    var termination: Termination
    var stdout: Data
    var stderr: Data
}

/// Injected edges for `AntigravityService`. Production uses `live`; tests
/// replace the binary lookup, clock and process so no test runs a real `agy`.
struct AntigravityServiceDependencies: Sendable {
    var isEnabled: @Sendable () -> Bool
    var resolveBinary: @Sendable () -> String?
    var now: @Sendable () -> Date
    var minimumInterval: TimeInterval
    var run: @Sendable (_ binaryPath: String, _ arguments: [String]) async -> AntigravityProcessOutput

    static let live = AntigravityServiceDependencies(
        isEnabled: {
            UserDefaults.standard.bool(forKey: StorageKeys.antigravityProviderEnabled)
        },
        resolveBinary: { AntigravityService.resolveBinary() },
        now: { Date() },
        minimumInterval: AntigravityService.minimumRequestInterval,
        run: AntigravityLiveProcess.run
    )
}

/// Production process launch through `ManagedProcess`, so a hung `agy` is
/// killed with its whole process group when the timeout fires.
nonisolated enum AntigravityLiveProcess {
    static let timeout: TimeInterval = 60
    /// The JSON is a few KB. The cap only bounds a pathological child.
    static let maxCaptureBytes = 1_024 * 1_024

    static func run(binaryPath: String, arguments: [String]) async -> AntigravityProcessOutput {
        let cancellation = ManagedProcess.Cancellation()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let result = ManagedProcess.run(
                        executable: binaryPath,
                        arguments: arguments,
                        environment: environment(),
                        workingDirectory: ServiceSupport.realHomeDirectory(),
                        timeout: timeout,
                        maxCaptureBytes: maxCaptureBytes,
                        cancellation: cancellation
                    )
                    continuation.resume(returning: output(from: result))
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    /// Internal so tests can pin the spawned environment.
    static func environment(
        base: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var environment = base
        // launchd's bare GUI PATH lacks the directories `agy`'s own runtime
        // lives in.
        environment["PATH"] = CLIBinaryLocator.augmentedPATH(environment: base)
        environment["NO_COLOR"] = "1"
        environment["FORCE_COLOR"] = "0"
        environment["TERM"] = "dumb"
        // A background poll must never replace the user's installed `agy`.
        environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        return environment
    }

    static func output(from result: ManagedProcess.Result) -> AntigravityProcessOutput {
        let termination: AntigravityProcessOutput.Termination
        switch result.termination {
        case let .exited(code): termination = .exited(code)
        case .timedOut, .cancelled: termination = .timedOut
        case .signalled: termination = .exited(-1)
        case .launchFailed: termination = .launchFailed
        }
        return AntigravityProcessOutput(
            termination: termination,
            stdout: result.stdoutCapture,
            stderr: result.stderrCapture
        )
    }
}

/// Reads Antigravity quota from the CLI's own print mode:
/// `agy -p /usage --output-format json` (agy 1.1.11 or later).
///
/// MeterBar never reads an Antigravity credential, never signs in, and never
/// calls a Google endpoint. `agy` owns its sign-in; the poll only runs the
/// installed CLI the way a user would. The output is not a published schema,
/// so `AntigravityUsageParser` treats any other shape as drift. Refreshes
/// coalesce and wait at least two minutes, and a disabled provider never
/// resolves or launches the binary.
final class AntigravityService: ObservableObject, SimpleUsageProviding {
    nonisolated static let shared = AntigravityService()
    static let minimumRequestInterval: TimeInterval = 120
    nonisolated static let usageArguments = ["-p", "/usage", "--output-format", "json"]

    @Published private(set) var lastError: ServiceError?
    /// Authored state copy for an empty card and the Settings row.
    @Published private(set) var statusNote: String?

    private let dependencies: AntigravityServiceDependencies
    private var replay: Replay?
    private var inFlight: Task<UsageMetrics, Error>?

    init(dependencies: AntigravityServiceDependencies = .live) {
        self.dependencies = dependencies
    }

    nonisolated static func resolveBinary() -> String? {
        CLIBinaryLocator.resolve(command: "agy", overrideEnvVar: "ANTIGRAVITY_CLI_PATH")
    }

    /// Whether the CLI exists. Never launches it.
    nonisolated static func currentProbe() -> AntigravityCLIProbe {
        guard UserDefaults.standard.bool(forKey: StorageKeys.antigravityProviderEnabled) else {
            return .disabled
        }
        return resolveBinary() == nil ? .notInstalled : .installed
    }

    /// File lookup only. A disabled provider resolves nothing.
    var hasAccess: Bool {
        guard dependencies.isEnabled() else { return false }
        return dependencies.resolveBinary() != nil
    }

    func fetchUsageMetrics() async throws -> UsageMetrics {
        guard dependencies.isEnabled() else {
            lastError = .notAuthenticated
            throw ServiceError.notAuthenticated
        }
        if let inFlight {
            return try await inFlight.value
        }
        let task = Task { try await self.perform() }
        inFlight = task
        defer { inFlight = nil }
        return try await task.value
    }

    // MARK: - Run

    private func perform() async throws -> UsageMetrics {
        if let replay, dependencies.now() < replay.until {
            return try materialize(replay)
        }
        guard let binaryPath = dependencies.resolveBinary() else {
            statusNote = AntigravityCopy.notInstalled
            lastError = .notAuthenticated
            throw ServiceError.notAuthenticated
        }
        let sentAt = dependencies.now()
        let run = dependencies.run
        let output = await run(binaryPath, Self.usageArguments)
        return try interpret(output, sentAt: sentAt)
    }

    private func interpret(_ output: AntigravityProcessOutput, sentAt: Date) throws -> UsageMetrics {
        switch output.termination {
        case .launchFailed:
            try fail(.apiError("Request failed"), note: AntigravityCopy.notInstalled, at: sentAt)
        case .timedOut:
            try fail(.apiError("Request timed out"), note: nil, at: sentAt)
        case let .exited(code) where code != 0:
            try failure(for: output, at: sentAt)
        case .exited:
            break
        }
        do {
            let groups = try AntigravityUsageParser.parse(output.stdout)
            let metrics = AntigravityUsageParser.metrics(from: groups, now: dependencies.now())
            statusNote = nil
            lastError = nil
            remember(at: sentAt, metrics: metrics, error: nil)
            return metrics
        } catch {
            // A zero exit with plain text (not JSON) can still be a sign-in or
            // version complaint printed to stdout. Readable JSON that is not
            // the quota shape is drift, whatever words it happens to contain.
            if (try? JSONSerialization.jsonObject(with: output.stdout)) == nil,
               let classified = classify(output) {
                try fail(classified.error, note: classified.note, at: sentAt)
            }
            try fail(ServiceSupport.serviceError(from: error), note: AntigravityCopy.unreadable, at: sentAt)
        }
    }

    private func failure(for output: AntigravityProcessOutput, at sentAt: Date) throws -> Never {
        if let classified = classify(output) {
            try fail(classified.error, note: classified.note, at: sentAt)
        }
        try fail(.apiError("Request failed"), note: nil, at: sentAt)
    }

    /// Sign-in and version complaints, matched on fixed phrases only. The
    /// captured text itself is never kept.
    private func classify(_ output: AntigravityProcessOutput) -> (error: ServiceError, note: String)? {
        let stderr = String(bytes: output.stderr, encoding: .utf8) ?? ""
        let stdout = String(bytes: output.stdout.prefix(4_096), encoding: .utf8) ?? ""
        let words = Self.words(in: stderr + " " + stdout)
        let signInPhrases = [
            "not signed in", "sign in", "signed in", "log in", "login", "unauthenticated", "unauthorized",
            "authenticate", "authenticated", "authentication", "401"
        ]
        if signInPhrases.contains(where: { Self.contains(phrase: $0, in: words) }) {
            return (.notAuthenticated, AntigravityCopy.notSignedIn)
        }
        let versionPhrases = [
            "unknown flag", "unknown option", "unrecognized", "invalid flag", "unexpected argument"
        ]
        if versionPhrases.contains(where: { Self.contains(phrase: $0, in: words) }) {
            return (.apiError("Request failed"), AntigravityCopy.outdated)
        }
        return nil
    }

    /// Lowercased alphanumeric words, so a phrase only matches whole words:
    /// "design input" is not "sign in" and port 4010 is not "401".
    private static func words(in text: String) -> [String] {
        text.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }

    private static func contains(phrase: String, in words: [String]) -> Bool {
        let target = phrase.split(separator: " ").map(String.init)
        guard !target.isEmpty, words.count >= target.count else { return false }
        for start in 0...(words.count - target.count)
        where Array(words[start..<(start + target.count)]) == target {
            return true
        }
        return false
    }

    private func fail(_ error: ServiceError, note: String?, at sentAt: Date) throws -> Never {
        statusNote = note
        lastError = error
        remember(at: sentAt, metrics: nil, error: error)
        throw error
    }

    // MARK: - Replay

    private func remember(at sentAt: Date, metrics: UsageMetrics?, error: ServiceError?) {
        replay = Replay(
            until: sentAt.addingTimeInterval(dependencies.minimumInterval),
            metrics: metrics,
            error: error,
            statusNote: statusNote
        )
    }

    private func materialize(_ replay: Replay) throws -> UsageMetrics {
        statusNote = replay.statusNote
        lastError = replay.error
        if let error = replay.error {
            throw error
        }
        return replay.metrics ?? UsageMetrics(service: .antigravity)
    }

    /// Interval replay. One CLI, one account, one clock.
    private struct Replay {
        let until: Date
        let metrics: UsageMetrics?
        let error: ServiceError?
        let statusNote: String?
    }
}
