import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// Issue #724: a log folder that cannot be read must not lower a total.
///
/// "Could not list everything" is its own signal. It is not "more bytes to
/// read" (`deferredProviders`), because another slice cannot open the folder.
final class CostScanUnreadableLogsTests: XCTestCase {
    private let now = Date()

    // MARK: - Every scanner reports it, and none of them asks for another slice

    func testEveryScannerReportsAnUnreadableFolder() throws {
        for scanner in Scanner.allCases {
            let home = try makeDirectory()
            try write(scanner, file: "visible", in: home)
            let hidden = try write(scanner, file: "locked/hidden", in: home)
            try lock(scanner.lockableFolder(of: hidden))
            let session = makeSession()

            scanner.scan(home: home, session: session)

            assertOnlyListingIsIncomplete(session, scanner)
        }
    }

    func testEveryScannerReportsAFolderWhoseExistenceCannotBeChecked() throws {
        for scanner in Scanner.allCases {
            let home = try makeDirectory()
            try write(scanner, file: "visible", in: home)
            try lock(scanner.logs(in: home).deletingLastPathComponent())
            let session = makeSession()

            scanner.scan(home: home, session: session)

            assertOnlyListingIsIncomplete(session, scanner)
        }
    }

    /// A provider that is not installed is a complete answer.
    func testNoScannerReportsAMissingFolder() throws {
        for scanner in Scanner.allCases {
            let session = makeSession()

            scanner.scan(home: try makeDirectory(), session: session)

            XCTAssertTrue(session.incompletelyListedProviders.isEmpty, "\(scanner)")
            XCTAssertTrue(session.isComplete, "\(scanner)")
        }
    }

    func testEveryScannerRecoversOnceTheFolderIsReadable() throws {
        for scanner in Scanner.allCases {
            let home = try makeDirectory()
            let hidden = try write(scanner, file: "locked/hidden", in: home)
            let folder = scanner.lockableFolder(of: hidden)
            try lock(folder)
            scanner.scan(home: home, session: makeSession())
            try unlock(folder)
            let session = makeSession()

            scanner.scan(home: home, session: session)

            XCTAssertTrue(session.incompletelyListedProviders.isEmpty, "\(scanner)")
        }
    }

    // MARK: - Coverage

    func testATranscriptThatCouldNotBeStampedMeansNotEveryTranscriptWasReached() {
        var coverage = CostScanCorpusCoverage()
        _ = coverage.keep("a")
        coverage.add(CostScanCorpusListing(files: [], unreadableKeys: ["b"], isComplete: true))
        XCTAssertFalse(coverage.reachedEveryTranscript)
    }

    /// Two roots can list one file. Reading it through either is enough.
    func testATranscriptReadThroughAnotherRootWasReached() {
        var coverage = CostScanCorpusCoverage()
        _ = coverage.keep("a")
        coverage.add(CostScanCorpusListing(files: [], unreadableKeys: ["a"], isComplete: true))
        XCTAssertTrue(coverage.reachedEveryTranscript)
    }

    // MARK: - Summary

    func testALockedProviderKeepsItsLastCompleteTotalsWhileOthersUpdate() throws {
        let home = try makeDirectory()
        try write(.muse, file: "visible", in: home, input: 100)
        let hidden = try write(.muse, file: "locked/hidden", in: home, input: 900)
        try write(.antigravity, file: "visible", in: home, input: 10)
        let complete = makeScan(home: home).summary
        XCTAssertEqual(input(.museCode, complete), 1_000)
        let folder = Scanner.muse.lockableFolder(of: hidden)
        try lock(folder)
        try write(.antigravity, file: "later", in: home, input: 5)

        let scan = makeScan(home: home, baseline: complete)

        XCTAssertTrue(scan.isComplete)
        XCTAssertTrue(scan.deferredProviders.isEmpty)
        XCTAssertEqual(input(.museCode, scan.summary), 1_000)
        XCTAssertEqual(dailyInput(.museCode, scan.summary), 1_000)
        XCTAssertEqual(input(.antigravity, scan.summary), 15)
        XCTAssertEqual(
            scan.summary.incompleteListings,
            [CostSummary.IncompleteListing(provider: .museCode, totals: .lastComplete)]
        )
        XCTAssertEqual(scan.summary.pricing?.verificationDates, complete.pricing?.verificationDates)

        // Carried rows stay a valid baseline for the next scan.
        let again = makeScan(home: home, baseline: scan.summary)
        XCTAssertEqual(input(.museCode, again.summary), 1_000)

        try unlock(folder)
        try write(.muse, file: "later", in: home, input: 1)
        let recovered = makeScan(home: home, baseline: again.summary).summary
        XCTAssertEqual(input(.museCode, recovered), 1_001)
        XCTAssertTrue(recovered.incompleteListings.isEmpty)
    }

