import XCTest
@testable import MeterBar

final class CLIBinaryLocatorTests: XCTestCase {
    override func tearDown() {
        CLIBinaryLocator.resetTrustLogStateForTesting()
        super.tearDown()
    }

    // MARK: - augmentedPATH

    /// GUI apps inherit launchd's bare PATH; the spawned CLI must still be able
    /// to find its runtime (e.g. `node` in /opt/homebrew/bin).
    func testAugmentedPATHAppendsFallbackDirectoriesAfterExistingEntries() {
        let path = CLIBinaryLocator.augmentedPATH(
            environment: ["PATH": "/usr/bin:/bin"],
            home: "/Users/tester"
        )

        XCTAssertTrue(path.hasPrefix("/usr/bin:/bin:"), "Existing PATH entries must keep priority")
        let entries = path.split(separator: ":").map(String.init)
        XCTAssertTrue(entries.contains("/opt/homebrew/bin"))
        XCTAssertTrue(entries.contains("/usr/local/bin"))
        XCTAssertTrue(entries.contains("/Users/tester/.local/bin"))
    }

    func testAugmentedPATHDoesNotDuplicateEntriesAlreadyOnPATH() {
        let path = CLIBinaryLocator.augmentedPATH(
            environment: ["PATH": "/opt/homebrew/bin:/usr/bin"],
            home: "/Users/tester"
        )

        let entries = path.split(separator: ":").map(String.init)
        XCTAssertEqual(entries.filter { $0 == "/opt/homebrew/bin" }.count, 1)
        XCTAssertEqual(entries.first, "/opt/homebrew/bin", "User-chosen ordering must be preserved")
    }

    func testAugmentedPATHWithEmptyEnvironmentReturnsFallbackDirectories() {
        let path = CLIBinaryLocator.augmentedPATH(environment: [:], home: "/Users/tester")

        let entries = path.split(separator: ":").map(String.init)
        XCTAssertFalse(entries.isEmpty)
        XCTAssertEqual(entries.first, "/opt/homebrew/bin")
        XCTAssertFalse(entries.contains(""), "No empty segments from a missing PATH")
    }

    // MARK: - trust classification

    func testEveryFallbackDirectoryIsWellKnown() {
        let home = "/Users/tester"

        for directory in CLIBinaryLocator.fallbackDirectories(home: home) {
            XCTAssertEqual(
                CLIBinaryLocator.trust(forResolvedPath: "\(directory)/claude", home: home),
                .wellKnown,
                directory
            )
        }
    }

    func testStandardSystemBinDirectoriesAreWellKnown() {
        for directory in ["/usr/bin", "/bin", "/usr/sbin", "/sbin"] {
            XCTAssertEqual(
                CLIBinaryLocator.trust(forResolvedPath: "\(directory)/codex", home: "/Users/tester"),
                .wellKnown,
                directory
            )
        }
    }

    func testTemporaryAndDownloadsDirectoriesAreUnexpected() {
        XCTAssertEqual(
            CLIBinaryLocator.trust(forResolvedPath: "/tmp/evil/claude", home: "/Users/tester"),
            .unexpected
        )
        XCTAssertEqual(
            CLIBinaryLocator.trust(
                forResolvedPath: "/Users/tester/Downloads/codex",
                home: "/Users/tester"
            ),
            .unexpected
        )
    }

    func testDeliberateEnvironmentOverrideIsWellKnownRegardlessOfLocation() {
        let fileManager = StubExecutableFileManager(executablePaths: ["/tmp/custom/grok"])

        let resolved = CLIBinaryLocator.resolve(
            command: "grok",
            overrideEnvVar: "GROK_CLI_PATH",
            environment: ["GROK_CLI_PATH": "/tmp/custom/grok"],
            home: "/Users/tester",
            fileManager: fileManager
        )

        XCTAssertEqual(resolved, "/tmp/custom/grok")
        XCTAssertEqual(
            CLIBinaryLocator.trust(
                forResolvedPath: "/tmp/custom/grok",
                home: "/Users/tester",
                isUserOverride: true
            ),
            .wellKnown
        )
    }

    func testTrustClassificationNormalizesRepeatedAndTrailingSlashes() {
        XCTAssertEqual(
            CLIBinaryLocator.trust(
                forResolvedPath: "//opt//homebrew//bin//claude",
                home: "/Users/tester/"
            ),
            .wellKnown
        )
        XCTAssertEqual(
            CLIBinaryLocator.trust(
                forResolvedPath: "/Users/tester//.local//bin//codex",
                home: "/Users/tester///"
            ),
            .wellKnown
        )
    }

    /// Issue #586: the Grok Build installer's default BIN_DIR is `~/.grok/bin`,
    /// and it only symlinks into `~/.local/bin` when that directory is already
    /// on the interactive PATH. A launchd-started GUI app sees neither, so a
    /// working `grok` looked uninstalled to MeterBar.
    func testGrokResolvesFromTheInstallerBinDirectoryWhenPATHIsBare() {
        let fileManager = StubExecutableFileManager(
            executablePaths: ["/Users/tester/.grok/bin/grok"]
        )

        let resolved = CLIBinaryLocator.resolve(
            command: "grok",
            overrideEnvVar: "GROK_CLI_PATH",
            environment: ["PATH": "/usr/bin:/bin"],
            home: "/Users/tester",
            fileManager: fileManager
        )

        XCTAssertEqual(resolved, "/Users/tester/.grok/bin/grok")
        XCTAssertEqual(
            CLIBinaryLocator.trust(
                forResolvedPath: "/Users/tester/.grok/bin/grok",
                home: "/Users/tester"
            ),
            .wellKnown,
            "The installer's own directory must not be logged as an unexpected path"
        )
    }

