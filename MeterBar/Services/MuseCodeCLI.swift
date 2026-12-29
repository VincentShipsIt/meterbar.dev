import Foundation
import MeterBarShared

/// Reads Muse Code quota from Meta's own command, `muse usage --json`.
///
/// The Muse CLI uses its own sign-in, so MeterBar needs no Keychain access when
/// this answers. Without a usable answer the caller asks the account
/// endpoint as before. The output is parsed at once and never stored or logged.
///
/// Meta documents the command but not its JSON. The field names come from the
/// CLI's own schema text (1.5.5, read 2026-12-29); only the no-allowance answer
/// has been seen live.
nonisolated enum MuseCodeCLI {
    /// The first version checked. An older CLI may not know `usage` and could
    /// read it as a prompt, so the version is established first.
    static let minimumVersion = "1.5.5"
    static let versionArguments = ["--version"]
    static let usageArguments = ["usage", "--json"]
    /// Both can run in one refresh, ahead of the endpoint's own timeout, and
    /// `meterbar refresh` gives up after 60s.
    static let versionTimeout: TimeInterval = 5
    static let usageTimeout: TimeInterval = 15
    private static let maxCaptureBytes = 256 * 1_024
    private static let supportedSchemaVersion: Double = 1

    enum Outcome: Equatable, Sendable {
        case answered(MuseCodeUsageReading)
        /// The CLI ran without an answer MeterBar can read.
        case failed
        /// No CLI that can be asked, or one that runs on an API key and so
        /// knows nothing about the subscription.
        case unavailable
    }

    typealias Run = @Sendable (_ binary: String, _ arguments: [String], _ timeout: TimeInterval) async -> Data?

    static func ask(isEnabled: @Sendable () -> Bool) async -> Outcome {
        await ask(
            binary: CLIBinaryLocator.resolve(command: "muse", overrideEnvVar: "MUSE_CLI_PATH"),
            isEnabled: isEnabled,
            run: standardOutput
        )
    }

    static func ask(binary: String?, isEnabled: @Sendable () -> Bool, run: Run) async -> Outcome {
        guard let binary, isEnabled() else { return .unavailable }
        // A slow or failed check says nothing about which version is installed.
        guard let version = await run(binary, versionArguments, versionTimeout) else { return .failed }
        // It may have been switched off while the version was checked.
        guard isSupported(version: version), isEnabled() else { return .unavailable }
        guard let answer = await run(binary, usageArguments, usageTimeout) else { return .failed }
        return parse(answer)
    }

    // MARK: - Version

    /// "Muse Code 1.5.5 (1.5.5-R11585.1)"
    static func isSupported(version output: Data) -> Bool {
        guard let text = String(bytes: output, encoding: .utf8),
              let range = text.range(of: #"^Muse Code \d{1,6}\.\d{1,6}\.\d{1,6}\b"#, options: .regularExpression) else {
            return false
        }
        let installed = text[range].dropFirst("Muse Code ".count)
        return installed.compare(minimumVersion, options: .numeric) != .orderedAscending
    }

    // MARK: - Payload

    /// `{"schemaVersion":1,"allowance":{…}|null,"reason":…,"hint":…}`
    static func parse(_ data: Data) -> Outcome {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              number(root["schemaVersion"]) == supportedSchemaVersion else {
            return .failed
        }
        if let allowance = root["allowance"] as? [String: Any] {
            let session = limit(allowance["window"], period: .session)
            let weekly = limit(allowance["weekly"], period: .weekly)
            guard session != nil || weekly != nil else { return .failed }
            return .answered(.quota(plan: plan(allowance["tier"]), session: session, weekly: weekly))
        }
        guard root["allowance"] is NSNull else { return .failed }
        switch root["reason"] as? String {
        case "no_allowance": return .answered(.inactive(plan: nil))
        case "server_sent_no_usage": return .answered(.idle(plan: nil))
        case "api_key": return .unavailable
        default: return .failed
        }
    }

    /// `usedPercent` may pass 100. `resetsAtMs` is epoch milliseconds. Only the
    /// session window states its length.
    private static func limit(_ value: Any?, period: UsageLimit.PeriodKind) -> UsageLimit? {
        guard let window = value as? [String: Any],
              let percent = number(window["usedPercent"]), percent >= 0 else {
            return nil
        }
        let seconds: TimeInterval? = period == .weekly
            ? MuseCodeUsageParser.weeklyWindowSeconds
            : number(window["windowDurationMins"]).flatMap { $0 > 0 ? $0 * 60 : nil }
        let reset = number(window["resetsAtMs"]).map { $0 / 1_000 }.flatMap {
            $0 > 0 && $0 <= MuseCodeUsageParser.maximumResetSeconds ? Date(timeIntervalSince1970: $0) : nil
        }
        return UsageLimit(used: percent, total: 100, resetTime: reset, windowSeconds: seconds, periodKind: period)
    }

    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite else {
            return nil
        }
        return number.doubleValue
    }

    private static func plan(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text.count <= 60 else {
            return nil
        }
        return text
    }

    // MARK: - Process

    static func environment(base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var environment = base
        environment["PATH"] = CLIBinaryLocator.augmentedPATH(environment: base)
        environment["NO_COLOR"] = "1"
        environment["TERM"] = "dumb"
        // A background poll must never replace the user's installed CLI.
        environment["MUSE_NO_AUTO_UPDATE"] = "1"
        return environment
    }

    /// Standard output of a clean exit, or `nil`.
    static func standardOutput(binary: String, arguments: [String], timeout: TimeInterval) async -> Data? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = ManagedProcess.run(
                    executable: binary,
                    arguments: arguments,
                    environment: environment(),
                    workingDirectory: ServiceSupport.realHomeDirectory(),
                    timeout: timeout,
                    maxCaptureBytes: maxCaptureBytes
                )
                continuation.resume(returning: result.isSuccess && !result.stdoutTruncated ? result.stdoutCapture : nil)
            }
        }
    }
}

/// Whether the Muse CLI is the working source: set when it answers, cleared when
/// it cannot be asked. Not secret; shared so the settings panel and
/// `meterbar doctor` do not ask for Keychain access the CLI makes unnecessary.
nonisolated enum MuseCodeSharedSetting {
    private static let key = "museCodeCLIAnswers"

    static func loadCLIAnswers(directory: URL? = SharedMetricsStore.containerURL) -> Bool {
        ProviderSharedSettings.value(for: key, directory: directory) == "true"
    }

    static func saveCLIAnswers(_ answers: Bool, directory: URL? = SharedMetricsStore.containerURL) {
        guard answers != loadCLIAnswers(directory: directory) else { return }
        ProviderSharedSettings.set(answers ? "true" : nil, for: key, directory: directory)
    }
}