    func testClaudeKeepsItsLastCompleteTotals() throws {
        let home = try makeDirectory()
        try write(.claude, file: "visible", in: home, input: 100)
        let hidden = try write(.claude, file: "locked/hidden", in: home, input: 900)
        let complete = makeScan(home: home).summary
        try lock(Scanner.claude.lockableFolder(of: hidden))

        XCTAssertEqual(input(.claudeCode, makeScan(home: home).summary), 100, "the undercount being prevented")
        XCTAssertEqual(input(.claudeCode, makeScan(home: home, baseline: complete).summary), 1_000)
    }

    func testWithoutACompleteTotalTheReadablePartIsShownAsPartial() throws {
        let home = try makeDirectory()
        try write(.muse, file: "visible", in: home, input: 100)
        try lock(Scanner.muse.lockableFolder(of: try write(.muse, file: "locked/hidden", in: home, input: 900)))
        let partial = CostSummary.IncompleteListing(provider: .museCode, totals: .partial)

        let first = makeScan(home: home).summary
        XCTAssertEqual(input(.museCode, first), 100)
        XCTAssertEqual(first.incompleteListings, [partial])

        // A short total never becomes the "last complete" one, so new readable
        // usage still shows.
        try write(.muse, file: "later", in: home, input: 5)
        let second = makeScan(home: home, baseline: first).summary
        XCTAssertEqual(input(.museCode, second), 105)
        XCTAssertEqual(second.incompleteListings, [partial])
    }

    func testABaselineThatIsNotACompleteTotalForTheWindowIsNotCarried() throws {
        let home = try makeDirectory()
        try write(.muse, file: "visible", in: home, input: 100)
        try lock(Scanner.muse.lockableFolder(of: try write(.muse, file: "locked/hidden", in: home, input: 900)))

        let baselines = [
            baseline(periodDays: 7),
            baseline().recordingLocalScanCompletion(false),
            baseline(currentFormat: false)
        ]
        for baseline in baselines {
            XCTAssertEqual(input(.museCode, makeScan(home: home, baseline: baseline).summary), 100)
        }
        XCTAssertEqual(input(.museCode, makeScan(home: home, baseline: baseline()).summary), 1_000)
    }

    func testIncompleteListingsSurviveTheCacheAndFiltering() throws {
        let listings = [
            CostSummary.IncompleteListing(provider: .museCode, totals: .lastComplete),
            CostSummary.IncompleteListing(provider: .codexCli, totals: .partial)
        ]
        let summary = baseline().recordingIncompleteListings(listings)

        let decoded = try JSONDecoder().decode(CostSummary.self, from: JSONEncoder().encode(summary))

        XCTAssertEqual(decoded.incompleteListings, listings)
        XCTAssertEqual(decoded.filtered(to: [.museCode]).incompleteListings, [listings[0]])
    }

    func testASummaryCachedBeforeTheFieldExistedDecodes() throws {
        let data = try JSONEncoder().encode(baseline())
        XCTAssertFalse(String(bytes: data, encoding: .utf8)?.contains("incompleteListing") ?? true)
        XCTAssertTrue(try JSONDecoder().decode(CostSummary.self, from: data).incompleteListings.isEmpty)
    }

    // MARK: - When to look again

    func testAnIncompleteListingIsRecheckedOnATimerNotContinuously() {
        let summary = baseline().recordingIncompleteListings([.init(provider: .museCode, totals: .lastComplete)])
        func needsRefresh(minutesAgo: Double, evidence: Bool?) -> Bool {
            summary.needsIncompleteListingRefresh(
                lastScanDate: now.addingTimeInterval(-minutesAgo * 60),
                newTranscriptsSinceLastScan: evidence,
                now: now
            )
        }

        XCTAssertFalse(needsRefresh(minutesAgo: 5, evidence: nil))
        XCTAssertFalse(needsRefresh(minutesAgo: 5, evidence: false))
        XCTAssertTrue(needsRefresh(minutesAgo: 5, evidence: true))
        // A folder unlocked since can hold only old files: "nothing new" does
        // not prove it is still locked.
        XCTAssertTrue(needsRefresh(minutesAgo: 20, evidence: false))
        XCTAssertTrue(summary.needsIncompleteListingRefresh(lastScanDate: nil, now: now))
        XCTAssertFalse(baseline().needsIncompleteListingRefresh(lastScanDate: nil, now: now))
    }

    func testTheProbeCannotVouchForAFolderItCannotCheck() throws {
        let parent = try makeDirectory()
        let root = parent.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try lock(parent)

        XCTAssertNil(CostScanFreshnessProbe.hasNewTranscripts(in: [root], since: now))
    }

