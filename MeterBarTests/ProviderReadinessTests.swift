import XCTest
import MeterBarShared

/// Fixture-driven unit tests for the pure `ProviderReadinessEvaluator` core.
///
/// These exercise the check logic without any filesystem/keychain/SQLite I/O:
/// every input is a fixture (missing auth file, expired token, unreadable DB,
/// healthy). The impure gathering lives in `ProviderReadinessInspector`; this
/// suite is what lets the leveling + redaction logic be trusted.
final class ProviderReadinessTests: XCTestCase {
    // Fixed clock so token-expiry checks are deterministic.
    private let now = Date(timeIntervalSince1970: 1_000_000)

    // A token value that must never appear in user-facing output.
    private let secret = "SECRET-TOKEN-DO-NOT-LEAK-abc123"

    func testOpenRouterRequiresKeyAndSurfacesSanitizedRefreshFailure() {
        let missing = ProviderReadinessEvaluator.openRouter(OpenRouterReadinessInput(hasAPIKey: false))
        XCTAssertEqual(missing.provider, .openRouter)
        XCTAssertEqual(missing.check("auth")?.level, .fail)
        XCTAssertTrue((missing.check("auth")?.recovery ?? "").contains("Settings"))

        let configured = ProviderReadinessEvaluator.openRouter(
            OpenRouterReadinessInput(hasAPIKey: true, refreshError: "API error (HTTP 401)")
        )
        XCTAssertEqual(configured.check("auth")?.level, .pass)
        XCTAssertEqual(configured.check("refresh")?.level, .fail)
        XCTAssertFalse(configured.isHealthy)
    }

    func testKimiCodeReadinessCoversEveryCredentialOutcome() {
        let missing = ProviderReadinessEvaluator.kimiCode(
            KimiCodeReadinessInput(credential: .notFound, hasAPIKey: false)
        )
        XCTAssertEqual(missing.provider, .kimiCode)
        XCTAssertEqual(missing.check("installed")?.level, .fail)
        XCTAssertEqual(missing.check("auth")?.level, .fail)
        XCTAssertEqual(missing.check("data")?.level, .warn)
        XCTAssertTrue((missing.check("auth")?.recovery ?? "").contains("/login"))
        XCTAssertTrue((missing.check("auth")?.recovery ?? "").contains("Settings"))
        XCTAssertFalse(missing.isHealthy)

        let ready = ProviderReadinessEvaluator.kimiCode(
            KimiCodeReadinessInput(credential: .ready, hasAPIKey: false)
        )
        XCTAssertEqual(ready.check("installed")?.level, .pass)
        XCTAssertEqual(ready.check("auth")?.level, .pass)
        XCTAssertEqual(ready.check("data")?.level, .pass)
        XCTAssertTrue(ready.isHealthy)

        let expired = ProviderReadinessEvaluator.kimiCode(
            KimiCodeReadinessInput(credential: .expired, hasAPIKey: false)
        )
        XCTAssertEqual(expired.check("auth")?.level, .fail)
        XCTAssertTrue((expired.check("auth")?.detail ?? "").contains("expired"))
        XCTAssertTrue((expired.check("auth")?.recovery ?? "").contains("/login"))

        let unreadable = ProviderReadinessEvaluator.kimiCode(
            KimiCodeReadinessInput(credential: .unreadable, hasAPIKey: false)
        )
        XCTAssertEqual(unreadable.check("auth")?.level, .fail)
        XCTAssertEqual(unreadable.check("installed")?.level, .pass, "a file exists, so a sign-in source is present")
    }

    func testKimiCodeAPIKeyCoversAnExpiredOrMissingSignIn() {
        for credential in [KimiCodeCredentialProbe.notFound, .expired, .unreadable] {
            let report = ProviderReadinessEvaluator.kimiCode(
                KimiCodeReadinessInput(credential: credential, hasAPIKey: true)
            )
            XCTAssertEqual(report.check("auth")?.level, .pass, "\(credential)")
            XCTAssertEqual(report.check("data")?.level, .pass, "\(credential)")
            XCTAssertEqual(report.check("installed")?.level, .pass, "\(credential)")
        }
    }

    func testKimiCodeRefreshFailureIsSurfacedAndNoSecretIsEverEmitted() throws {
        let report = ProviderReadinessEvaluator.kimiCode(
            KimiCodeReadinessInput(credential: .ready, hasAPIKey: true, refreshError: "HTTP 404")
        )
        XCTAssertEqual(report.check("refresh")?.level, .fail)
        XCTAssertFalse(report.isHealthy)

        let export = try JSONEncoder().encode(ProviderReadinessExport(report))
        let text = String(data: export, encoding: .utf8) ?? ""
        XCTAssertFalse(text.contains(secret))
        XCTAssertFalse(text.contains(".kimi-code"), "no filesystem path in a paste-safe report")
    }

