import Combine
import Foundation
import MeterBarShared

/// What one `agy` run produced. The captured text is classified immediately
/// and never stored, logged or copied into an error.
nonisolated struct AntigravityProcessOutput: Sendable, Equatable {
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
    /// When the resolved binary last changed, so a version answer is reused
    /// only for the same file. Nil means "unknown, ask again".
    var binaryModificationDate: @Sendable (_ binaryPath: String) -> Date?
    var now: @Sendable () -> Date
    var minimumInterval: TimeInterval
    var run: @Sendable (_ binaryPath: String, _ arguments: [String], _ timeout: TimeInterval) async
        -> AntigravityProcessOutput

    static let live = AntigravityServiceDependencies(
        isEnabled: { AntigravityService.isEnabled() },
        resolveBinary: { AntigravityService.resolveBinary() },
        binaryModificationDate: { AntigravityService.modificationDate(ofBinaryAt: $0) },
        now: { Date() },
        minimumInterval: AntigravityService.minimumRequestInterval,
        run: AntigravityLiveProcess.run
    )
}

/// Production process launch through `ManagedProcess`, so a hung `agy` is
/// killed with its whole process group when the timeout fires.
nonisolated enum AntigravityLiveProcess {
    /// One refresh may run both, and `meterbar refresh` gives up after 60s by
    /// default, so the two together must stay under that.
    static let versionTimeout: TimeInterval = 10
    static let usageTimeout: TimeInterval = 30
    /// The JSON is a few KB. The cap only bounds a pathological child.
    static let maxCaptureBytes = 1_024 * 1_024

    static func run(
        binaryPath: String,
        arguments: [String],
        timeout: TimeInterval = usageTimeout
    ) async -> AntigravityProcessOutput {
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
/// `agy --version` is asked first, once per binary file, and an older or
/// unreadable answer stops the refresh before `/usage` is sent.
///
/// MeterBar never reads an Antigravity credential, never signs in, and never
/// calls a Google endpoint. `agy` owns its sign-in; the poll only runs the
/// installed CLI the way a user would. The output is not a published schema,
/// so `AntigravityUsageParser` treats any other shape as drift. Refreshes
/// coalesce and wait at least two minutes, except after a failure the user can
/// fix (not signed in, outdated, not launchable), so the next refresh sees the
/// fix. A disabled provider never resolves or launches the binary.
final class AntigravityService: ObservableObject, SimpleUsageProviding {
    nonisolated static let shared = AntigravityService()
    static let minimumRequestInterval: TimeInterval = 120
    nonisolated static let usageArguments = ["-p", "/usage", "--output-format", "json"]
    nonisolated static let versionArguments = ["--version"]

    @Published private(set) var lastError: ServiceError?
    /// Authored state copy for an empty card and the Settings row.
    @Published private(set) var statusNote: String?

    private let dependencies: AntigravityServiceDependencies
    private var replay: Replay?
    private var inFlight: Task<UsageMetrics, Error>?
    private var versionCheck: VersionCheck?

    init(dependencies: AntigravityServiceDependencies = .live) {
        self.dependencies = dependencies
    }

    nonisolated static func resolveBinary() -> String? {
        CLIBinaryLocator.resolve(command: "agy", overrideEnvVar: "ANTIGRAVITY_CLI_PATH")
    }

    /// Of the file behind any symlink, so an upgrade that repoints a link or
    /// rewrites its target is seen.
    nonisolated static func modificationDate(ofBinaryAt path: String) -> Date? {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let attributes = try? FileManager.default.attributesOfItem(atPath: resolved)
        return attributes?[.modificationDate] as? Date
    }

    /// The opt-in, read from the shared projection outside the app process:
    /// the CLI has no access to the app's preferences.
    nonisolated static func isEnabled(
        userDefaults: UserDefaults = .standard,
        sharedDirectory: @autoclosure () -> URL? = SharedMetricsStore.containerURL,
        isAppProcess: Bool = ProviderEnablement.isAppProcess
    ) -> Bool {
        ProviderEnablement.isEnabled(
            .antigravity,
            preferenceKey: StorageKeys.antigravityProviderEnabled,
            userDefaults: userDefaults,
            sharedDirectory: sharedDirectory(),
            isAppProcess: isAppProcess
        )
    }

    /// Whether the CLI exists. Never launches it.
    nonisolated static func currentProbe() -> AntigravityCLIProbe {
        guard isEnabled() else {
            return .disabled
        }
        return resolveBinary() == nil ? .notInstalled : .installed
    }

    /// File lookup only. A disabled provider resolves nothing.
    var hasAccess: Bool {
        guard dependencies.isEnabled() else { return false }
        return dependencies.resolveBinary() != nil
    }

    /// `/usage` reports quota fractions per model and no cumulative counter or
    /// spend, so there is nothing to difference into a dated series.
    var latestUsageObservation: ProviderUsageObservation? { nil }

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
        // `task` is unstructured, so cancelling this caller must be forwarded
        // by hand or the `agy` process outlives a refresh that gave up on it.
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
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
        try await requireSupportedVersion(of: binaryPath, at: sentAt)
        // The version probe can take a while; the user may have switched the provider off meanwhile.
        guard dependencies.isEnabled() else {
            lastError = .notAuthenticated
            throw ServiceError.notAuthenticated
        }
        let run = dependencies.run
        let output = await run(binaryPath, Self.usageArguments, AntigravityLiveProcess.usageTimeout)
        // A cancelled run reports as timed out. Neither that nor the partial
        // output is an answer, so it must not be remembered or replayed.
        try Task.checkCancellation()
        return try interpret(output, sentAt: sentAt)
    }

    /// Throws unless this binary is new enough to be asked for usage. Only a
    /// supported answer about a file with a known date is remembered: a refusal
    /// is asked again next time, so a glitched `--version` cannot lock the
    /// provider out until the binary changes.
    private func requireSupportedVersion(of binaryPath: String, at sentAt: Date) async throws {
        let modifiedAt = dependencies.binaryModificationDate(binaryPath)
        if let versionCheck, versionCheck.binaryPath == binaryPath, versionCheck.modifiedAt == modifiedAt {
            return
        }
        versionCheck = nil
        let run = dependencies.run
        let output = await run(binaryPath, Self.versionArguments, AntigravityLiveProcess.versionTimeout)
        try Task.checkCancellation()
        switch output.termination {
        case .launchFailed:
            try fail(.apiError("Request failed"), note: AntigravityCopy.notInstalled, at: sentAt)
        case .timedOut:
            try fail(.apiError("Request timed out"), note: nil, at: sentAt)
        case .exited:
            break
        }
        guard AntigravityCLIVersion.isSupported(output) else {
            try fail(.apiError("Request failed"), note: AntigravityCopy.outdated, at: sentAt)
        }
        versionCheck = modifiedAt.map { VersionCheck(binaryPath: binaryPath, modifiedAt: $0) }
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
        let documents = AntigravityUsageParser.jsonDocuments(in: output.stdout)
        do {
            let groups = try AntigravityUsageParser.parse(documents: documents)
            let metrics = AntigravityUsageParser.metrics(from: groups, now: dependencies.now())
            statusNote = nil
            lastError = nil
            remember(at: sentAt, metrics: metrics, error: nil)
            return metrics
        } catch {
            // A zero exit with plain text (not JSON) can still be a sign-in or
            // version complaint printed to stdout. Readable JSON that is not
            // the quota shape is drift, whatever words it happens to contain.
            if documents.isEmpty,
               let classified = classify(output) {
                try fail(classified.error, note: classified.note, at: sentAt)
            }
            // Readable JSON that reports its own non-SUCCESS status is the
            // CLI saying it could not answer (signed out, for one), not a
            // quota shape that drifted.
            if let reported = AntigravityUsageParser.reportedFailure(inDocuments: documents) {
                let classified = Self.classify(text: reported)
                try fail(classified?.error ?? .apiError("Request failed"), note: classified?.note, at: sentAt)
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
        // Lossy on purpose: the 4 KB slice can end inside a character, and a
        // strict decode would throw the whole complaint away.
        // swiftlint:disable optional_data_string_conversion
        let stderr = String(decoding: output.stderr, as: UTF8.self)
        let stdout = String(decoding: output.stdout.prefix(4_096), as: UTF8.self)
        // swiftlint:enable optional_data_string_conversion
        return Self.classify(text: stderr + " " + stdout)
    }

    private static func classify(text: String) -> (error: ServiceError, note: String)? {
        let words = Self.words(in: text)
        if signInPhraseTokens.contains(where: { contains(tokens: $0, in: words) }) {
            return (.notAuthenticated, AntigravityCopy.notSignedIn)
        }
        if versionPhraseTokens.contains(where: { contains(tokens: $0, in: words) }) {
            return (.apiError("Request failed"), AntigravityCopy.outdated)
        }
        return nil
    }

    /// Complaints only. "Signed in" or "authentication service" on its own also
    /// appears in output that failed for some other reason.
    private static let signInPhraseTokens: [[String]] = [
        "not signed in", "not logged in", "not authenticated", "unauthenticated", "unauthorized", "401",
        "please sign in", "please log in", "please login", "please authenticate",
        "to sign in", "to log in", "sign in to continue", "log in to continue",
        "sign in again", "log in again", "sign in required", "log in required", "login required",
        "must sign in", "must log in", "need to sign in", "need to log in", "signed out", "logged out",
        "authentication required", "authentication failed", "failed to authenticate"
    ].map { $0.split(separator: " ").map(String.init) }

    private static let versionPhraseTokens: [[String]] = [
        "unknown flag", "unknown option", "unrecognized", "invalid flag", "unexpected argument"
    ].map { $0.split(separator: " ").map(String.init) }

    /// Lowercased alphanumeric words, so a phrase only matches whole words:
    /// "design input" is not "sign in" and port 4010 is not "401".
    private static func words(in text: String) -> [String] {
        text.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }

    private static func contains(tokens target: [String], in words: [String]) -> Bool {
        guard !target.isEmpty, words.count >= target.count else { return false }
        for start in 0...(words.count - target.count)
        where words[start..<(start + target.count)].elementsEqual(target) {
            return true
        }
        return false
    }

    /// Notes for failures the user can clear. Replaying one would hide the fix.
    private static let userFixableNotes: Set<String> = [
        AntigravityCopy.notSignedIn,
        AntigravityCopy.outdated,
        AntigravityCopy.notInstalled
    ]

    private func fail(_ error: ServiceError, note: String?, at sentAt: Date) throws -> Never {
        statusNote = note
        lastError = error
        if let note, Self.userFixableNotes.contains(note) {
            replay = nil
        } else {
            remember(at: sentAt, metrics: nil, error: error)
        }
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

    /// One supported `--version` answer, valid while the same file stays in place.
    private struct VersionCheck {
        let binaryPath: String
        let modifiedAt: Date
    }

    /// Interval replay. One CLI, one account, one clock.
    private struct Replay {
        let until: Date
        let metrics: UsageMetrics?
        let error: ServiceError?
        let statusNote: String?
    }
}
