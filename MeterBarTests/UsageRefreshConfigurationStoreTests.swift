import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

@MainActor
final class UsageRefreshConfigurationStoreTests: XCTestCase {
    private var tempDirectory: URL!
    private var suiteNames: [String] = []

    override func setUpWithError() throws {
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("UsageRefreshConfigurationStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for suiteName in suiteNames {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        try? FileManager.default.removeItem(at: tempDirectory)
        suiteNames = []
        tempDirectory = nil
    }

    func testStoresPublishOneCompleteNonSecretRefreshConfiguration() throws {
        let visibilityDefaults = try makeDefaults()
        let claudeDefaults = try makeDefaults()
        let codexDefaults = try makeDefaults()
        let grokDefaults = try makeDefaults()

        let visibility = ProviderVisibilityStore(
            userDefaults: visibilityDefaults,
            refreshConfigurationDirectory: tempDirectory
        )
        visibility.set(.xai, isEnabled: false)

        let claude = ClaudeCodeAccountStore(
            userDefaults: claudeDefaults,
            refreshConfigurationDirectory: tempDirectory
        )
        claude.addAccount(name: "Work", configDirectory: "/tmp/claude-work")
        claude.setEnabled(false, for: ClaudeCodeAccount.defaultID)

        let codex = CodexAccountStore(
            userDefaults: codexDefaults,
            refreshConfigurationDirectory: tempDirectory
        )
        codex.addAccount(name: "Personal", homeDirectory: "/tmp/codex-personal")
        codex.setEnabled(false, for: CodexAccount.defaultID)
        let grok = GrokAccountStore(
            userDefaults: grokDefaults,
            refreshConfigurationDirectory: tempDirectory
        )
        grok.addAccount(name: "Build", homeDirectory: "/tmp/grok-build")
        grok.setEnabled(false, for: GrokAccount.defaultID)

        let snapshot = try XCTUnwrap(
            UsageRefreshConfigurationStore.load(directory: tempDirectory)
        )
        XCTAssertTrue(snapshot.hiddenServices.contains(.xai))
        XCTAssertEqual(snapshot.claudeAccounts.count, 2)
        XCTAssertEqual(snapshot.claudeAccounts.first(where: \.isDefault)?.isEnabled, false)
        XCTAssertEqual(snapshot.claudeAccounts.first(where: { !$0.isDefault })?.configDirectory, "/tmp/claude-work")
        XCTAssertEqual(snapshot.codexAccounts.count, 2)
        XCTAssertEqual(snapshot.codexAccounts.first(where: \.isDefault)?.isEnabled, false)
        XCTAssertEqual(snapshot.codexAccounts.first(where: { !$0.isDefault })?.homeDirectory, "/tmp/codex-personal")
        XCTAssertEqual(snapshot.grokAccounts.count, 2)
        XCTAssertEqual(snapshot.grokAccounts.first(where: \.isDefault)?.isEnabled, false)
        XCTAssertEqual(snapshot.grokAccounts.first(where: { !$0.isDefault })?.homeDirectory, "/tmp/grok-build")

        // The CLI projections preserve exact enabled state and account order
        // without reading or writing a process-local preferences domain.
        let projectedVisibility = ProviderVisibilityStore(hiddenServices: snapshot.hiddenServices)
        let projectedClaude = ClaudeCodeAccountStore(accounts: snapshot.claudeAccounts)
        let projectedCodex = CodexAccountStore(accounts: snapshot.codexAccounts)
        let projectedGrok = GrokAccountStore(accounts: snapshot.grokAccounts)
        XCTAssertFalse(projectedVisibility.isEnabled(.xai))
        XCTAssertEqual(projectedClaude.enabledAccounts.map(\.name), ["Work"])
        XCTAssertEqual(projectedCodex.enabledAccounts.map(\.name), ["Personal"])
        XCTAssertEqual(projectedGrok.enabledAccounts.map(\.name), ["Build"])
    }

    func testWriteReportsSuccessAndFailure() throws {
        XCTAssertTrue(
            UsageRefreshConfigurationStore.write(["a"], fileName: "probe.json", directory: tempDirectory)
        )
        XCTAssertFalse(
            UsageRefreshConfigurationStore.write(["a"], fileName: "probe.json", directory: nil),
            "no container means nothing was written"
        )

        let notADirectory = tempDirectory.appendingPathComponent("not-a-directory")
        try Data().write(to: notADirectory)
        XCTAssertFalse(
            UsageRefreshConfigurationStore.write(["a"], fileName: "probe.json", directory: notADirectory),
            "a failed write is reported instead of swallowed"
        )
    }

    func testIdenticalWriteSkipsUnnecessaryFileReplacement() throws {
        XCTAssertTrue(
            UsageRefreshConfigurationStore.write(["a", "b"], fileName: "stable.json", directory: tempDirectory)
        )
        let url = tempDirectory.appendingPathComponent("stable.json")
        let initialInode = try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? UInt64

        XCTAssertTrue(
            UsageRefreshConfigurationStore.write(["a", "b"], fileName: "stable.json", directory: tempDirectory)
        )
        let repeatedInode = try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? UInt64

        XCTAssertNotNil(initialInode)
        XCTAssertEqual(repeatedInode, initialInode, "identical contents should not rewrite the file")

        XCTAssertTrue(
            UsageRefreshConfigurationStore.write(["a", "c"], fileName: "stable.json", directory: tempDirectory)
        )
        let updatedData = try Data(contentsOf: url)
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: updatedData), ["a", "c"])