    func testZaiCodingPlanRequiresAKeyAndNamesTheRegionHost() throws {
        let missing = ProviderReadinessEvaluator.zaiCodingPlan(ZaiCodingPlanReadinessInput(hasAPIKey: false))
        XCTAssertEqual(missing.provider, .zaiCodingPlan)
        XCTAssertEqual(missing.check("auth")?.level, .fail)
        XCTAssertEqual(missing.check("data")?.level, .warn)
        XCTAssertTrue((missing.check("auth")?.recovery ?? "").contains("Settings"))

        let mainland = ProviderReadinessEvaluator.zaiCodingPlan(
            ZaiCodingPlanReadinessInput(hasAPIKey: true, region: .mainland)
        )
        XCTAssertEqual(mainland.check("auth")?.level, .pass)
        XCTAssertTrue((mainland.check("data")?.detail ?? "").contains("open.bigmodel.cn"))
        XCTAssertTrue(mainland.isHealthy)

        let failing = ProviderReadinessEvaluator.zaiCodingPlan(
            ZaiCodingPlanReadinessInput(hasAPIKey: true, refreshError: "API error (HTTP 404)")
        )
        XCTAssertEqual(failing.check("refresh")?.level, .fail)
        let text = String(data: try JSONEncoder().encode(ProviderReadinessExport(failing)), encoding: .utf8) ?? ""
        XCTAssertFalse(text.contains(secret))
    }

    func testGitHubCopilotReadinessCoversTheSupportMatrix() throws {
        let unconfigured = ProviderReadinessEvaluator.githubCopilot(
            GitHubCopilotReadinessInput(hasToken: false, hasUsername: false)
        )
        XCTAssertEqual(unconfigured.provider, .githubCopilot)
        XCTAssertEqual(unconfigured.check("auth")?.level, .fail)
        XCTAssertTrue((unconfigured.check("auth")?.detail ?? "").contains("token"))
        XCTAssertTrue((unconfigured.check("auth")?.detail ?? "").contains("GitHub username"))
        XCTAssertEqual(unconfigured.check("data")?.level, .warn)

        let orgMissing = ProviderReadinessEvaluator.githubCopilot(
            GitHubCopilotReadinessInput(hasToken: true, hasUsername: true, scope: .organization, hasOrganization: false)
        )
        XCTAssertEqual(orgMissing.check("auth")?.level, .fail)
        XCTAssertTrue((orgMissing.check("auth")?.detail ?? "").contains("organization"))

        let unchecked = ProviderReadinessEvaluator.githubCopilot(
            GitHubCopilotReadinessInput(hasToken: true, hasUsername: true)
        )
        XCTAssertEqual(unchecked.check("auth")?.level, .pass)
        XCTAssertEqual(unchecked.check("data")?.level, .warn)
        XCTAssertTrue((unchecked.check("data")?.recovery ?? "").contains("meterbar refresh"))

        let quota = ProviderReadinessEvaluator.githubCopilot(
            GitHubCopilotReadinessInput(
                hasToken: true, hasUsername: true, scope: .organization, hasOrganization: true, support: .quota
            )
        )
        XCTAssertEqual(quota.check("data")?.level, .pass)
        XCTAssertTrue(quota.isHealthy)

        for support in [
            GitHubCopilotAccountSupport.usageOnly(.noDocumentedAllowance),
            .usageOnly(.legacyEntitlementUndocumented),
            .unsupported(.missingPermission),
        ] {
            let report = ProviderReadinessEvaluator.githubCopilot(
                GitHubCopilotReadinessInput(hasToken: true, hasUsername: true, support: support)
            )
            XCTAssertEqual(report.check("data")?.level, .warn, support.token)
            XCTAssertEqual(report.check("data")?.detail, support.message)
            XCTAssertTrue((report.check("data")?.recovery ?? "").contains("does not guess"))
        }

        let export = try JSONEncoder().encode(ProviderReadinessExport(quota))
        let text = String(data: export, encoding: .utf8) ?? ""
        XCTAssertFalse(text.contains(secret))
    }

    func testGrokRequiresCLIAndCachedLogin() {
        let missing = ProviderReadinessEvaluator.grok(
            GrokReadinessInput(isCLIInstalled: false, authFileExists: false, authFileReadable: false)
        )
        XCTAssertEqual(missing.provider, .xai)
        XCTAssertEqual(missing.check("installed")?.level, .fail)
        XCTAssertEqual(missing.check("auth")?.level, .fail)
        XCTAssertTrue((missing.check("auth")?.recovery ?? "").contains("grok login"))

        let ready = ProviderReadinessEvaluator.grok(
            GrokReadinessInput(isCLIInstalled: true, authFileExists: true, authFileReadable: true)
        )
        XCTAssertEqual(ready.overall, .pass)
        XCTAssertEqual(ready.check("data")?.level, .pass)
    }

