import XCTest
import MeterBarShared
@testable import MeterBar

/// Redaction tests for the inspector's error sanitizer — the layer that keeps
/// `meterbar doctor` / Diagnostics output safe to paste into a public issue.
final class ProviderReadinessInspectorTests: XCTestCase {
    func testGrokReadinessChecksEveryEnabledProfileWithoutReadingTokens() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProviderReadinessInspectorTests-\(UUID().uuidString)", isDirectory: true)
        let healthyHome = root.appendingPathComponent("healthy", isDirectory: true)
        try FileManager.default.createDirectory(at: healthyHome, withIntermediateDirectories: true)
        try Data().write(to: healthyHome.appendingPathComponent("auth.json"))
        defer { try? FileManager.default.removeItem(at: root) }

        let healthy = GrokAccount(id: UUID(), name: "Healthy", homeDirectory: healthyHome.path)
        let missing = GrokAccount(
            id: UUID(),
            name: "Missing",
            homeDirectory: root.appendingPathComponent("missing").path
        )

        let healthyReport = ProviderReadinessInspector.grokReport(
            accounts: [healthy],
            isCLIInstalled: true
        )
        let mixedReport = ProviderReadinessInspector.grokReport(
            accounts: [healthy, missing],
            isCLIInstalled: true
        )