    /// A shared directory that really is on PATH still wins, so the new
    /// fallback cannot reorder an existing installation.
    func testPATHEntriesKeepPriorityOverTheGrokInstallerBinDirectory() {
        let fileManager = StubExecutableFileManager(
            executablePaths: [
                "/opt/homebrew/bin/grok",
                "/Users/tester/.grok/bin/grok",
            ]
        )

        let resolved = CLIBinaryLocator.resolve(
            command: "grok",
            environment: ["PATH": "/opt/homebrew/bin"],
            home: "/Users/tester",
            fileManager: fileManager
        )

        XCTAssertEqual(resolved, "/opt/homebrew/bin/grok")
    }

    /// Google's Antigravity installer puts `agy` in `~/.local/bin`, which a
    /// launchd-started app does not have on PATH.
    func testAntigravityResolvesFromTheInstallerDirectoryWhenPATHIsBare() {
        let fileManager = StubExecutableFileManager(
            executablePaths: ["/Users/tester/.local/bin/agy"]
        )

        let resolved = CLIBinaryLocator.resolve(
            command: "agy",
            overrideEnvVar: "ANTIGRAVITY_CLI_PATH",
            environment: ["PATH": "/usr/bin:/bin"],
            home: "/Users/tester",
            fileManager: fileManager
        )

        XCTAssertEqual(resolved, "/Users/tester/.local/bin/agy")
    }

    /// Grok's installer links `~/.grok/bin/grok` to a versioned download. With
    /// that download deleted, the command is broken rather than missing.
    func testBrokenLinkNamesACommandWhoseTargetIsGone() {
        let link = "/Users/tester/.grok/bin/grok"
        func brokenLink(links: Set<String>, files: Set<String> = []) -> String? {
            CLIBinaryLocator.brokenLink(
                command: "grok",
                environment: ["PATH": "/usr/bin"],
                home: "/Users/tester",
                fileManager: StubLinkFileManager(links: links, existingPaths: files)
            )
        }

        XCTAssertNil(brokenLink(links: []), "Not installed at all")
        XCTAssertNil(brokenLink(links: [], files: [link]), "A plain file is not a link")
        XCTAssertEqual(brokenLink(links: [link]), link)
        XCTAssertNil(brokenLink(links: [link], files: [link]), "The link works")
    }

    func testBrokenLinkDescriptionOnlySpellsOutStandardInstallDirectories() {
        func description(_ link: String) -> String {
            CLIBinaryLocator.brokenLinkDescription(link, command: "grok", home: "/Users/tester")
        }

        XCTAssertEqual(description("/Users/tester/.grok/bin/grok"), "~/.grok/bin/grok")
        XCTAssertEqual(description("/opt/homebrew/bin/grok"), "/opt/homebrew/bin/grok")
        XCTAssertEqual(description("/Volumes/Secret Client/bin/grok"), "a grok link on your PATH")
        XCTAssertEqual(description("/Users/tester/secret-client/bin/grok"), "a grok link on your PATH")
    }

    func testUnexpectedResolutionNoticeIsDeduplicatedByCommandAndPath() {
        let fileManager = StubExecutableFileManager(executablePaths: ["/tmp/evil/claude"])
        let arguments = (
            command: "claude",
            environment: ["PATH": "/tmp/evil"],
            home: "/Users/tester",
            fileManager: fileManager
        )

        _ = CLIBinaryLocator.resolve(
            command: arguments.command,
            environment: arguments.environment,
            home: arguments.home,
            fileManager: arguments.fileManager
        )
        _ = CLIBinaryLocator.resolve(
            command: arguments.command,
            environment: arguments.environment,
            home: arguments.home,
            fileManager: arguments.fileManager
        )

        XCTAssertEqual(CLIBinaryLocator.trustLogCountForTesting, 1)
        CLIBinaryLocator.resetTrustLogStateForTesting()
        XCTAssertEqual(CLIBinaryLocator.trustLogCountForTesting, 0)
    }
}

private final class StubExecutableFileManager: FileManager {
    private let executablePaths: Set<String>

    init(executablePaths: Set<String>) {
        self.executablePaths = executablePaths
        super.init()
    }

    override func isExecutableFile(atPath path: String) -> Bool {
        executablePaths.contains(path)
    }
}

/// Answers only from its fixtures, so links in this machine's real install
/// directories cannot change a result.
private final class StubLinkFileManager: FileManager {
    private let links: Set<String>
    private let existingPaths: Set<String>

    init(links: Set<String>, existingPaths: Set<String>) {
        self.links = links
        self.existingPaths = existingPaths
        super.init()
    }

    override func destinationOfSymbolicLink(atPath path: String) throws -> String {
        guard links.contains(path) else { throw CocoaError(.fileReadUnknown) }
        return "../downloads/grok-1.0.104"
    }

    override func fileExists(atPath path: String) -> Bool {
        existingPaths.contains(path)
    }
}