    func testGrokUnreadableCachedLoginIsDistinctFromMissingOne() {
        // Presence is still enough for readiness: weekly quota goes through the
        // CLI. An existing-but-unreadable file must produce its own advice.
        let unreadable = ProviderReadinessEvaluator.grok(
            GrokReadinessInput(isCLIInstalled: true, authFileExists: true, authFileReadable: false)
        )

        XCTAssertEqual(unreadable.check("auth")?.level, .fail)
        XCTAssertTrue((unreadable.check("auth")?.detail ?? "").contains("could not be read"))
        XCTAssertTrue((unreadable.check("auth")?.recovery ?? "").contains("grok login"))
        XCTAssertEqual(unreadable.check("data")?.level, .warn)
    }

    func testGrokAgentStartFailureBlamesTheCLINotTheLogin() {
        let report = grokReport(failure: .agentStartFailed)

        XCTAssertEqual(report.check("installed")?.level, .fail)
        XCTAssertTrue((report.check("installed")?.detail ?? "").contains("could not be started"))
        XCTAssertEqual(report.check("auth")?.level, .pass)
        XCTAssertEqual(report.check("refresh")?.recovery, GrokRefreshFailure.agentStartFailed.recovery)
    }

    func testGrokRejectedLoginFailsAuthWithLoginRecovery() {
        let report = grokReport(failure: .notSignedIn)

        XCTAssertEqual(report.check("installed")?.level, .pass)
        XCTAssertEqual(report.check("auth")?.level, .fail)
        XCTAssertTrue((report.check("auth")?.detail ?? "").contains("rejected"))
        XCTAssertTrue((report.check("auth")?.recovery ?? "").contains("grok login"))
        XCTAssertTrue(report.needsSetup)
    }

    func testGrokUnparseableResponseFailsTheDataCheck() {
        let report = grokReport(failure: .unparseableResponse)

        XCTAssertEqual(report.check("installed")?.level, .pass)
        XCTAssertEqual(report.check("auth")?.level, .pass)
        XCTAssertEqual(report.check("data")?.level, .fail)
        XCTAssertTrue((report.check("data")?.detail ?? "").contains("could not read"))
    }

    func testGrokTimeoutWarnsRatherThanFailingSetup() {
        // A hung agent is a transient transport problem, not a broken install.
        let report = grokReport(failure: .agentTimedOut)

        XCTAssertEqual(report.check("installed")?.level, .pass)
        XCTAssertEqual(report.check("auth")?.level, .pass)
        XCTAssertEqual(report.check("data")?.level, .warn)
        XCTAssertFalse(report.needsSetup)
    }

    func testGrokUnsupportedVersionAsksForAnUpdate() {
        let report = grokReport(failure: .unsupportedVersion)

        XCTAssertEqual(report.check("installed")?.level, .fail)
        // Older and newer builds both lack the request, so neither is blamed.
        let detail = report.check("installed")?.detail ?? ""
        XCTAssertTrue(detail.contains("billing request MeterBar uses"), detail)
        XCTAssertFalse(detail.contains("too old"), detail)
        XCTAssertTrue((report.check("installed")?.recovery ?? "").lowercased().contains("update"))
    }

    func testGrokRefreshHintsAreCarriedFromTheFailureItself() {
        for failure in GrokRefreshFailure.allCases {
            let report = grokReport(failure: failure)

            XCTAssertEqual(report.check("refresh")?.level, .fail, "\(failure)")
            XCTAssertEqual(report.check("refresh")?.recovery, failure.recovery, "\(failure)")
            XCTAssertTrue(
                (report.check("refresh")?.detail ?? "").contains(failure.message),
                "\(failure) lost its sanitized message"
            )
        }
    }

    private func grokReport(failure: GrokRefreshFailure) -> ProviderReadiness {
        ProviderReadinessEvaluator.grok(
            GrokReadinessInput(
                isCLIInstalled: true,
                authFileExists: true,
                authFileReadable: true,
                refreshError: failure.message
            )
        )
    }

    // MARK: - Claude Code

    func testClaudeHealthy() {
        let input = ClaudeReadinessInput(
            isCLIInstalled: true,
            credentialsJSON: claudeCredentials(accessToken: secret, expiresAtUnix: 2_000_000),
            refreshError: nil,
            now: now
        )
        let report = ProviderReadinessEvaluator.claudeCode(input)

        XCTAssertEqual(report.provider, .claudeCode)
        XCTAssertEqual(report.overall, .pass)
        XCTAssertTrue(report.isHealthy)
        XCTAssertEqual(report.check("installed")?.level, .pass)
        XCTAssertEqual(report.check("auth")?.level, .pass)
        XCTAssertEqual(report.check("data")?.level, .pass)
        XCTAssertEqual(report.check("refresh")?.level, .pass)
        assertNoSecretLeak(report)
    }

    func testClaudeNotInstalledFailsWithLoginRecovery() {
        let input = ClaudeReadinessInput(isCLIInstalled: false, credentialsJSON: nil, now: now)
        let report = ProviderReadinessEvaluator.claudeCode(input)

        XCTAssertEqual(report.overall, .fail)
        XCTAssertFalse(report.isHealthy)
        XCTAssertEqual(report.check("installed")?.level, .fail)
        XCTAssertTrue((report.check("installed")?.recovery ?? "").contains("claude login"))
    }