        XCTAssertEqual(healthyReport.check(ReadinessCheckID.auth)?.level, .pass)
        XCTAssertEqual(mixedReport.check(ReadinessCheckID.auth)?.level, .fail)
    }

    func testMixedGrokProfilesIdentifyOnlyTheFailingAccount() throws {
        let fixtures = try grokMixedFixtures()
        defer { fixtures.tearDown() }

        let reports = ProviderReadinessInspector.reports(
            providers: [.xai],
            grokAccounts: [fixtures.healthy, fixtures.missing],
            grokIsCLIInstalled: true,
            parseHealth: [:],
            cachedMetrics: [:],
            cachedAccountMetrics: []
        )
        let byID = Dictionary(uniqueKeysWithValues: reports.compactMap { report -> (UUID, ProviderReadiness)? in
            guard let id = report.identity.accountID else { return nil }
            return (id, report)
        })

        XCTAssertEqual(byID[fixtures.healthy.id]?.check(ReadinessCheckID.installed)?.level, .pass)
        XCTAssertEqual(byID[fixtures.healthy.id]?.check(ReadinessCheckID.auth)?.level, .pass)
        XCTAssertEqual(byID[fixtures.missing.id]?.check(ReadinessCheckID.auth)?.level, .fail)
        XCTAssertNotEqual(byID[fixtures.healthy.id]?.overall, .fail)
        XCTAssertEqual(byID[fixtures.missing.id]?.overall, .fail)
        XCTAssertEqual(
            reports.first { !$0.identity.isAccountScoped }?.check(ReadinessCheckID.auth)?.level,
            .fail
        )
        XCTAssertEqual(byID[fixtures.missing.id]?.identity.accountName, "Missing")
        XCTAssertFalse((byID[fixtures.healthy.id]?.identity.accountName ?? "").contains("/"))
    }

    func testDisabledDefaultAndCustomOnlyGrokConfigurationReportsTheEnabledAccount() throws {
        let fixtures = try grokMixedFixtures()
        defer { fixtures.tearDown() }

        var disabledDefault = GrokAccount.defaultAccount
        disabledDefault.isEnabled = false
        let reports = ProviderReadinessInspector.reports(
            providers: [.xai],
            grokAccounts: [disabledDefault, fixtures.healthy],
            grokIsCLIInstalled: true,
            parseHealth: [:],
            cachedMetrics: [:],
            cachedAccountMetrics: []
        )
        let accountIDs = Set(reports.compactMap(\.identity.accountID))

        XCTAssertFalse(accountIDs.contains(GrokAccount.defaultID))
        XCTAssertTrue(accountIDs.contains(fixtures.healthy.id))
        XCTAssertEqual(
            reports.first { $0.identity.accountID == fixtures.healthy.id }?.check(ReadinessCheckID.auth)?.level,
            .pass
        )
    }

    func testMixedCodexProfilesIdentifyOnlyTheFailingAccount() {
        let healthyID = UUID()
        let failingID = UUID()
        let healthy = CodexAccount(id: healthyID, name: "Healthy", homeDirectory: "/tmp/healthy-codex")
        let failing = CodexAccount(id: failingID, name: "Broken", homeDirectory: "/tmp/broken-codex")
        let token = futureCodexAuthJSON()

        let reports = ProviderReadinessInspector.reports(
            providers: [.codexCli],
            now: Date(timeIntervalSince1970: 1_000_000),
            codexAccounts: [healthy, failing],
            codexAuthProbe: { account in
                if account.id == healthyID {
                    return (true, true, token)
                }
                return (false, false, nil)
            },
            parseHealth: [:],
            cachedMetrics: [:]
        )
        let byID = Dictionary(uniqueKeysWithValues: reports.compactMap { report -> (UUID, ProviderReadiness)? in
            guard let id = report.identity.accountID else { return nil }
            return (id, report)
        })

        XCTAssertEqual(byID[healthyID]?.check(ReadinessCheckID.auth)?.level, .pass)
        XCTAssertEqual(byID[failingID]?.check(ReadinessCheckID.auth)?.level, .fail)
        XCTAssertEqual(byID[healthyID]?.identity.accountName, "Healthy")
        XCTAssertFalse((byID[failingID]?.check(ReadinessCheckID.auth)?.detail ?? "").contains("/tmp/"))
    }

    func testDisabledDefaultClaudeUsesOnlyEnabledCustomAccount() {
        let customID = UUID()
        let custom = ClaudeCodeAccount(
            id: customID,
            name: "Work",
            configDirectory: "/tmp/claude-work",
            isEnabled: true
        )
        var disabledDefault = ClaudeCodeAccount.defaultAccount
        disabledDefault.isEnabled = false
        let now = Date(timeIntervalSince1970: 20_000)
        let recent = UsageMetrics(service: .claudeCode, lastUpdated: now.addingTimeInterval(-60))
        var probed = [UUID]()

        let reports = ProviderReadinessInspector.reports(
            providers: [.claudeCode],
            now: now,
            claudeAccounts: [disabledDefault, custom],
            claudeAccountMetrics: [customID: recent],
            claudeIsCLIInstalled: true,
            claudeCredentialsProbe: { account in
                probed.append(account.id)
                return nil
            },
            parseHealth: [:],
            cachedMetrics: [:]
        )
        let accountIDs = Set(reports.compactMap(\.identity.accountID))

        XCTAssertFalse(accountIDs.contains(ClaudeCodeAccount.defaultID))
        XCTAssertTrue(accountIDs.contains(customID))
        XCTAssertFalse(probed.contains(ClaudeCodeAccount.defaultID))
        XCTAssertEqual(
            reports.first { $0.identity.accountID == customID }?.check(ReadinessCheckID.auth)?.level,
            .pass
        )
    }

    func testClaudeCustomFailureDoesNotPoisonAHealthyDefault() {
        let now = Date(timeIntervalSince1970: 70_000)
        let customID = UUID()
        let custom = ClaudeCodeAccount(id: customID, name: "Work", configDirectory: "/tmp/claude-work")
        let recent = UsageMetrics(service: .claudeCode, lastUpdated: now.addingTimeInterval(-60))

        let reports = ProviderReadinessInspector.reports(
            providers: [.claudeCode],
            refreshErrors: [.claudeCode: .apiError("HTTP 500 <body>")],
            accountRefreshErrors: [
                .claudeCode: [customID: .apiError("HTTP 500 <body>")],
            ],
            now: now,
            claudeAccounts: [.defaultAccount, custom],
            claudeAccountMetrics: [
                ClaudeCodeAccount.defaultID: recent,
            ],
            claudeIsCLIInstalled: true,
            parseHealth: [
                .claudeCode: ProviderParseHealthRecord(
                    provider: .claudeCode,
                    lastSuccess: now.addingTimeInterval(-60),
                    lastAttempt: now,
                    consecutiveFailures: 1,
                    lastFailureWasShapeMismatch: true
                ),
            ],
            cachedMetrics: [.claudeCode: recent],
            cachedAccountMetrics: []
        )
        let byID = Dictionary(uniqueKeysWithValues: reports.compactMap { report -> (UUID, ProviderReadiness)? in
            guard let id = report.identity.accountID else { return nil }
            return (id, report)
        })

        XCTAssertEqual(byID[ClaudeCodeAccount.defaultID]?.check(ReadinessCheckID.installed)?.level, .pass)
        XCTAssertEqual(byID[ClaudeCodeAccount.defaultID]?.check(ReadinessCheckID.refresh)?.level, .pass)
        XCTAssertEqual(byID[ClaudeCodeAccount.defaultID]?.check(ReadinessCheckID.parseHealth)?.level, .pass)
        XCTAssertNotEqual(byID[ClaudeCodeAccount.defaultID]?.overall, .fail)
        XCTAssertEqual(byID[customID]?.check(ReadinessCheckID.refresh)?.level, .fail)
    }

    func testClaudeCustomOnlyReportsTheCustomAccountError() {
        let now = Date(timeIntervalSince1970: 71_000)
        let customID = UUID()
        var disabledDefault = ClaudeCodeAccount.defaultAccount
        disabledDefault.isEnabled = false
        let custom = ClaudeCodeAccount(id: customID, name: "Work", configDirectory: "/tmp/claude-work")
        let recent = UsageMetrics(service: .claudeCode, lastUpdated: now.addingTimeInterval(-60))

        let reports = ProviderReadinessInspector.reports(
            providers: [.claudeCode],
            refreshErrors: [.claudeCode: .notAuthenticated],
            accountRefreshErrors: [
                .claudeCode: [customID: .notAuthenticated],
            ],
            now: now,
            claudeAccounts: [disabledDefault, custom],
            claudeAccountMetrics: [customID: recent],
            claudeIsCLIInstalled: true,
            parseHealth: [:],
            cachedMetrics: [:],
            cachedAccountMetrics: []
        )
        let accountIDs = Set(reports.compactMap(\.identity.accountID))

        XCTAssertFalse(accountIDs.contains(ClaudeCodeAccount.defaultID))
        XCTAssertTrue(accountIDs.contains(customID))
        XCTAssertEqual(
            reports.first { $0.identity.accountID == customID }?.check(ReadinessCheckID.refresh)?.level,
            .fail
        )
    }

    func testParseHealthAggregationStaysHonestWhenOneAccountSucceedsAndOneFails() {
        let now = Date(timeIntervalSince1970: 80_000)
        let healthyID = UUID()
        let failingID = UUID()
        let healthy = GrokAccount(id: healthyID, name: "Healthy", homeDirectory: nil)
        let failing = GrokAccount(id: failingID, name: "Broken", homeDirectory: nil)
        let recent = UsageMetrics(service: .xai, lastUpdated: now.addingTimeInterval(-60))

        let reports = ProviderReadinessInspector.reports(
            providers: [.xai],
            accountRefreshErrors: [
                .xai: [failingID: .parsingError("HTTP 500 <body>")],
            ],
            now: now,
            grokAccounts: [healthy, failing],
            grokIsCLIInstalled: true,
            grokAuthProbe: { _ in (true, true) },
            parseHealth: [
                .xai: .success(provider: .xai, at: now.addingTimeInterval(-60)),
            ],
            cachedMetrics: [.xai: recent],
            cachedAccountMetrics: [
                AccountUsageSnapshot(id: healthyID, name: "Healthy", metrics: recent),
            ]
        )
        let byID = Dictionary(uniqueKeysWithValues: reports.compactMap { report -> (UUID, ProviderReadiness)? in
            guard let id = report.identity.accountID else { return nil }
            return (id, report)
        })
        let aggregate = reports.first { !$0.identity.isAccountScoped }

        XCTAssertEqual(byID[healthyID]?.check(ReadinessCheckID.parseHealth)?.level, .pass)
        XCTAssertEqual(byID[failingID]?.check(ReadinessCheckID.parseHealth)?.level, .fail)
        XCTAssertEqual(aggregate?.check(ReadinessCheckID.parseHealth)?.level, .warn)
        XCTAssertTrue(
            (aggregate?.check(ReadinessCheckID.parseHealth)?.detail ?? "").contains("Some accounts"),
            aggregate?.check(ReadinessCheckID.parseHealth)?.detail ?? ""
        )
    }

    func testDoctorJSONIncludesPerAccountIdentityWithoutPaths() throws {
        let fixtures = try grokMixedFixtures()
        defer { fixtures.tearDown() }

        let reports = ProviderReadinessInspector.reports(
            providers: [.xai],
            grokAccounts: [fixtures.healthy, fixtures.missing],
            grokIsCLIInstalled: true,
            parseHealth: [:],
            cachedMetrics: [:],
            cachedAccountMetrics: []
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(reports.map(ProviderReadinessExport.init))
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])

        XCTAssertTrue(payload.contains { $0["accountName"] as? String == "Missing" })
        XCTAssertTrue(payload.contains { $0["accountId"] as? String == fixtures.missing.id.uuidString })
        XCTAssertFalse(json.contains(fixtures.missing.homeDirectory ?? "___"))
        XCTAssertFalse(json.contains("auth.json"))
        XCTAssertFalse(json.contains("homeDirectory"))
    }

    func testReportsGatherOnlyRequestedProvidersInStableOrder() {
        var gathered: [ServiceType] = []
        let reports = ProviderReadinessInspector.reports(
            providers: [.xai, .codexCli],
            refreshErrors: [:],
            now: Date(timeIntervalSince1970: 1_000),
            claudeReport: { _, _ in
                gathered.append(.claudeCode)
                return [self.report(for: .claudeCode)]
            },
            codexReport: { _, _ in
                gathered.append(.codexCli)
                return [self.report(for: .codexCli)]
            },
            cursorReport: { _, _ in
                gathered.append(.xai)
                return [self.report(for: .xai)]
            },
            grokReport: { _, _ in [] }
        )

        XCTAssertEqual(gathered, [.codexCli, .xai])
        XCTAssertEqual(reports.map(\.provider), [.codexCli, .xai])
    }

    /// xAI is one subscription read through Grok or Cursor. A source the user
    /// never set up is not a problem once the other one is, working or broken.
    func testXAILeavesOutASourceThatWasNeverSetUpWhenTheOtherWasSetUp() {
        func grok(installed: Bool, login: (exists: Bool, readable: Bool)) -> [ProviderReadiness] {
            [ProviderReadinessEvaluator.grok(GrokReadinessInput(
                isCLIInstalled: installed, authFileExists: login.exists, authFileReadable: login.readable
            )).withIdentity(.account(.xai, id: GrokAccount.defaultID, name: "Grok"))]
        }
        func cursor(
            _ probe: CursorDatabaseProbe, refreshError: String? = nil, isAppProcess: Bool = true
        ) -> [ProviderReadiness] {
            [ProviderReadinessEvaluator.cursor(CursorReadinessInput(
                isInstalled: probe != .notFound, database: probe, refreshError: refreshError,
                isAppProcess: isAppProcess
            ))]
        }
        func names(_ grok: [ProviderReadiness], _ cursor: [ProviderReadiness]) -> [String?] {
            ProviderReadinessInspector.leavingOutUnusedXAISource(grok + cursor).map(\.identity.accountName)
        }
        let noGrok = grok(installed: false, login: (false, false))
        let workingGrok = grok(installed: true, login: (true, true))
        let disabledGrok = ProviderReadinessInspector.grokReports(
            refreshError: nil, accountRefreshErrors: [:], now: Date(), accounts: [],
            accountMetrics: [:], isCLIInstalled: false, authProbe: nil
        )
        let brokenLinkGrok = [ProviderReadinessEvaluator.grok(GrokReadinessInput(
            isCLIInstalled: false, brokenCLILink: "~/.grok/bin/grok", authFileExists: false, authFileReadable: false
        )).withIdentity(.account(.xai, id: GrokAccount.defaultID, name: "Grok"))]

        XCTAssertEqual(names(noGrok, cursor(.tokenPresent)), ["Cursor"])
        XCTAssertEqual(names(disabledGrok, cursor(.tokenPresent)), ["Cursor"], "Every Grok profile is off")
        XCTAssertEqual(names(noGrok, cursor(.needsKeychainAccess, isAppProcess: false)), ["Cursor"])
        XCTAssertEqual(names(workingGrok, cursor(.notFound)), ["Grok"])
        XCTAssertEqual(names(workingGrok, cursor(.missingToken)), ["Grok"], "Cursor without a sign-in")

        let unopenedCursor = ProviderReadinessEvaluator.cursor(
            CursorReadinessInput(isInstalled: true, database: .notFound)
        )
        XCTAssertEqual(unopenedCursor.check(ReadinessCheckID.installed)?.level, .pass)
        XCTAssertEqual(names(workingGrok, [unopenedCursor]), ["Grok"], "Cursor installed but never opened")

        // The source in use broke: only its own problem is reported.
        for probe: CursorDatabaseProbe in [.expiredToken, .needsKeychainAccess, .unreadable] {
            XCTAssertEqual(names(noGrok, cursor(probe)), ["Cursor"], "\(probe)")
            XCTAssertEqual(names(disabledGrok, cursor(probe)), ["Cursor"], "\(probe)")
        }
        XCTAssertEqual(names(noGrok, cursor(.tokenPresent, refreshError: "Not authenticated")), ["Cursor"])
        XCTAssertEqual(names(grok(installed: false, login: (true, true)), cursor(.notFound)), ["Grok"])

        // The CLI is installed, but nobody signed in to it.
        let signedOutGrok = grok(installed: true, login: (false, false))
        XCTAssertEqual(names(signedOutGrok, cursor(.tokenPresent)), ["Cursor"])
        XCTAssertEqual(names(signedOutGrok, cursor(.expiredToken)), ["Cursor"])

        // Neither source was set up, so either one can be.
        XCTAssertEqual(names(noGrok, cursor(.notFound)), ["Grok", "Cursor"])
        XCTAssertEqual(names(noGrok, cursor(.missingToken)), ["Grok", "Cursor"])
        XCTAssertEqual(names(signedOutGrok, cursor(.notFound)), ["Grok", "Cursor"])

        // A source that was set up and then broke stays visible.
        for login in [(true, true), (true, false)] {
            XCTAssertEqual(names(grok(installed: false, login: login), cursor(.tokenPresent)), ["Grok", "Cursor"])
        }
        XCTAssertEqual(names(brokenLinkGrok, cursor(.tokenPresent)), ["Grok", "Cursor"])
        XCTAssertEqual(names(workingGrok, cursor(.unreadable)), ["Grok", "Cursor"])
        XCTAssertEqual(
            names(workingGrok, cursor(.missingToken, refreshError: "Not authenticated")), ["Grok", "Cursor"]
        )
    }

    /// Several Grok profiles add a provider-wide row, which must not make a
    /// Grok that nobody signed in to look set up.
    func testSeveralSignedOutGrokProfilesStillCountAsNeverSetUp() {
        func names(_ database: CursorDatabaseProbe, signedInProfiles: Int = 0) -> [String?] {
            let accounts = ["One", "Two"].map { GrokAccount(id: UUID(), name: $0, homeDirectory: "/tmp/\($0)") }
            let signedIn = Set(accounts.prefix(signedInProfiles).map(\.id))
            return ProviderReadinessInspector.reports(
                providers: [.xai],
                now: Date(timeIntervalSince1970: 40_000),
                grokAccounts: accounts,
                grokIsCLIInstalled: true,
                grokAuthProbe: { (signedIn.contains($0.id), signedIn.contains($0.id)) },
                cursorDatabase: database,
                parseHealth: [:],
                cachedMetrics: [:],
                cachedAccountMetrics: []
            ).map(\.identity.accountName)
        }

        XCTAssertEqual(names(.expiredToken), ["Cursor"])
        XCTAssertEqual(names(.missingToken), [nil, "One", "Two", "Cursor"])
        XCTAssertEqual(names(.expiredToken, signedInProfiles: 1), [nil, "One", "Two", "Cursor"])
        XCTAssertEqual(names(.missingToken, signedInProfiles: 1), [nil, "One", "Two"])
    }

    /// A failed Cursor refresh is Cursor's problem, not a reason to install Grok.
    func testRecordedRefreshFailureLeavesOutTheUnusedGrokRow() {
        let now = Date(timeIntervalSince1970: 40_000)
        func names(shapeMismatch: Bool) -> [String?] {
            ProviderReadinessInspector.reports(
                providers: [.xai],
                now: now,
                grokAccounts: [GrokAccount(id: GrokAccount.defaultID, name: "Grok", homeDirectory: nil)],
                grokIsCLIInstalled: false,
                grokAuthProbe: { _ in (false, false) },
                cursorDatabase: .tokenPresent,
                parseHealth: [
                    .xai: ProviderParseHealthRecord(
                        provider: .xai,
                        lastSuccess: now.addingTimeInterval(-60),
                        lastAttempt: now,
                        consecutiveFailures: shapeMismatch ? 1 : 0,
                        lastFailureWasShapeMismatch: shapeMismatch
                    )
                ],
                cachedMetrics: [:],
                cachedAccountMetrics: []
            ).map(\.identity.accountName)
        }

        XCTAssertEqual(names(shapeMismatch: false), ["Cursor"])
        XCTAssertEqual(names(shapeMismatch: true), ["Cursor"])
    }

    func testUnrelatedProvidersAreNotProbedWhenFiltered() {
        var probed: [ServiceType] = []
        _ = ProviderReadinessInspector.reports(
            providers: [.xai],
            refreshErrors: [:],
            now: Date(timeIntervalSince1970: 2_000),
            claudeReport: { _, _ in
                probed.append(.claudeCode)
                return [self.report(for: .claudeCode)]
            },
            codexReport: { _, _ in
                probed.append(.codexCli)
                return [self.report(for: .codexCli)]
            },
            cursorReport: { _, _ in
                probed.append(.xai)
                return [self.report(for: .xai)]
            },
            openRouterReport: { _, _ in
                probed.append(.openRouter)
                return [self.report(for: .openRouter)]
            },
            grokReport: { _, _ in
                probed.append(.xai)
                return [self.report(for: .xai)]
            }
        )

        // xAI reads two sources (Grok profiles, then the Cursor sign-in); no
        // other provider is probed.
        XCTAssertEqual(probed, [.xai, .xai])
    }

    func testRecentClaudeUsageSkipsCredentialRead() {
        let now = Date(timeIntervalSince1970: 10_000)
        let recent = UsageMetrics(service: .claudeCode, lastUpdated: now.addingTimeInterval(-60))
        var didReadCredentials = false

        _ = ProviderReadinessInspector.claudeReport(
            now: now,
            cachedMetrics: recent,
            credentialsData: {
                didReadCredentials = true
                return nil
            }
        )

        XCTAssertFalse(didReadCredentials)
    }

    func testStaleClaudeUsageFallsBackToCredentialRead() {
        let now = Date(timeIntervalSince1970: 100_000)
        let stale = UsageMetrics(
            service: .claudeCode,
            lastUpdated: now.addingTimeInterval(-ProviderReadinessInspector.recentUsageFetchWindow - 1)
        )
        var didReadCredentials = false

        _ = ProviderReadinessInspector.claudeReport(
            now: now,
            cachedMetrics: stale,
            isOAuthFallbackEnabled: { true },
            credentialsData: {
                didReadCredentials = true
                return nil
            }
        )

        XCTAssertTrue(didReadCredentials)
    }

    func testDisabledClaudeOAuthFallbackSkipsCredentialReadWithoutRecentUsage() {
        var didReadCredentials = false

        _ = ProviderReadinessInspector.claudeReport(
            cachedMetrics: nil,
            isOAuthFallbackEnabled: { false },
            credentialsData: {
                didReadCredentials = true
                return nil
            }
        )

        XCTAssertFalse(didReadCredentials)
    }

    func testDisabledDefaultClaudeProfileUsesEnabledCustomProfileMetrics() {
        let now = Date(timeIntervalSince1970: 20_000)
        let recentCustomMetrics = UsageMetrics(
            service: .claudeCode,
            lastUpdated: now.addingTimeInterval(-60)
        )
        var didReadCredentials = false

        let report = ProviderReadinessInspector.claudeReport(
            now: now,
            cachedMetrics: nil,
            defaultAccountEnabled: false,
            enabledAccountMetrics: [recentCustomMetrics],
            isCLIInstalled: true,
            credentialsData: {
                didReadCredentials = true
                return nil
            }
        )

        XCTAssertFalse(didReadCredentials)
        XCTAssertEqual(report.check(ReadinessCheckID.auth)?.level, .pass)
        XCTAssertFalse(report.needsSetup)
    }

    func testDisabledDefaultClaudeProfileNeverReadsGlobalCredentials() {
        var didReadCredentials = false

        let report = ProviderReadinessInspector.claudeReport(
            cachedMetrics: UsageMetrics(service: .claudeCode),
            defaultAccountEnabled: false,
            enabledAccountMetrics: [],
            isCLIInstalled: true,
            credentialsData: {
                didReadCredentials = true
                return Data(#"{"claudeAiOauth":{"accessToken":"disabled-default"}}"#.utf8)
            }
        )

        XCTAssertFalse(didReadCredentials)
        XCTAssertEqual(report.check(ReadinessCheckID.auth)?.level, .warn)
        XCTAssertFalse(report.needsSetup)
    }

    func testEnabledDefaultClaudeProfileFallsBackToRecentSharedMetrics() {
        let now = Date(timeIntervalSince1970: 30_000)
        let recentCachedMetrics = UsageMetrics(
            service: .claudeCode,
            lastUpdated: now.addingTimeInterval(-60)
        )
        var didReadCredentials = false

        let report = ProviderReadinessInspector.claudeReport(
            now: now,
            cachedMetrics: recentCachedMetrics,
            defaultAccountEnabled: true,
            enabledAccountMetrics: [],
            isCLIInstalled: true,
            credentialsData: {
                didReadCredentials = true
                return nil
            }
        )

        XCTAssertFalse(didReadCredentials)
        XCTAssertEqual(report.check(ReadinessCheckID.auth)?.level, .pass)
        XCTAssertFalse(report.needsSetup)
    }

    func testDisabledDefaultClaudeProfileIgnoresStaleCustomMetricsWithoutCredentialRead() {
        let now = Date(timeIntervalSince1970: 40_000)
        let staleCustomMetrics = UsageMetrics(
            service: .claudeCode,
            lastUpdated: now.addingTimeInterval(-ProviderReadinessInspector.recentUsageFetchWindow - 1)
        )
        var didReadCredentials = false

        let report = ProviderReadinessInspector.claudeReport(
            now: now,
            cachedMetrics: nil,
            defaultAccountEnabled: false,
            enabledAccountMetrics: [staleCustomMetrics],
            isCLIInstalled: true,
            credentialsData: {
                didReadCredentials = true
                return nil
            }
        )

        XCTAssertFalse(didReadCredentials)
        XCTAssertEqual(report.check(ReadinessCheckID.auth)?.level, .warn)
        XCTAssertFalse(report.needsSetup)
    }

    func testReportsForwardEnabledCustomClaudeMetrics() {
        let now = Date(timeIntervalSince1970: 50_000)
        let recentCustomMetrics = UsageMetrics(
            service: .claudeCode,
            lastUpdated: now.addingTimeInterval(-60)
        )

        var disabledDefault = ClaudeCodeAccount.defaultAccount
        disabledDefault.isEnabled = false
        let custom = ClaudeCodeAccount(
            id: UUID(),
            name: "Work",
            configDirectory: "/tmp/claude-work"
        )
        let reports = ProviderReadinessInspector.reports(
            providers: [.claudeCode],
            now: now,
            claudeAccounts: [disabledDefault, custom],
            claudeAccountMetrics: [custom.id: recentCustomMetrics],
            claudeDefaultAccountEnabled: false,
            claudeEnabledAccountMetrics: [recentCustomMetrics],
            claudeIsCLIInstalled: true,
            parseHealth: [:]
        )

        XCTAssertEqual(
            reports.first { $0.identity.accountID == custom.id }?.check(ReadinessCheckID.auth)?.level,
            .pass
        )
    }

    func testApiErrorDropsResponseBodyKeepsStatusCode() {
        let raw = ServiceError.apiError("HTTP 500: {\"user\":\"vincent@genfeed.ai\",\"token\":\"sk-SECRET\"}")
        let sanitized = ProviderReadinessInspector.sanitize(raw)

        XCTAssertEqual(sanitized, "API error (HTTP 500)")
        XCTAssertFalse(sanitized?.contains("SECRET") ?? false)
        XCTAssertFalse(sanitized?.contains("vincent@genfeed.ai") ?? false)
    }

    func testApiErrorWithoutStatusIsGeneric() {
        let sanitized = ProviderReadinessInspector.sanitize(.apiError("Bearer sk-SECRET leaked here"))

        XCTAssertEqual(sanitized, "API error")
        XCTAssertFalse(sanitized?.contains("SECRET") ?? false)
    }

    func testSafeNetworkMessagesPassThrough() {
        XCTAssertEqual(
            ProviderReadinessInspector.sanitize(.apiError("No internet connection")),
            "No internet connection"
        )
        XCTAssertEqual(ProviderReadinessInspector.sanitize(.apiError("Request timed out")), "Request timed out")
        XCTAssertEqual(
            ProviderReadinessInspector.sanitize(.apiError("Secure connection failed")),
            "Secure connection failed"
        )
    }

    func testKnownCasesMapToStableStrings() {
        XCTAssertEqual(ProviderReadinessInspector.sanitize(.notAuthenticated), "Not authenticated")
        XCTAssertEqual(ProviderReadinessInspector.sanitize(.parsingError(nil)), "Could not parse the provider response")
        XCTAssertNil(ProviderReadinessInspector.sanitize(nil))
    }

    func testParseHealthAddsImmediateFormatMismatchCheckWithStalenessThreshold() {
        let now = Date(timeIntervalSince1970: 40_000)
        let record = ProviderParseHealthRecord(
            provider: .xai,
            lastSuccess: now.addingTimeInterval(-60),
            lastAttempt: now,
            consecutiveFailures: 1,
            lastFailureWasShapeMismatch: true
        )

        let reports = ProviderReadinessInspector.reports(
            providers: [.xai],
            now: now,
            cursorDatabase: .tokenPresent,
            parseHealth: [.xai: record],
            cachedMetrics: [:],
            cachedAccountMetrics: []
        )
        let check = cursorSourceReport(in: reports)?.check(ReadinessCheckID.parseHealth)

        XCTAssertEqual(check?.level, .fail)
        XCTAssertTrue(check?.detail.contains("format") ?? false)
        XCTAssertTrue(check?.detail.contains("2 hours") ?? false)
    }

    func testFreshPayloadSupersedesOlderParseHealthTimestamp() {
        let now = Date(timeIntervalSince1970: 50_000)
        let record = ProviderParseHealthRecord.success(
            provider: .xai,
            at: now.addingTimeInterval(-ProviderParseHealthRecord.staleAfter - 1)
        )
        let metrics = UsageMetrics(
            service: .xai,
            lastUpdated: now.addingTimeInterval(-60)
        )

        let reports = ProviderReadinessInspector.reports(
            providers: [.xai],
            now: now,
            cursorDatabase: .tokenPresent,
            parseHealth: [.xai: record],
            cachedMetrics: [.xai: metrics],
            cachedAccountMetrics: []
        )

        XCTAssertEqual(cursorSourceReport(in: reports)?.check(ReadinessCheckID.parseHealth)?.level, .pass)
    }

    func testPersistedFailureReplacesContradictoryNoErrorRefreshCheck() {
        let now = Date(timeIntervalSince1970: 60_000)
        let metrics = UsageMetrics(
            service: .xai,
            lastUpdated: now.addingTimeInterval(-ProviderParseHealthRecord.staleAfter - 60)
        )
        let record = ProviderParseHealthRecord(
            provider: .xai,
            lastSuccess: metrics.lastUpdated,
            lastAttempt: now.addingTimeInterval(-60),
            consecutiveFailures: 1,
            lastFailureWasShapeMismatch: false
        )

        let reports = ProviderReadinessInspector.reports(
            providers: [.xai],
            now: now,
            cursorDatabase: .tokenPresent,
            parseHealth: [.xai: record],
            cachedMetrics: [.xai: metrics],
            cachedAccountMetrics: []
        )
        let refresh = cursorSourceReport(in: reports)?.check(ReadinessCheckID.refresh)

        XCTAssertEqual(refresh?.level, .warn)
        XCTAssertTrue(refresh?.detail.contains("latest recorded refresh failed") ?? false)
    }

    /// xAI lists the Grok profiles first; the Cursor sign-in is the provider-wide
    /// source these provider-level health records describe.
    private func cursorSourceReport(in reports: [ProviderReadiness]) -> ProviderReadiness? {
        reports.first { $0.identity == .cursorSubscription }
    }

    func testHttpStatusExtraction() {
        XCTAssertEqual(ProviderReadinessInspector.httpStatus(in: "HTTP 404: not found"), 404)
        XCTAssertNil(ProviderReadinessInspector.httpStatus(in: "no status here"))
    }

    func testKimiCodeReportReadsOnlyTheOutcomeAndNeverEmitsCredentialsOrPaths() throws {
        let report = ProviderReadinessInspector.kimiCodeReport(
            refreshError: .apiError("HTTP 401 token=SECRET-DO-NOT-LEAK"),
            credential: { .expired },
            hasAPIKey: { false }
        )

        XCTAssertEqual(report.provider, .kimiCode)
        XCTAssertEqual(report.check("auth")?.level, .fail)
        let export = try JSONEncoder().encode(ProviderReadinessExport(report))
        let text = String(data: export, encoding: .utf8) ?? ""
        XCTAssertFalse(text.contains("SECRET-DO-NOT-LEAK"), "provider text must be sanitized before it is reported")
        XCTAssertFalse(text.contains(".kimi-code"))
    }

    func testZaiCodingPlanReportSanitizesProviderTextAndUsesTheInjectedRegion() throws {
        let report = ProviderReadinessInspector.zaiCodingPlanReport(
            refreshError: .apiError("HTTP 401 key=SECRET-DO-NOT-LEAK"),
            hasAPIKey: { true },
            region: { .mainland }
        )

        XCTAssertEqual(report.provider, .zaiCodingPlan)
        XCTAssertTrue((report.check("data")?.detail ?? "").contains("open.bigmodel.cn"))
        let text = String(data: try JSONEncoder().encode(ProviderReadinessExport(report)), encoding: .utf8) ?? ""
        XCTAssertFalse(text.contains("SECRET-DO-NOT-LEAK"))
    }

    func testGitHubCopilotReportUsesInjectedFactsAndSanitizesProviderText() throws {
        let report = ProviderReadinessInspector.githubCopilotReport(
            refreshError: .apiError("HTTP 403 token=SECRET-DO-NOT-LEAK"),
            hasToken: { true },
            configuration: {
                GitHubCopilotAccountConfig(scope: .organization, username: "octocat", organization: "acme")
            },
            support: { .quota }
        )

        XCTAssertEqual(report.provider, .githubCopilot)
        XCTAssertEqual(report.check("auth")?.level, .pass)
        XCTAssertEqual(report.check("data")?.level, .pass)
        let text = try String(data: JSONEncoder().encode(ProviderReadinessExport(report)), encoding: .utf8) ?? ""
        XCTAssertFalse(text.contains("SECRET-DO-NOT-LEAK"))
        XCTAssertFalse(text.contains("octocat"), "the login is never part of a paste-safe report")
    }

    func testKimiCodeIsProbedThroughItsOwnReportOnly() {
        var probed: [ServiceType] = []
        _ = ProviderReadinessInspector.reports(
            providers: [.kimiCode],
            refreshErrors: [:],
            now: Date(timeIntervalSince1970: 2_000),
            claudeReport: { _, _ in
                probed.append(.claudeCode)
                return []
            },
            codexReport: { _, _ in
                probed.append(.codexCli)
                return []
            },
            cursorReport: { _, _ in
                probed.append(.xai)
                return []
            },
            kimiCodeReport: { _, _ in
                probed.append(.kimiCode)
                return [self.report(for: .kimiCode)]
            }
        )

        XCTAssertEqual(probed, [.kimiCode])
    }

    private func report(for provider: ServiceType) -> ProviderReadiness {
        ProviderReadiness(
            provider: provider,
            checks: [ReadinessCheck(id: "test", title: "Test", level: .pass, detail: "Ready")]
        )
    }

    private func grokMixedFixtures() throws -> (
        healthy: GrokAccount,
        missing: GrokAccount,
        tearDown: () -> Void
    ) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProviderReadinessInspectorTests-\(UUID().uuidString)", isDirectory: true)
        let healthyHome = root.appendingPathComponent("healthy", isDirectory: true)
        try FileManager.default.createDirectory(at: healthyHome, withIntermediateDirectories: true)
        try Data().write(to: healthyHome.appendingPathComponent("auth.json"))
        let healthy = GrokAccount(id: UUID(), name: "Healthy", homeDirectory: healthyHome.path)
        let missing = GrokAccount(
            id: UUID(),
            name: "Missing",
            homeDirectory: root.appendingPathComponent("missing").path
        )
        return (healthy, missing, { try? FileManager.default.removeItem(at: root) })
    }

    private func futureCodexAuthJSON() -> Data {
        let payload = Data(#"{"exp":2000000}"#.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let token = "header.\(payload).signature"
        return Data(
            """
            {"OPENAI_API_KEY":null,"tokens":{"id_token":"id","access_token":"\(token)",\
            "refresh_token":"refresh","account_id":"acct_test"},"last_refresh":"2026-07-03T00:00:00Z"}
            """.utf8
        )
    }
}