        // A file with looser permissions must still be replaced at 0600 even
        // when its bytes already match.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        XCTAssertTrue(
            UsageRefreshConfigurationStore.write(["a", "c"], fileName: "stable.json", directory: tempDirectory)
        )
        let repairedMode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(repairedMode?.intValue, Int(SecureFileWriter.privateFile))
    }

    func testLegacyRefreshConfigurationWithoutOptionalProjectionsUsesDefaultProfiles() throws {
        UsageRefreshConfigurationStore.saveVisibility([], directory: tempDirectory)
        UsageRefreshConfigurationStore.saveClaudeAccounts([.defaultAccount], directory: tempDirectory)
        UsageRefreshConfigurationStore.saveCodexAccounts([.defaultAccount], directory: tempDirectory)

        let snapshot = try XCTUnwrap(UsageRefreshConfigurationStore.load(directory: tempDirectory))

        XCTAssertEqual(snapshot.grokAccounts, [.defaultAccount])
        XCTAssertEqual(snapshot.openRouterAccounts, [.defaultAccount])
        XCTAssertEqual(GrokAccountStore(accounts: snapshot.grokAccounts).enabledAccounts, [.defaultAccount])
        XCTAssertEqual(OpenRouterAccountStore(accounts: snapshot.openRouterAccounts).enabledAccounts, [.defaultAccount])
    }

    func testPresentEmptyOptionalProjectionsDoNotUseLegacyDefaults() throws {
        UsageRefreshConfigurationStore.saveVisibility([], directory: tempDirectory)
        UsageRefreshConfigurationStore.saveClaudeAccounts([], directory: tempDirectory)
        UsageRefreshConfigurationStore.saveCodexAccounts([], directory: tempDirectory)
        UsageRefreshConfigurationStore.saveGrokAccounts([], directory: tempDirectory)
        UsageRefreshConfigurationStore.saveOpenRouterAccounts([], directory: tempDirectory)

        let snapshot = try XCTUnwrap(UsageRefreshConfigurationStore.load(directory: tempDirectory))

        XCTAssertTrue(snapshot.grokAccounts.isEmpty)
        XCTAssertTrue(snapshot.openRouterAccounts.isEmpty)
        XCTAssertTrue(GrokAccountStore(accounts: snapshot.grokAccounts).enabledAccounts.isEmpty)
        XCTAssertTrue(OpenRouterAccountStore(accounts: snapshot.openRouterAccounts).enabledAccounts.isEmpty)
    }

    func testLoadFailsClosedWhenAnyProjectionIsMissing() {
        UsageRefreshConfigurationStore.saveVisibility([.xai], directory: tempDirectory)
        UsageRefreshConfigurationStore.saveClaudeAccounts(
            [.defaultAccount],
            directory: tempDirectory
        )

        XCTAssertNil(UsageRefreshConfigurationStore.load(directory: tempDirectory))
    }

    private func makeDefaults() throws -> UserDefaults {
        let suiteName = "UsageRefreshConfigurationStoreTests-\(UUID().uuidString)"
        suiteNames.append(suiteName)
        return try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }
}