    func testClaudeMissingCredentialsWithCLIInstalledWarnsAuth() {
        // Standard `claude login` flow: the CLI session's credentials are not
        // readable by the app, so "no keychain blob" is inconclusive — warn,
        // never a hard fail (the old fail here false-negatived every CLI-login
        // user whose usage hadn't been fetched yet).
        let input = ClaudeReadinessInput(isCLIInstalled: true, credentialsJSON: nil, now: now)
        let report = ProviderReadinessEvaluator.claudeCode(input)

        XCTAssertEqual(report.check("auth")?.level, .warn)
        XCTAssertTrue((report.check("auth")?.recovery ?? "").contains("claude login"))
        XCTAssertEqual(report.overall, .warn)
    }

    func testClaudeMissingCredentialsWithoutCLIFailsAuth() {
        let input = ClaudeReadinessInput(isCLIInstalled: false, credentialsJSON: nil, now: now)
        let report = ProviderReadinessEvaluator.claudeCode(input)

        XCTAssertEqual(report.check("auth")?.level, .fail)
        XCTAssertTrue((report.check("auth")?.recovery ?? "").contains("claude login"))
        XCTAssertEqual(report.overall, .fail)
    }

    func testClaudeRecentUsageFetchPassesAuthWithoutCredentials() {
        // A recent successful usage fetch runs through the CLI session, so it
        // is direct proof of sign-in even with no readable keychain blob.
        let input = ClaudeReadinessInput(
            isCLIInstalled: true,
            credentialsJSON: nil,
            hasRecentUsageFetch: true,
            now: now
        )
        let report = ProviderReadinessEvaluator.claudeCode(input)

        XCTAssertEqual(report.check("auth")?.level, .pass)
        XCTAssertEqual(report.check("data")?.level, .pass)
        XCTAssertEqual(report.overall, .pass)
        XCTAssertTrue(report.isHealthy)
    }

    func testClaudeRecentUsageFetchOverridesExpiredLegacyCredentials() {
        // The legacy keychain blob can sit expired while the CLI session works
        // fine; live fetch evidence wins over stale credential inspection.
        let input = ClaudeReadinessInput(
            isCLIInstalled: true,
            credentialsJSON: claudeCredentials(accessToken: secret, expiresAtUnix: 500_000), // past
            hasRecentUsageFetch: true,
            now: now
        )
        let report = ProviderReadinessEvaluator.claudeCode(input)

        XCTAssertEqual(report.check("auth")?.level, .pass)
        assertNoSecretLeak(report)
    }

    func testClaudeExpiredTokenFailsAuth() {
        let input = ClaudeReadinessInput(
            isCLIInstalled: true,
            credentialsJSON: claudeCredentials(accessToken: secret, expiresAtUnix: 500_000), // past
            now: now
        )
        let report = ProviderReadinessEvaluator.claudeCode(input)

        XCTAssertEqual(report.check("auth")?.level, .fail)
        XCTAssertTrue((report.check("auth")?.detail.lowercased() ?? "").contains("expired"))
        XCTAssertTrue((report.check("auth")?.recovery ?? "").contains("claude login"))
        assertNoSecretLeak(report)
    }

    func testClaudeMissingAccessTokenFailsAuth() {
        let credentials = """
        {"claudeAiOauth":{"refreshToken":"refresh","expiresAt":2000000,\
        "scopes":["user:inference"],"subscriptionType":"max","rateLimitTier":"default"}}
        """
        let input = ClaudeReadinessInput(
            isCLIInstalled: true,
            credentialsJSON: Data(credentials.utf8),
            now: now
        )
        let report = ProviderReadinessEvaluator.claudeCode(input)

        XCTAssertEqual(report.check("auth")?.level, .fail)
        XCTAssertTrue((report.check("auth")?.detail ?? "").contains("usable access token"))
        XCTAssertTrue((report.check("auth")?.recovery ?? "").contains("claude login"))
        XCTAssertEqual(report.overall, .fail)
    }

    func testClaudeBlankAccessTokenFailsAuth() {
        let input = ClaudeReadinessInput(
            isCLIInstalled: true,
            credentialsJSON: claudeCredentials(accessToken: "   ", expiresAtUnix: 2_000_000),
            now: now
        )
        let report = ProviderReadinessEvaluator.claudeCode(input)

        XCTAssertEqual(report.check("auth")?.level, .fail)
        XCTAssertTrue((report.check("auth")?.detail ?? "").contains("usable access token"))
        XCTAssertEqual(report.overall, .fail)
    }

    // MARK: - Codex CLI

    func testCodexHealthy() {
        let input = CodexReadinessInput(
            isCLIInstalled: true,
            authFileExists: true,
            authFileReadable: true,
            authJSON: codexAuth(accessToken: makeJWT(expiration: 2_000_000)),
            now: now
        )
        let report = ProviderReadinessEvaluator.codexCli(input)

        XCTAssertEqual(report.provider, .codexCli)
        XCTAssertEqual(report.overall, .pass)
        XCTAssertEqual(report.check("auth")?.level, .pass)
        assertNoSecretLeak(report)
    }