    /// A scan in progress publishes partial numbers. The fallback must not
    /// follow it down, or the next scan would carry an undercount.
    @MainActor
    func testTheTrackerFallsBackToCompletedScansOnly() {
        let tracker = CostTracker(demoMode: true)

        tracker.apply(CostSummaryBuilder.CostSummaryScan(summary: baseline()))
        XCTAssertEqual(tracker.lastCompletedSummary?.totalTokens, baseline().totalTokens)

        let partial = CostSummary(costs: [], totalCostUSD: 0, totalTokens: 1, periodDays: 30, dailyUsage: [])
        tracker.apply(CostSummaryBuilder.CostSummaryScan(summary: partial, deferredProviders: [.claude]))
        XCTAssertEqual(tracker.costSummary?.totalTokens, 1)
        XCTAssertEqual(tracker.lastCompletedSummary?.totalTokens, baseline().totalTokens)
    }

    // MARK: - iCloud

    func testICloudPublishesLastCompleteTotalsButNeverAShortOne() {
        let quota = ICloudQuotaSnapshot(provider: .museCode, accountIdentity: "a", capturedAt: now, windows: [])
        func rollups(_ totals: CostSummary.IncompleteListing.Totals) -> [ICloudDailyUsageRollup] {
            ICloudUsageAggregation.localRollups(
                deviceID: UUID(),
                summary: baseline().recordingIncompleteListings([.init(provider: .museCode, totals: totals)]),
                quotaSnapshots: [quota],
                now: now
            )
        }

        XCTAssertEqual(rollups(.lastComplete).map(\.inputTokens), [1_000])
        // Not even the zero-token row a quota snapshot creates: it would replace
        // the fuller row already published for today.
        XCTAssertTrue(rollups(.partial).isEmpty)
    }

    // MARK: - Report

    func testTheReportSaysWhichTotalsAreAffected() {
        func notes(_ listings: [CostSummary.IncompleteListing]) -> [UsageDataNote] {
            UsageReport(
                summary: baseline().recordingIncompleteListings(listings),
                selection: .month,
                now: now,
                calendar: .current
            ).notes.filter { $0.id.hasPrefix("logs-unreadable") }
        }

        XCTAssertTrue(notes([]).isEmpty)
        let shown = notes([
            .init(provider: .museCode, totals: .lastComplete),
            .init(provider: .codexCli, totals: .partial)
        ])
        XCTAssertEqual(shown.map(\.id), ["logs-unreadable-last-complete", "logs-unreadable-partial"])
        XCTAssertTrue(shown.allSatisfy { $0.severity == .warning })
        XCTAssertTrue(shown[0].text.contains(ServiceType.museCode.displayName))
        XCTAssertTrue(shown[1].text.contains(ServiceType.codexCli.displayName))
    }
}

// MARK: - Fixtures

/// One home directory layout per scanner, reached through the entry point the
/// summary builder uses.
private enum Scanner: CaseIterable {
    case claude, codex, grok, antigravity, muse

    var provider: CostScanProvider {
        switch self {
        case .claude: .claude
        case .codex: .codex
        case .grok: .grok
        case .antigravity: .antigravity
        case .muse: .muse
        }
    }

    func logs(in home: URL) -> URL {
        let path = switch self {
        case .claude: "claude/projects"
        case .codex: "codex/sessions"
        case .grok: "grok/sessions"
        case .antigravity: ".gemini/antigravity/brain"
        case .muse: ".local/share/muse/sessions"
        }
        return home.appendingPathComponent(path, isDirectory: true)
    }

    func transcript(_ file: String, in home: URL) -> URL {
        let logs = logs(in: home)
        return switch self {
        case .claude, .codex, .muse: logs.appendingPathComponent("\(file).jsonl")
        case .grok: logs.appendingPathComponent("\(file)/updates.jsonl")
        case .antigravity:
            logs.appendingPathComponent(
                "\(file.replacingOccurrences(of: "/", with: "-"))/.system_generated/logs/transcript.jsonl"
            )
        }
    }

    func lockableFolder(of transcript: URL) -> URL { transcript.deletingLastPathComponent() }

    func scan(home: URL, session: CostScanSession) {
        switch self {
        case .claude:
            _ = ClaudeCostScanner.scanRoots([logs(in: home)], session: session)
        case .codex:
            let codexHome = logs(in: home).deletingLastPathComponent()
            _ = CodexCostScanner.scanRollouts(
                directories: CodexCostScanner.rolloutDirectories(in: codexHome),
                session: session
            )
        case .grok:
            _ = GrokCostScanner.scanRoots([logs(in: home)], session: session)
        case .antigravity:
            _ = AntigravityCostScanner.scan(AntigravityCostScanner.logRoots(home: home), session: session)
        case .muse:
            _ = MuseCostScanner.scanRoots(MuseCostScanner.sessionRoots(home: home), session: session)
        }
    }

