import XCTest
@testable import MeterBar

final class ClaudeCodeReconnectServiceTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("ClaudeCodeReconnectTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let tempDirectory { try? FileManager.default.removeItem(at: tempDirectory) }
        tempDirectory = nil
        try super.tearDownWithError()
    }

    func testDefaultProfileReconnectScriptExportsEffectiveConfigDirectory() {
        let script = ClaudeCodeReconnectService.reconnectScript(
            for: .defaultAccount,
            environment: ["CLAUDE_CONFIG_DIR": "/tmp/.claude-genfeedai"],
            realHomeDirectory: "/Users/tester"
        )

        XCTAssertTrue(script.contains("export CLAUDE_CONFIG_DIR='/tmp/.claude-genfeedai'"))
        XCTAssertTrue(script.contains("claude auth logout || true"))
        XCTAssertTrue(script.contains("claude auth login"))
    }

    func testUnscopedDefaultProfileReconnectScriptPinsHomeConfigDirectory() {
        let script = ClaudeCodeReconnectService.reconnectScript(
            for: .defaultAccount,
            environment: [:],
            realHomeDirectory: "/Users/tester"
        )

        XCTAssertTrue(script.contains("export CLAUDE_CONFIG_DIR='/Users/tester/.claude'"))
    }

    func testCustomProfileReconnectScriptExportsClaudeConfigDirectory() throws {
        let account = try ClaudeCodeAccount(
            id: XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000002")),
            name: "genfeedai",
            configDirectory: "/tmp/.claude-genfeedai"
        )

        let script = ClaudeCodeReconnectService.reconnectScript(for: account)

        XCTAssertTrue(script.contains("PROFILE_NAME='genfeedai'"))
        XCTAssertTrue(script.contains("export CLAUDE_CONFIG_DIR='/tmp/.claude-genfeedai'"))
        XCTAssertTrue(script.contains("claude auth logout || true"))
        XCTAssertTrue(script.contains("claude auth login"))
    }

    func testReconnectScriptShellQuotesEditableValues() throws {
        let account = try ClaudeCodeAccount(
            id: XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000003")),
            name: "owner's profile",
            configDirectory: "/tmp/profile's-dir"
        )

        let script = ClaudeCodeReconnectService.reconnectScript(for: account)

        XCTAssertTrue(script.contains(#"PROFILE_NAME='owner'\''s profile'"#))
        XCTAssertTrue(script.contains(#"export CLAUDE_CONFIG_DIR='/tmp/profile'\''s-dir'"#))
    }

    /// zsh's `status` is a read-only alias of `$?`; assigning it aborts the
    /// script right after the vendor login returns.
    func testReconnectScriptDoesNotAssignZshReadOnlyStatus() {
        let script = ClaudeCodeReconnectService.reconnectScript(
            for: .defaultAccount,
            environment: [:],
            realHomeDirectory: "/Users/tester"
        )

        XCTAssertFalse(script.contains("\nstatus="))
        XCTAssertFalse(script.contains("$status"))
    }

    func testReconnectScriptReportsSuccessAndExitsZeroWhenLoginSucceeds() throws {
        let result = try runReconnectScript(stubExitCode: 0)

        XCTAssertTrue(result.output.contains("Reconnect complete."), result.output)
        XCTAssertEqual(result.status, 0)
    }

    func testReconnectScriptReportsFailureAndPropagatesTheExitCode() throws {
        let result = try runReconnectScript(stubExitCode: 3)

        XCTAssertTrue(result.output.contains("Reconnect failed with exit code 3."), result.output)
        XCTAssertEqual(result.status, 3)
    }

    // MARK: - Add-account sign-in

    /// Adding a folder that is already signed in must not log it out: the
    /// add-account script has no logout step and does not call itself a reconnect.
    func testSignInScriptHasNoLogoutStepAndIsNotCalledAReconnect() {
        let script = ClaudeCodeReconnectService.reconnectScript(
            for: .defaultAccount,
            environment: [:],
            realHomeDirectory: "/Users/tester",
            logsOutFirst: false
        )

        XCTAssertFalse(script.contains("auth logout"), script)
        XCTAssertFalse(script.contains("Logging out"), script)
        XCTAssertFalse(script.contains("Reconnect"), script)
        XCTAssertTrue(script.contains("echo \"Sign in to Claude Code profile: $PROFILE_NAME\""), script)
        XCTAssertTrue(script.contains("claude auth login"), script)
    }

    func testReconnectScriptLogsOutBeforeLoggingInByDefault() throws {
        let script = ClaudeCodeReconnectService.reconnectScript(
            for: .defaultAccount,
            environment: [:],
            realHomeDirectory: "/Users/tester"
        )

        let logout = try XCTUnwrap(script.range(of: "claude auth logout || true"))
        let login = try XCTUnwrap(script.range(of: "claude auth login"))
        XCTAssertLessThan(logout.lowerBound, login.lowerBound)
        XCTAssertTrue(script.contains("echo \"Reconnect Claude Code profile: $PROFILE_NAME\""), script)
    }

    func testExecutedReconnectScriptCallsLogoutThenLogin() throws {
        let result = try runReconnectScript(stubExitCode: 0)

        XCTAssertEqual(result.invocations, ["auth logout", "auth login"])
    }

    func testExecutedSignInScriptNeverCallsLogout() throws {
        let result = try runReconnectScript(stubExitCode: 0, logsOutFirst: false)

        XCTAssertEqual(result.invocations, ["auth login"])
        XCTAssertTrue(result.output.contains("Sign-in complete."), result.output)
        XCTAssertEqual(result.status, 0)
    }

    func testExecutedSignInScriptPropagatesALoginFailure() throws {
        let result = try runReconnectScript(stubExitCode: 3, logsOutFirst: false)

        XCTAssertTrue(result.output.contains("Sign-in failed with exit code 3."), result.output)
        XCTAssertEqual(result.status, 3)
    }

    func testWriteReconnectScriptWithoutLogoutStagesTheSignInScript() throws {
        let url = try ClaudeCodeReconnectService.writeReconnectScript(
            for: .defaultAccount,
            logsOutFirst: false,
            in: tempDirectory
        )

        let contents = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(contents.contains("auth logout"), contents)
        XCTAssertTrue(contents.contains("claude auth login"), contents)
        XCTAssertEqual(try permissions(of: url), 0o700)
    }

    // MARK: - Script file

    /// The script is handed to `open -a Terminal` and executed, so any window
    /// in which it is group- or world-writable is a window in which another
    /// local process can choose what the user's shell runs.
    func testWriteReconnectScriptCreatesAnOwnerOnlyExecutable() throws {
        let url = try ClaudeCodeReconnectService.writeReconnectScript(
            for: .defaultAccount,
            in: tempDirectory
        )

        XCTAssertEqual(try permissions(of: url), 0o700)
        XCTAssertEqual(try permissions(of: tempDirectory), 0o700)
        let contents = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(contents.hasPrefix("#!/bin/zsh"))
    }

    func testWriteReconnectScriptTightensAPreExistingWorldReadableDirectory() throws {
        try FileManager.default.createDirectory(
            at: tempDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )

        _ = try ClaudeCodeReconnectService.writeReconnectScript(for: .defaultAccount, in: tempDirectory)

        XCTAssertEqual(try permissions(of: tempDirectory), 0o700)
    }

    func testWriteReconnectScriptReplacesAStaleScriptForTheSameAccount() throws {
        let first = try ClaudeCodeReconnectService.writeReconnectScript(
            for: .defaultAccount,
            in: tempDirectory
        )
        try Data("stale".utf8).write(to: first)

        let second = try ClaudeCodeReconnectService.writeReconnectScript(
            for: .defaultAccount,
            in: tempDirectory
        )

        XCTAssertEqual(first, second)
        XCTAssertEqual(try permissions(of: second), 0o700)
        XCTAssertTrue(try String(contentsOf: second, encoding: .utf8).hasPrefix("#!/bin/zsh"))
    }

    // MARK: - Purge

    func testWriteReconnectScriptPurgesExpiredScripts() throws {
        let stale = try plantScript(named: "reconnect-stale.command", ageInHours: 26)

        _ = try ClaudeCodeReconnectService.writeReconnectScript(for: .defaultAccount, in: tempDirectory)

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: stale.path),
            "Reconnect scripts must not accumulate in the temporary directory indefinitely"
        )
    }

    func testWriteReconnectScriptKeepsRecentScriptsForOtherAccounts() throws {
        let recent = try plantScript(named: "reconnect-recent.command", ageInHours: 1)

        _ = try ClaudeCodeReconnectService.writeReconnectScript(for: .defaultAccount, in: tempDirectory)

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: recent.path),
            "A script a Terminal window may still be executing must survive the purge"
        )
    }

    func testPurgeReconnectScriptsLeavesUnrelatedFilesAlone() throws {
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        let stale = try plantScript(named: "reconnect-stale.command", ageInHours: 26)
        let bystander = try plantScript(named: "notes.txt", ageInHours: 26)

        ClaudeCodeReconnectService.purgeReconnectScripts(in: tempDirectory)

        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: bystander.path))
    }

    func testPurgeReconnectScriptsToleratesAMissingDirectory() {
        ClaudeCodeReconnectService.purgeReconnectScripts(
            in: tempDirectory.appendingPathComponent("absent", isDirectory: true)
        )
    }

    // MARK: - Helpers

    @discardableResult
    private func plantScript(named name: String, ageInHours: Double) throws -> URL {
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        let url = tempDirectory.appendingPathComponent(name)
        try Data("planted".utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -ageInHours * 3600)],
            ofItemAtPath: url.path
        )
        return url
    }

    /// Runs the generated script under `/bin/zsh` with a stub `claude` first on
    /// PATH. The script only appends to PATH, so the stub wins.
    /// The "Press Return" prompt is not asserted: zsh prints it only on a TTY.
    /// `invocations` is the argument list of every stub call, in order.
    private func runReconnectScript(
        stubExitCode: Int,
        logsOutFirst: Bool = true
    ) throws -> (output: String, status: Int32, invocations: [String]) {
        let fileManager = FileManager.default
        let stubDirectory = tempDirectory.appendingPathComponent("stub-bin", isDirectory: true)
        let homeDirectory = tempDirectory.appendingPathComponent("home", isDirectory: true)
        try fileManager.createDirectory(at: stubDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: homeDirectory, withIntermediateDirectories: true)

        let stub = stubDirectory.appendingPathComponent("claude")
        let log = tempDirectory.appendingPathComponent("invocations.log")
        let stubBody = "#!/bin/sh\necho \"$*\" >> '\(log.path)'\nexit \(stubExitCode)\n"
        try Data(stubBody.utf8).write(to: stub)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)

        let script = ClaudeCodeReconnectService.reconnectScript(
            for: .defaultAccount,
            environment: [:],
            realHomeDirectory: homeDirectory.path,
            logsOutFirst: logsOutFirst
        )
        let scriptURL = tempDirectory.appendingPathComponent("reconnect.sh")
        try Data(script.utf8).write(to: scriptURL)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-f", scriptURL.path]
        process.environment = ["PATH": "\(stubDirectory.path):/usr/bin:/bin"]
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let invocations = (try? String(contentsOf: log, encoding: .utf8))?
            .split(separator: "\n")
            .map(String.init) ?? []
        return (String(decoding: data, as: UTF8.self), process.terminationStatus, invocations)
    }

    private func permissions(of url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.posixPermissions] as? Int)
    }
}