    func testCodexMissingAuthFileFailsWithLoginRecovery() {
        let input = CodexReadinessInput(
            isCLIInstalled: true,
            authFileExists: false,
            authFileReadable: false,
            authJSON: nil,
            now: now
        )
        let report = ProviderReadinessEvaluator.codexCli(input)

        XCTAssertEqual(report.check("auth")?.level, .fail)
        XCTAssertTrue((report.check("auth")?.recovery ?? "").contains("codex login"))
        XCTAssertEqual(report.overall, .fail)
    }

    func testCodexUnreadableAuthFileFailsAuth() {
        let input = CodexReadinessInput(
            isCLIInstalled: true,
            authFileExists: true,
            authFileReadable: false,
            authJSON: nil,
            now: now
        )
        let report = ProviderReadinessEvaluator.codexCli(input)

        XCTAssertEqual(report.check("auth")?.level, .fail)
        XCTAssertNotEqual(report.check("data")?.level, .pass)
    }

    func testCodexExpiredTokenFailsAuth() {
        let input = CodexReadinessInput(
            isCLIInstalled: true,
            authFileExists: true,
            authFileReadable: true,
            authJSON: codexAuth(accessToken: makeJWT(expiration: 500_000)), // past
            now: now
        )
        let report = ProviderReadinessEvaluator.codexCli(input)

        XCTAssertEqual(report.check("auth")?.level, .fail)
        XCTAssertTrue((report.check("auth")?.recovery ?? "").contains("codex login"))
    }

