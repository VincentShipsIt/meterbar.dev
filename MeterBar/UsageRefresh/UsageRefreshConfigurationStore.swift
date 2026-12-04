import Foundation
import MeterBarShared
import os

/// Cross-process provider configuration needed for a safe CLI refresh.
///
/// The bundled CLI cannot rely on an App Group `UserDefaults` suite: without
/// the app entitlement it resolves a separate preferences domain. The app
/// therefore mirrors only non-secret refresh configuration to explicit files
/// beside the shared metrics cache.
nonisolated enum UsageRefreshConfigurationStore {
    struct Snapshot: Equatable, Sendable {
        let hiddenServices: Set<ServiceType>
        let claudeAccounts: [ClaudeCodeAccount]
        let codexAccounts: [CodexAccount]
        let grokAccounts: [GrokAccount]
        let openRouterAccounts: [OpenRouterAccount]

        init(
            hiddenServices: Set<ServiceType>,
            claudeAccounts: [ClaudeCodeAccount],
            codexAccounts: [CodexAccount],
            grokAccounts: [GrokAccount] = [.defaultAccount],
            openRouterAccounts: [OpenRouterAccount] = [.defaultAccount]
        ) {
            self.hiddenServices = hiddenServices
            self.claudeAccounts = claudeAccounts
            self.codexAccounts = codexAccounts
            self.grokAccounts = grokAccounts
            self.openRouterAccounts = openRouterAccounts
        }
    }

    private static let visibilityFileName = "refresh-provider-visibility-v1.json"
    private static let optInFileName = "refresh-opt-in-providers-v1.json"
    private static let claudeAccountsFileName = "refresh-claude-accounts-v1.json"
    private static let codexAccountsFileName = "refresh-codex-accounts-v1.json"
    private static let grokAccountsFileName = "refresh-grok-accounts-v1.json"
    private static let openRouterAccountsFileName = "refresh-openrouter-accounts-v1.json"

    static func saveVisibility(
        _ hiddenServices: Set<ServiceType>,
        directory: URL? = SharedMetricsStore.containerURL
    ) {
        write(hiddenServices.map(\.rawValue).sorted(), fileName: visibilityFileName, directory: directory)
    }

    /// The opt-in providers the user has switched on. A file that predates a
    /// provider can only list it as visible by omission, so the CLI needs this
    /// positive record to tell "enabled" from "the app never heard of it".
    static func saveOptedInServices(
        _ services: Set<ServiceType>,
        directory: URL? = SharedMetricsStore.containerURL
    ) {
        write(services.map(\.rawValue).sorted(), fileName: optInFileName, directory: directory)
    }

    static func saveClaudeAccounts(
        _ accounts: [ClaudeCodeAccount],
        directory: URL? = SharedMetricsStore.containerURL
    ) {
        write(accounts, fileName: claudeAccountsFileName, directory: directory)
    }

    static func saveCodexAccounts(
        _ accounts: [CodexAccount],
        directory: URL? = SharedMetricsStore.containerURL
    ) {
        write(accounts, fileName: codexAccountsFileName, directory: directory)
    }

    static func saveGrokAccounts(
        _ accounts: [GrokAccount],
        directory: URL? = SharedMetricsStore.containerURL
    ) {
        write(accounts, fileName: grokAccountsFileName, directory: directory)
    }

    static func saveOpenRouterAccounts(
        _ accounts: [OpenRouterAccount],
        directory: URL? = SharedMetricsStore.containerURL
    ) {
        write(accounts, fileName: openRouterAccountsFileName, directory: directory)
    }

    /// Fail closed unless the original three projections exist and decode.
    /// Grok's account projection is additive and optional so a CLI bundled with
    /// this version can still refresh after an older app wrote the v1 files.
    static func load(directory: URL? = SharedMetricsStore.containerURL) -> Snapshot? {
        guard let directory,
              let hiddenRaw: [String] = read(fileName: visibilityFileName, directory: directory),
              let claudeAccounts: [ClaudeCodeAccount] = read(
                  fileName: claudeAccountsFileName,
                  directory: directory
              ),
              let codexAccounts: [CodexAccount] = read(
                  fileName: codexAccountsFileName,
                  directory: directory
              ),
              hiddenRaw.allSatisfy({ ServiceType(rawValue: $0) != nil }) else {
            return nil
        }

        return Snapshot(
            hiddenServices: Set(hiddenRaw.compactMap(ServiceType.init(rawValue:))),
            claudeAccounts: claudeAccounts,
            codexAccounts: codexAccounts,
            grokAccounts: read(fileName: grokAccountsFileName, directory: directory)
                ?? [.defaultAccount],
            openRouterAccounts: read(fileName: openRouterAccountsFileName, directory: directory)
                ?? [.defaultAccount]
        )
    }

    /// Just the visibility projection, for a provider's own enablement check.
    /// Lighter and more tolerant than `load`: the account files are not needed,
    /// and a token this build does not know (written by a newer app) is skipped
    /// rather than failing the read. A missing or undecodable file is nil.
    static func loadHiddenServices(directory: URL?) -> Set<ServiceType>? {
        guard let directory,
              let hiddenRaw: [String] = read(fileName: visibilityFileName, directory: directory) else {
            return nil
        }
        return Set(hiddenRaw.compactMap(ServiceType.init(rawValue:)))
    }

    /// Opt-in providers the app has explicitly recorded as enabled. Nil when
    /// the file is missing or unreadable, which includes every app build that
    /// predates the file. Tokens this build does not know are skipped.
    static func loadOptedInServices(directory: URL?) -> Set<ServiceType>? {
        guard let directory,
              let raw: [String] = read(fileName: optInFileName, directory: directory) else {
            return nil
        }
        return Set(raw.compactMap(ServiceType.init(rawValue:)))
    }

    /// Writes one projection file. A failure is logged without paths and
    /// reported to the caller, because a stale projection changes what the CLI
    /// treats as enabled and must not pass silently. Unchanged bytes skip the
    /// temp-file write and atomic rename so launch-time sync stays cheap.
    @discardableResult
    static func write<T: Encodable>(_ value: T, fileName: String, directory: URL?) -> Bool {
        guard let directory else { return false }
        let data: Data
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            data = try encoder.encode(value)
        } catch {
            AppLog.storage.error("Failed to encode \(fileName, privacy: .public)")
            return false
        }
        let targetURL = directory.appendingPathComponent(fileName)
        if let existing = try? Data(contentsOf: targetURL), existing == data,
           let attributes = try? FileManager.default.attributesOfItem(atPath: targetURL.path),
           (attributes[.posixPermissions] as? NSNumber)?.intValue == Int(SecureFileWriter.privateFile) {
            return true
        }
        do {
            try SecureFileWriter.write(data, to: targetURL)
            return true
        } catch {
            let reason = SecureFileWriterError.logDescription(for: error)
            AppLog.storage.error("Failed to write \(fileName, privacy: .public): \(reason, privacy: .public)")
            return false
        }
    }

    private static func read<T: Decodable>(fileName: String, directory: URL) -> T? {
        let url = directory.appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}
