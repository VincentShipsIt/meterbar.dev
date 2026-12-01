import AppKit
@testable import MeterBar
import MeterBarShared
import SwiftUI
import XCTest

/// The Antigravity CLI install button. MeterBar downloads and runs nothing
/// itself: it stages a script that Terminal runs after the user confirms. Every
/// executed case stubs `curl` on PATH, so no test reaches the network.
@MainActor
final class AntigravityCLIInstallerTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("AntigravityInstallerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDirectory { try? FileManager.default.removeItem(at: tempDirectory) }
        tempDirectory = nil
        try super.tearDownWithError()
    }

    // MARK: - Script text

    func testInstallCommandIsGooglesDocumentedOneOverHTTPS() throws {
        let url = try XCTUnwrap(URL(string: AntigravityCLIInstaller.installerURL))

        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "antigravity.google")
        XCTAssertEqual(
            AntigravityCLIInstaller.installCommand,
            "curl -fsSL https://antigravity.google/cli/install.sh | bash"
        )
    }

    func testScriptSaysWhatItWillDoBeforeItAsksForConfirmation() throws {
        let script = AntigravityCLIInstaller.installScript(realHomeDirectory: "/Users/tester")
        let confirmation = try XCTUnwrap(script.range(of: "if ! read -r"))
        let announcement = String(script[..<confirmation.lowerBound])

        XCTAssertTrue(script.hasPrefix("#!/bin/zsh"), script)
        for phrase in [
            "curl -fsSL https://antigravity.google/cli/install.sh | bash",
            "Source: https://antigravity.google/cli/install.sh",
            "~/.local/bin/agy",
            "without sudo",
            "agy install",
            "adds ~/.local/bin to PATH in your shell profile",
            "may update old agy aliases",
            "Ctrl-C to cancel",
        ] {
            XCTAssertTrue(announcement.contains(phrase), "missing before the prompt: \(phrase)")
        }
    }

    func testScriptNeverInvokesSudo() {
        let script = AntigravityCLIInstaller.installScript(realHomeDirectory: "/Users/tester")
        let commands = script.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }

        XCTAssertFalse(commands.contains { $0.hasPrefix("sudo ") || $0.contains("| sudo") }, script)
    }

    /// zsh's `status` is a read-only alias of `$?`.
    func testScriptDoesNotAssignZshReadOnlyStatus() {
        let script = AntigravityCLIInstaller.installScript(realHomeDirectory: "/Users/tester")

        XCTAssertFalse(script.contains("\nstatus="))
        XCTAssertFalse(script.contains("$status"))
    }

    func testScriptShellQuotesTheHomeDirectory() {
        let script = AntigravityCLIInstaller.installScript(realHomeDirectory: "/Users/o'neil")

        XCTAssertTrue(script.contains(#"export HOME='/Users/o'\''neil'"#), script)
    }

    /// What the installer writes must be what MeterBar looks for.
    func testTheInstallDirectoryIsOneMeterBarSearches() {
        XCTAssertTrue(
            CLIBinaryLocator.fallbackDirectories(home: "/Users/tester").contains("/Users/tester/.local/bin")
        )
    }

    // MARK: - Executed script

    func testConfirmedInstallRunsTheDocumentedCommandAndPrintsTheVersion() throws {
        let result = try runInstallScript(input: "\nn\n")

        XCTAssertEqual(result.curlInvocations, ["-fsSL https://antigravity.google/cli/install.sh"])
        XCTAssertEqual(result.agyInvocations, ["--version"], result.output)
        XCTAssertTrue(result.output.contains("9.9.9-stub"), result.output)
        XCTAssertTrue(result.output.contains("agy is installed."), result.output)
        try assertRefreshHint(in: result.output, follows: "You can sign in later")
        XCTAssertEqual(result.status, 0, result.output)
    }

    func testAcceptingTheOfferStartsAgyForSignIn() throws {
        let result = try runInstallScript(input: "\n\n")

        XCTAssertEqual(result.agyInvocations, ["--version", ""], result.output)
        // The stub prints its version on the sign-in run too.
        try assertRefreshHint(in: result.output, follows: "9.9.9-stub")
        XCTAssertEqual(result.status, 0, result.output)
    }

    func testAnUnansweredOfferDoesNotStartAgy() throws {
        let result = try runInstallScript(input: "\n")

        XCTAssertEqual(result.agyInvocations, ["--version"], result.output)
        try assertRefreshHint(in: result.output, follows: "Start agy now to sign in?")
        XCTAssertEqual(result.status, 0, result.output)
    }

    /// Refreshing before the sign-in step would only report "not signed in".
    private func assertRefreshHint(
        in output: String,
        follows marker: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let hint = "Return to MeterBar and press Refresh now."
        XCTAssertEqual(output.components(separatedBy: hint).count, 2, output, file: file, line: line)
        let step = try XCTUnwrap(output.range(of: marker, options: .backwards), output, file: file, line: line)
        let shown = try XCTUnwrap(output.range(of: hint), output, file: file, line: line)
        XCTAssertLessThanOrEqual(step.upperBound, shown.lowerBound, output, file: file, line: line)
    }

    func testWithoutConfirmationNothingIsDownloaded() throws {
        let result = try runInstallScript(input: "")

        XCTAssertEqual(result.curlInvocations, [])
        XCTAssertTrue(result.output.contains("Nothing was installed."), result.output)
        XCTAssertNotEqual(result.status, 0)
    }

    /// `bash` succeeds on empty input, so without `pipefail` a failed download
    /// would be reported as a successful install.
    func testAFailedDownloadIsReportedAndAgyIsNotStarted() throws {
        let result = try runInstallScript(input: "\n\n", curlExitCode: 22)

        XCTAssertTrue(result.output.contains("Install failed with exit code 22."), result.output)
        XCTAssertEqual(result.agyInvocations, [])
        XCTAssertEqual(result.status, 22)
    }

    func testAFailingInstallerIsReportedAndPropagatesTheExitCode() throws {
        let result = try runInstallScript(input: "\n\n", installer: .fails(exitCode: 3))

        XCTAssertTrue(result.output.contains("Install failed with exit code 3."), result.output)
        XCTAssertEqual(result.agyInvocations, [])
        XCTAssertEqual(result.status, 3)
    }

    func testAnInstallerThatLeavesNoBinaryIsAFailure() throws {
        let result = try runInstallScript(input: "\n\n", installer: .installsNothing)

        XCTAssertTrue(result.output.contains("was not found"), result.output)
        XCTAssertNotEqual(result.status, 0)
    }

    func testABinaryThatCannotReportItsVersionIsAFailure() throws {
        let result = try runInstallScript(input: "\n\n", installer: .installsBrokenBinary)

        XCTAssertEqual(result.agyInvocations, ["--version"], result.output)
        XCTAssertTrue(result.output.contains("'agy --version' failed"), result.output)
        XCTAssertNotEqual(result.status, 0)
    }

    // MARK: - Script file and launch

    func testWriteInstallScriptCreatesAnOwnerOnlyExecutableTerminalScript() throws {
        let directory = tempDirectory.appendingPathComponent("scripts", isDirectory: true)

        let url = try AntigravityCLIInstaller.writeInstallScript(in: directory, realHomeDirectory: "/Users/tester")

        XCTAssertEqual(url.pathExtension, "command")
        XCTAssertEqual(try permissions(of: url), 0o700)
        XCTAssertEqual(try permissions(of: directory), 0o700)
        XCTAssertEqual(
            try String(contentsOf: url, encoding: .utf8),
            AntigravityCLIInstaller.installScript(realHomeDirectory: "/Users/tester")
        )
    }

    func testOpenInstallTerminalHandsTheStagedScriptToTerminal() throws {
        let directory = tempDirectory.appendingPathComponent("scripts", isDirectory: true)
        var opened: [URL] = []

        try AntigravityCLIInstaller.openInstallTerminal(in: directory) { opened.append($0) }

        XCTAssertEqual(opened.count, 1)
        let url = try XCTUnwrap(opened.first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(url.pathExtension, "command")
    }

    func testALaunchFailureIsNotDescribedAsASignIn() {
        let directory = tempDirectory.appendingPathComponent("scripts", isDirectory: true)

        XCTAssertThrowsError(
            try AntigravityCLIInstaller.openInstallTerminal(in: directory) { _ in
                throw ClaudeCodeReconnectError.launchFailed("no Terminal")
            }
        ) { error in
            XCTAssertEqual(error.localizedDescription, "Could not open Terminal to install agy: no Terminal")
        }
    }

    // MARK: - Settings row

    func testTheInstallButtonIsOfferedOnlyWhenAgyIsMissing() {
        let missing = renderedWidth(probe: .notInstalled)

        XCTAssertGreaterThan(missing, renderedWidth(probe: .installed))
        XCTAssertGreaterThan(missing, renderedWidth(probe: .disabled))
        XCTAssertGreaterThan(missing, renderedWidth(probe: nil))
    }

    /// Hosts the whole section, so its connection row is really built. Rendering
    /// only does the file lookup; nothing is launched or installed.
    func testTheSettingsSectionLaysOutWithItsConnectionRow() {
        let host = NSHostingView(rootView: AntigravitySettingsSection(onChange: {}).frame(width: 720))
        host.layoutSubtreeIfNeeded()

        XCTAssertGreaterThan(host.fittingSize.height, 0)
    }

    // MARK: - Helpers

    private enum StubInstaller {
        case installsWorkingBinary
        case installsBrokenBinary
        case installsNothing
        case fails(exitCode: Int)
    }

    private struct ScriptRun {
        let output: String
        let status: Int32
        let curlInvocations: [String]
        let agyInvocations: [String]
    }

    private func runInstallScript(
        input: String,
        installer: StubInstaller = .installsWorkingBinary,
        curlExitCode: Int = 0
    ) throws -> ScriptRun {
        let fileManager = FileManager.default
        let stubDirectory = tempDirectory.appendingPathComponent("stub-bin", isDirectory: true)
        let homeDirectory = tempDirectory.appendingPathComponent("home", isDirectory: true)
        try fileManager.createDirectory(at: stubDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: homeDirectory, withIntermediateDirectories: true)

        let curlLog = tempDirectory.appendingPathComponent("curl.log")
        let agyLog = tempDirectory.appendingPathComponent("agy.log")
        // What the stubbed download "serves": a script that bash then runs.
        let served = tempDirectory.appendingPathComponent("served-install.sh")
        let versionExit = if case .installsBrokenBinary = installer { 1 } else { 0 }
        let installsBinary = """
        mkdir -p "$HOME/.local/bin"
        cat > "$HOME/.local/bin/agy" <<'AGY'
        #!/bin/sh
        echo "$*" >> '\(agyLog.path)'
        echo "9.9.9-stub"
        exit \(versionExit)
        AGY
        chmod 755 "$HOME/.local/bin/agy"

        """
        let servedBody = switch installer {
        case .installsWorkingBinary, .installsBrokenBinary: installsBinary
        case .installsNothing: "true\n"
        case let .fails(exitCode): "exit \(exitCode)\n"
        }
        try Data(servedBody.utf8).write(to: served)

        let curl = stubDirectory.appendingPathComponent("curl")
        let curlBody = """
        #!/bin/sh
        echo "$*" >> '\(curlLog.path)'
        [ \(curlExitCode) -eq 0 ] || exit \(curlExitCode)
        cat '\(served.path)'

        """
        try Data(curlBody.utf8).write(to: curl)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: curl.path)

        let scriptURL = tempDirectory.appendingPathComponent("install.sh")
        try Data(AntigravityCLIInstaller.installScript(realHomeDirectory: homeDirectory.path).utf8)
            .write(to: scriptURL)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-f", scriptURL.path]
        process.environment = ["PATH": "\(stubDirectory.path):/usr/bin:/bin"]
        let stdin = Pipe()
        process.standardInput = stdin
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
        try stdin.fileHandleForWriting.close()
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        func invocations(_ log: URL) -> [String] {
            guard let text = try? String(contentsOf: log, encoding: .utf8) else { return [] }
            return text.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
        }
        return ScriptRun(
            output: String(decoding: data, as: UTF8.self),
            status: process.terminationStatus,
            curlInvocations: invocations(curlLog),
            agyInvocations: invocations(agyLog)
        )
    }

    private func permissions(of url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.posixPermissions] as? Int)
    }

    private func renderedWidth(probe: AntigravityCLIProbe?) -> CGFloat {
        let host = NSHostingView(
            rootView: AntigravityConnectionAccessory(probe: probe, title: "State", onInstall: {}).fixedSize()
        )
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.width
    }
}