    func testCodexApiKeyModeDoesNotAuthorizeSubscriptionQuota() {
        // The quota endpoint uses the ChatGPT/Codex OAuth access token. An API
        // key may authorize platform APIs, but it cannot make this check healthy.
        let json = Data(#"{"OPENAI_API_KEY":"sk-\#(secret)","tokens":null}"#.utf8)
        let input = CodexReadinessInput(
            isCLIInstalled: true,
            authFileExists: true,
            authFileReadable: true,
            authJSON: json,
            now: now
        )
        let report = ProviderReadinessEvaluator.codexCli(input)

        XCTAssertEqual(report.check("auth")?.level, .fail)
        XCTAssertEqual(report.check("data")?.level, .warn)
        XCTAssertTrue((report.check("auth")?.detail ?? "").contains("subscription quota"))
        XCTAssertTrue((report.check("auth")?.recovery ?? "").contains("codex login"))
        assertNoSecretLeak(report)
    }

    func testCodexBinaryMissingIsWarnNotFail() {
        // The app reads CODEX_HOME/auth.json directly, so a missing `codex` binary
        // is a soft warning, not a hard failure, when auth is otherwise present.
        let input = CodexReadinessInput(
            isCLIInstalled: false,
            authFileExists: true,
            authFileReadable: true,
            authJSON: codexAuth(accessToken: makeJWT(expiration: 2_000_000)),
            now: now
        )
        let report = ProviderReadinessEvaluator.codexCli(input)

        XCTAssertEqual(report.check("installed")?.level, .warn)
        XCTAssertEqual(report.check("auth")?.level, .pass)
        XCTAssertNotEqual(report.overall, .fail)
    }

    // MARK: - Cursor

    func testCursorHealthy() {
        let input = CursorReadinessInput(isInstalled: true, database: .tokenPresent, now: now)
        let report = ProviderReadinessEvaluator.cursor(input)

        XCTAssertEqual(report.provider, .xai)
        XCTAssertEqual(report.overall, .pass)
        XCTAssertEqual(report.check("auth")?.level, .pass)
    }

    func testCursorUnreadableDatabaseFails() {
        let input = CursorReadinessInput(isInstalled: true, database: .unreadable, now: now)
        let report = ProviderReadinessEvaluator.cursor(input)

        XCTAssertEqual(report.check("auth")?.level, .fail)
        XCTAssertEqual(report.check("data")?.level, .fail)
        XCTAssertTrue((report.check("auth")?.recovery ?? "").contains("Cursor"))
        XCTAssertEqual(report.overall, .fail)
    }

    func testCursorCredentialFailuresKeepDatabaseReadableAndExplainRecovery() {
        for probe in [
            CursorDatabaseProbe.needsKeychainAccess, .encryptedCredentialUnavailable, .invalidToken, .expiredToken
        ] {
            let report = ProviderReadinessEvaluator.cursor(CursorReadinessInput(
                isInstalled: true, database: probe, now: now
            ))
            XCTAssertEqual(report.check("auth")?.level, .fail)
            XCTAssertEqual(report.check("data")?.level, .pass)
            XCTAssertFalse((report.check("auth")?.detail ?? "").contains("database"))
            XCTAssertNotNil(report.check("auth")?.recovery)
        }
        let unreadable = ProviderReadinessEvaluator.cursor(CursorReadinessInput(
            isInstalled: true, database: .unreadable, now: now
        ))
        XCTAssertFalse((unreadable.check("auth")?.recovery ?? "").contains("locks while running"))
    }

    /// macOS grants Keychain access per program, so the command being refused
    /// does not mean the app is.
    func testCursorKeychainRefusalInTheCommandIsOnlyAWarning() {
        let report = ProviderReadinessEvaluator.cursor(CursorReadinessInput(
            isInstalled: true, database: .needsKeychainAccess, isAppProcess: false, now: now
        ))
        XCTAssertEqual(report.check("auth")?.level, .warn)
        XCTAssertEqual(report.overall, .warn)
    }

    func testCursorAPIRejectionIsARefreshFailureWithReadableCredentials() {
        let report = ProviderReadinessEvaluator.cursor(CursorReadinessInput(
            isInstalled: true, database: .tokenPresent, refreshError: "Not authenticated", now: now
        ))
        XCTAssertEqual(report.check("auth")?.level, .pass)
        XCTAssertEqual(report.check("data")?.level, .pass)
        XCTAssertEqual(report.check("refresh")?.level, .fail)
    }

    func testCursorNotFoundFailsInstalled() {
        let input = CursorReadinessInput(isInstalled: false, database: .notFound, now: now)
        let report = ProviderReadinessEvaluator.cursor(input)

        XCTAssertEqual(report.check("installed")?.level, .fail)
        XCTAssertEqual(report.overall, .fail)
    }

    func testCursorMissingTokenFailsAuthButDataReadable() {
        let input = CursorReadinessInput(isInstalled: true, database: .missingToken, now: now)
        let report = ProviderReadinessEvaluator.cursor(input)

        XCTAssertEqual(report.check("auth")?.level, .fail)
        XCTAssertTrue((report.check("auth")?.recovery ?? "").contains("Cursor"))
        XCTAssertEqual(report.check("data")?.level, .pass)
    }

    // MARK: - Refresh + redaction (shared behavior)

    func testRefreshErrorSurfacesAndOverallDegrades() {
        let input = CursorReadinessInput(
            isInstalled: true,
            database: .tokenPresent,
            refreshError: "API error (HTTP 500)",
            now: now
        )
        let report = ProviderReadinessEvaluator.cursor(input)

        XCTAssertEqual(report.check("refresh")?.level, .fail)
        XCTAssertTrue((report.check("refresh")?.detail ?? "").contains("HTTP 500"))
        XCTAssertEqual(report.overall, .fail)
    }

    func testReportIsCodableForJSONOutput() throws {
        let report = ProviderReadinessEvaluator.cursor(
            CursorReadinessInput(isInstalled: true, database: .tokenPresent, now: now)
        )
        let data = try JSONEncoder().encode(report)
        let decoded = try JSONDecoder().decode(ProviderReadiness.self, from: data)
        XCTAssertEqual(decoded, report)
    }

    func testReadinessIdentityOmitsPathsAndNamesAccountReports() {
        let id = UUID()
        let identity = ReadinessIdentity.account(.xai, id: id, name: "Work")

        XCTAssertTrue(identity.isAccountScoped)
        XCTAssertEqual(identity.displayTitle, "xAI · Work")
        XCTAssertEqual(ReadinessIdentity.provider(.xai).displayTitle, "xAI")
        XCTAssertEqual(ReadinessIdentity.cursorSubscription.displayTitle, "xAI · Cursor")
        XCTAssertFalse(identity.displayTitle.contains("/"))
    }

    func testAccountScopedReportIdIncludesAccountAndProviderStaysStable() {
        let id = UUID()
        let report = ProviderReadiness(
            identity: .account(.codexCli, id: id, name: "Work"),
            checks: [ReadinessCheck(id: "auth", title: "Signed in", level: .pass, detail: "OK")]
        )

        XCTAssertEqual(report.provider, .codexCli)
        XCTAssertEqual(report.id, "\(ServiceType.codexCli.rawValue):\(id.uuidString)")
        XCTAssertEqual(
            ProviderReadiness(
                provider: .xai,
                checks: [ReadinessCheck(id: "auth", title: "Signed in", level: .pass, detail: "OK")]
            ).id,
            ServiceType.xai.rawValue
        )
    }

    func testDoctorExportIncludesAccountIdentityWithoutPaths() throws {
        let id = UUID()
        let report = ProviderReadiness(
            identity: .account(.xai, id: id, name: "Work"),
            checks: [
                ReadinessCheck(
                    id: ReadinessCheckID.auth,
                    title: "Signed in",
                    level: .fail,
                    detail: "Not signed in — no Grok Build cached login found.",
                    recovery: "Run `grok login`."
                ),
            ]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(ProviderReadinessExport(report))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))

        XCTAssertEqual(object["provider"] as? String, ServiceType.xai.rawValue)
        XCTAssertEqual(object["accountId"] as? String, id.uuidString)
        XCTAssertEqual(object["accountName"] as? String, "Work")
        XCTAssertEqual(object["overall"] as? String, "fail")
        XCTAssertEqual(object["healthy"] as? Bool, false)
        XCTAssertFalse(json.contains("/Users"))
        XCTAssertFalse(json.contains("homeDirectory"))
        XCTAssertFalse(json.contains("auth.json"))
        XCTAssertFalse(json.contains("GROK_HOME"))
    }