    func line(input: Int, id: String, at date: Date) -> String {
        let stamp = ISO8601DateFormatter().string(from: date)
        return switch self {
        case .claude:
            """
            {"timestamp":"\(stamp)","requestId":"\(id)","message":{"id":"\(id)","model":"claude-sonnet-4-5",\
            "usage":{"input_tokens":\(input),"output_tokens":1,"cache_creation_input_tokens":0,\
            "cache_read_input_tokens":0}}}
            """
        case .codex, .grok:
            "{}"
        case .antigravity:
            """
            {"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"\(stamp)",\
            "model":"gemini-4-neon-high","input_tokens":\(input),"cache_read_tokens":0,"output_tokens":1}
            """
        case .muse:
            """
            {"recorded_at":\(Int(date.timeIntervalSince1970 * 1_000_000) + input),"payload":{"event":\
            {"kind":"model_completed","model":"muse-wonder-1.0","usage":{"input_tokens":\(input),\
            "output_tokens":1,"cached_tokens":0,"cache_read_tokens":0,"cache_write_tokens":0,\
            "reasoning_tokens":0}}}}
            """
        }
    }
}

extension CostScanUnreadableLogsTests {
    private func assertOnlyListingIsIncomplete(
        _ session: CostScanSession,
        _ scanner: Scanner,
        line: UInt = #line
    ) {
        XCTAssertEqual(session.incompletelyListedProviders, [scanner.provider], "\(scanner)", line: line)
        XCTAssertTrue(session.deferredProviders.isEmpty, "\(scanner)", line: line)
        XCTAssertTrue(session.isComplete, "\(scanner)", line: line)
    }

    private func makeSession() -> CostScanSession {
        CostScanSession(cutoff: CostWindow.start(days: 30), options: .unlimited)
    }

    private func makeScan(home: URL, baseline: CostSummary? = nil) -> CostSummaryBuilder.CostSummaryScan {
        CostSummaryBuilder.makeScan(
            days: 30,
            enabledProviders: [.claude, .antigravity, .muse],
            claudeAccounts: [],
            grokAccounts: [],
            session: makeSession(),
            claudeProjectRoots: [Scanner.claude.logs(in: home)],
            logHome: home,
            baseline: baseline
        )
    }

    private func input(_ provider: ServiceType, _ summary: CostSummary) -> Int {
        summary.costs.filter { $0.provider == provider }.reduce(0) { $0 + $1.inputTokens }
    }

    private func dailyInput(_ provider: ServiceType, _ summary: CostSummary) -> Int {
        summary.dailyUsage.filter { $0.provider == provider }.reduce(0) { $0 + $1.inputTokens }
    }

    /// 1,000 Muse Code input tokens, all today.
    private func baseline(periodDays: Int = 30, currentFormat: Bool = true) -> CostSummary {
        CostSummary(
            costs: [
                TokenCost(
                    provider: .museCode,
                    inputTokens: 1_000,
                    outputTokens: 0,
                    cacheCreationTokens: 0,
                    cacheReadTokens: 0,
                    estimatedCostUSD: 1,
                    sessionCount: 1,
                    periodStart: now,
                    periodEnd: now
                )
            ],
            totalCostUSD: 1,
            totalTokens: 1_000,
            periodDays: periodDays,
            dailyUsage: [
                DailyTokenUsage(
                    date: Calendar.current.startOfDay(for: now),
                    provider: .museCode,
                    inputTokens: 1_000,
                    outputTokens: 0,
                    cacheCreationTokens: 0,
                    cacheReadTokens: 0,
                    estimatedCostUSD: 1,
                    modelBreakdowns: currentFormat ? [] : nil,
                    projectBreakdowns: [],
                    sessionBreakdowns: []
                )
            ]
        )
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("UnreadableLogs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    @discardableResult
    private func write(_ scanner: Scanner, file: String, in home: URL, input: Int = 1) throws -> URL {
        let url = scanner.transcript(file, in: home)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (scanner.line(input: input, id: file, at: now) + "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// Teardown blocks run last-in first-out, so the folder is readable again
    /// before `makeDirectory` removes the tree.
    private func lock(_ folder: URL) throws {
        try setPermissions(0, folder)
        addTeardownBlock { [weak self] in try? self?.setPermissions(0o755, folder) }
    }

    private func unlock(_ folder: URL) throws { try setPermissions(0o755, folder) }

    private func setPermissions(_ mode: Int, _ folder: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: folder.path)
    }
}