    func testDoctorExportOmitsAccountIDForProviderWideReports() throws {
        let report = ProviderReadinessEvaluator.cursor(
            CursorReadinessInput(isInstalled: true, database: .tokenPresent, now: now)
        )
        let data = try JSONEncoder().encode(ProviderReadinessExport(report))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(object["provider"] as? String, ServiceType.xai.rawValue)
        XCTAssertNil(object["accountId"])
        // The Cursor sign-in has no account id but names its source.
        XCTAssertEqual(object["accountName"] as? String, "Cursor")
    }

    func testAggregateIdentifiesMixedAccountFailuresWithoutHidingHealthySiblings() {
        let healthy = ProviderReadinessEvaluator.grok(
            GrokReadinessInput(isCLIInstalled: true, authFileExists: true, authFileReadable: true)
        ).withIdentity(.account(.xai, id: UUID(), name: "Healthy"))
        let failing = ProviderReadinessEvaluator.grok(
            GrokReadinessInput(isCLIInstalled: true, authFileExists: false, authFileReadable: false)
        ).withIdentity(.account(.xai, id: UUID(), name: "Missing"))

        let aggregate = ProviderReadiness.aggregate(
            provider: .xai,
            accountReports: [healthy, failing],
            parseHealth: ProviderReadiness.aggregatedParseHealth([
                ReadinessCheck(
                    id: ReadinessCheckID.parseHealth,
                    title: "Usage data",
                    level: .pass,
                    detail: "ok"
                ),
                ReadinessCheck(
                    id: ReadinessCheckID.parseHealth,
                    title: "Usage data",
                    level: .fail,
                    detail: "format"
                ),
            ])
        )

        XCTAssertFalse(aggregate.identity.isAccountScoped)
        XCTAssertEqual(aggregate.check(ReadinessCheckID.auth)?.level, .fail)
        XCTAssertTrue(
            (aggregate.check(ReadinessCheckID.auth)?.detail ?? "").contains("1 of 2"),
            aggregate.check(ReadinessCheckID.auth)?.detail ?? ""
        )
        XCTAssertEqual(healthy.check(ReadinessCheckID.auth)?.level, .pass)
        XCTAssertEqual(failing.check(ReadinessCheckID.auth)?.level, .fail)
        XCTAssertEqual(aggregate.check(ReadinessCheckID.parseHealth)?.level, .warn)
        XCTAssertTrue(
            (aggregate.check(ReadinessCheckID.parseHealth)?.detail ?? "").contains("Some accounts"),
            aggregate.check(ReadinessCheckID.parseHealth)?.detail ?? ""
        )
    }

    func testSetupChecklistPrefersAccountReportsOverTheProviderAggregate() {
        let aggregate = ProviderReadiness(
            provider: .xai,
            checks: [
                ReadinessCheck(id: ReadinessCheckID.auth, title: "Signed in", level: .fail, detail: "1 of 2"),
            ]
        )
        let healthy = ProviderReadiness(
            identity: .account(.xai, id: UUID(), name: "Healthy"),
            checks: [
                ReadinessCheck(id: ReadinessCheckID.auth, title: "Signed in", level: .pass, detail: "OK"),
            ]
        )
        let failing = ProviderReadiness(
            identity: .account(.xai, id: UUID(), name: "Missing"),
            checks: [
                ReadinessCheck(id: ReadinessCheckID.auth, title: "Signed in", level: .fail, detail: "Not signed in"),
            ]
        )

        let setup = ProviderReadiness.setupChecklistReports(from: [aggregate, healthy, failing])

        XCTAssertEqual(setup.map(\.identity.accountName), ["Missing"])
    }

    func testSummaryCountsWarningsSeparatelyFromAttention() {
        let ready = ProviderReadiness(
            provider: .claudeCode,
            checks: [ReadinessCheck(id: "ready", title: "Ready", level: .pass, detail: "Ready.")]
        )
        let warning = ProviderReadiness(
            provider: .codexCli,
            checks: [ReadinessCheck(id: "warning", title: "Warning", level: .warn, detail: "Warning.")]
        )
        let attention = ProviderReadiness(
            provider: .xai,
            checks: [ReadinessCheck(id: "attention", title: "Attention", level: .fail, detail: "Attention.")]
        )

        let summary = ProviderReadinessSummary(reports: [ready, warning, attention])

        XCTAssertEqual(summary.ready, 1)
        XCTAssertEqual(summary.warning, 1)
        XCTAssertEqual(summary.attention, 1)
        XCTAssertEqual(summary.displayText, "1 ready · 1 warning · 1 needs attention")
    }

    // MARK: - needsSetup (drives the "Finish setup" checklist)

    func testNeedsSetupFalseWhenOnlyParseHealthWarns() {
        // A working provider (installed + signed in + usage readable) whose only
        // blemish is a format-health warning must NOT keep the setup checklist
        // pinned open, even though it is not `isHealthy`.
        let report = ProviderReadiness(
            provider: .claudeCode,
            checks: [
                ReadinessCheck(id: ReadinessCheckID.installed, title: "CLI installed", level: .pass, detail: "OK"),
                ReadinessCheck(id: ReadinessCheckID.auth, title: "Signed in", level: .pass, detail: "OK"),
                ReadinessCheck(id: ReadinessCheckID.data, title: "Usage readable", level: .pass, detail: "OK"),
                ReadinessCheck(id: ReadinessCheckID.refresh, title: "Last refresh", level: .pass, detail: "OK"),
                ReadinessCheck(
                    id: ReadinessCheckID.parseHealth,
                    title: "Usage data",
                    level: .warn,
                    detail: "Format drift"
                ),
            ]
        )

        XCTAssertFalse(report.isHealthy)
        XCTAssertFalse(report.needsSetup)
    }

    func testNeedsSetupFalseWhenOnlyRefreshFails() {
        // A transient refresh failure is not a setup problem.
        let report = ProviderReadinessEvaluator.cursor(
            CursorReadinessInput(
                isInstalled: true,
                database: .tokenPresent,
                refreshError: "API error (HTTP 500)",
                now: now
            )
        )

        XCTAssertEqual(report.overall, .fail)
        XCTAssertFalse(report.needsSetup)
    }

    func testNeedsSetupTrueWhenSetupCheckFails() {
        // A genuine setup failure (not signed in) keeps the checklist open.
        let report = ProviderReadinessEvaluator.codexCli(
            CodexReadinessInput(
                isCLIInstalled: true,
                authFileExists: false,
                authFileReadable: false,
                authJSON: nil,
                now: now
            )
        )

        XCTAssertEqual(report.check("auth")?.level, .fail)
        XCTAssertTrue(report.needsSetup)
    }

    // MARK: - Fixtures

    private func assertNoSecretLeak(_ report: ProviderReadiness, file: StaticString = #filePath, line: UInt = #line) {
        for check in report.checks {
            XCTAssertFalse(
                check.detail.contains(secret),
                "secret leaked into detail: \(check.detail)",
                file: file,
                line: line
            )
            XCTAssertFalse(
                (check.recovery ?? "").contains(secret),
                "secret leaked into recovery",
                file: file,
                line: line
            )
        }
    }

    private func claudeCredentials(accessToken: String, expiresAtUnix: Int64) -> Data {
        let json = """
        {"claudeAiOauth":{"accessToken":"\(accessToken)","refreshToken":"refresh","expiresAt":\(expiresAtUnix),\
        "scopes":["user:inference"],"subscriptionType":"max","rateLimitTier":"default"}}
        """
        return Data(json.utf8)
    }

    private func codexAuth(accessToken: String, accountId: String = "acct_test") -> Data {
        let json = """
        {"OPENAI_API_KEY":null,"tokens":{"id_token":"id","access_token":"\(accessToken)",\
        "refresh_token":"refresh","account_id":"\(accountId)"},"last_refresh":"2026-07-03T00:00:00Z"}
        """
        return Data(json.utf8)
    }

    private func makeJWT(expiration: TimeInterval) -> String {
        let payload = #"{"exp":\#(Int(expiration))}"#
        return "header.\(base64URL(payload)).signature"
    }

    private func base64URL(_ value: String) -> String {
        Data(value.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    /// Issue #586: the reporter had installed Grok Build and signed in, and was
    /// still told to install it and sign in. The recovery has to carry the fix
    /// for the case that actually produces this row.
    func testGrokMissingCLIRecoveryNamesTheLinkForAnExistingInstall() {
        let readiness = ProviderReadinessEvaluator.grok(
            GrokReadinessInput(
                isCLIInstalled: false,
                authFileExists: true,
                authFileReadable: true
            )
        )
        let installed = readiness.checks.first { $0.id == ReadinessCheckID.installed }

        XCTAssertEqual(installed?.level, .fail)
        XCTAssertTrue(
            installed?.recovery?.contains("~/.local/bin/grok") == true,
            "A user whose binary is installed elsewhere needs the link, not \"install it\""
        )
        XCTAssertTrue(installed?.detail.contains("usual install directories") == true)
    }

    /// "Install it" is wrong advice for a CLI that is installed and lost its binary.
    func testGrokBrokenLinkIsReportedAsABrokenInstall() {
        let readiness = ProviderReadinessEvaluator.grok(
            GrokReadinessInput(
                isCLIInstalled: false,
                brokenCLILink: "~/.grok/bin/grok",
                authFileExists: true,
                authFileReadable: true
            )
        )
        let installed = readiness.checks.first { $0.id == ReadinessCheckID.installed }

        XCTAssertEqual(installed?.level, .fail)
        XCTAssertEqual(
            installed?.detail,
            "The Grok Build install is broken: ~/.grok/bin/grok points to a file that no longer exists."
        )
        XCTAssertEqual(installed?.recovery, "Reinstall Grok Build.")
    }
}
