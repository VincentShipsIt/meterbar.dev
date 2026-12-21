import Foundation
import XCTest
@testable import MeterBar
@testable import MeterBarShared

/// Covers the OAuth-primary path for Claude Code usage: the pure response→metrics
/// mapping, the source-selection policy, and the enabled-by-default flag. The
/// network/Keychain fetch itself is exercised by CI/integration, not here.
final class ClaudeCodeOAuthUsageTests: XCTestCase {
    // MARK: - Response → UsageMetrics mapping

    func testMetricsMapsAllWindowsAndExtraUsage() throws {
        let response = try decodeUsage(#"""
        {
          "five_hour": {"utilization": 61.5, "resets_at": "2026-07-02T14:00:00Z"},
          "seven_day": {"utilization": 30.0, "resets_at": "2026-07-08T00:00:00Z"},
          "seven_day_sonnet": {"utilization": 12.0, "resets_at": "2026-07-08T00:00:00Z"},
          "extra_usage": {"is_enabled": true, "monthly_limit": 50.0, "currency": "USD"}
        }
        """#)

        let metrics = ClaudeCodeLocalService.metrics(from: response)

        XCTAssertEqual(metrics.service, .claudeCode)
        let session = try XCTUnwrap(metrics.sessionLimit)
        let weekly = try XCTUnwrap(metrics.weeklyLimit)
        let sonnet = try XCTUnwrap(metrics.codeReviewLimit)
        XCTAssertEqual(session.percentage, 61.5, accuracy: 0.01)
        XCTAssertEqual(session.windowSeconds, 5 * 60 * 60)
        XCTAssertEqual(weekly.percentage, 30.0, accuracy: 0.01)
        XCTAssertEqual(weekly.windowSeconds, 7 * 24 * 60 * 60)
        XCTAssertEqual(sonnet.percentage, 12.0, accuracy: 0.01)
        XCTAssertEqual(metrics.modelLimitLabel, "Sonnet")
        XCTAssertEqual(sonnet.windowSeconds, 7 * 24 * 60 * 60)
        XCTAssertNotNil(session.resetTime)
        XCTAssertEqual(metrics.extraUsage?.state, .on)
    }

    func testMetricsOmitsModelWindowWhenAbsent() throws {
        let response = try decodeUsage(#"""
        {
          "five_hour": {"utilization": 5.0, "resets_at": "2026-07-02T14:00:00Z"},
          "seven_day": {"utilization": 10.0, "resets_at": "2026-07-08T00:00:00Z"}
        }
        """#)

        let metrics = ClaudeCodeLocalService.metrics(from: response)

        XCTAssertNotNil(metrics.sessionLimit)
        XCTAssertNotNil(metrics.weeklyLimit)
        XCTAssertNil(metrics.codeReviewLimit)
        XCTAssertNil(metrics.modelLimitLabel)
    }

    func testMetricsMapsFableWindowWithoutRelabelingItAsSonnet() throws {
        let response = try decodeUsage(#"""
        {
          "five_hour": {"utilization": 16.0, "resets_at": "2026-07-02T14:00:00Z"},
          "seven_day": {"utilization": 71.0, "resets_at": "2026-07-08T00:00:00Z"},
          "seven_day_fable": {"utilization": 100.0, "resets_at": "2026-07-08T00:00:00Z"}
        }
        """#)

        let metrics = ClaudeCodeLocalService.metrics(from: response)

        XCTAssertEqual(metrics.codeReviewLimit?.percentage, 100.0)
        XCTAssertEqual(metrics.modelLimitLabel, "Fable")
        guard case .good = metrics.overallStatus else {
            return XCTFail("A Fable-only exhaustion must not mark Claude unavailable.")
        }
    }

    // MARK: - Lenient decoding (issue #595)

    /// Fractional seconds and non-UTC offsets are what a real Anthropic
    /// timestamp looks like; the fixtures above only cover `...Z`.
    func testResetParsesWithFractionalSecondsAndOffset() throws {
        let response = try decodeUsage(#"""
        {
          "five_hour": {"utilization": 10, "resets_at": "2026-07-02T14:00:00.123456+00:00"},
          "seven_day": {"utilization": 20, "resets_at": "2026-07-08T02:00:00+02:00"}
        }
        """#)

        let session = try XCTUnwrap(response.fiveHour?.resetsAt)
        XCTAssertEqual(session.timeIntervalSince1970, 1_783_000_800.123, accuracy: 0.01)
        let weekly = try XCTUnwrap(response.sevenDay?.resetsAt)
        XCTAssertEqual(weekly.timeIntervalSince1970, 1_783_468_800, accuracy: 0.01)
    }

    func testResetParsesFromEpochSecondsAndMilliseconds() throws {
        let response = try decodeUsage(#"""
        {
          "five_hour": {"utilization": 10, "resets_at": 1782986400},
          "seven_day": {"utilization": 20, "resets_at": "1783468800000"}
        }
        """#)

        XCTAssertEqual(response.fiveHour?.resetsAt?.timeIntervalSince1970, 1_782_986_400)
        XCTAssertEqual(response.sevenDay?.resetsAt?.timeIntervalSince1970, 1_783_468_800)
    }

    /// A window with a `null` reset used to fail the whole decode, dropping the
    /// reset of every other window with it.
    func testNullResetKeepsTheWindowAndEveryOtherReset() throws {
        let response = try decodeUsage(#"""
        {
          "five_hour": {"utilization": 0, "resets_at": null},
          "seven_day": {"utilization": 30, "resets_at": "2026-07-08T00:00:00Z"},
          "seven_day_sonnet": {"utilization": 12, "resets_at": null}
        }
        """#)

        let metrics = ClaudeCodeLocalService.metrics(from: response)

        let session = try XCTUnwrap(metrics.sessionLimit)
        XCTAssertNil(session.resetTime)
        XCTAssertNotNil(metrics.weeklyLimit?.resetTime)
        XCTAssertNotNil(metrics.codeReviewLimit)
        XCTAssertNil(metrics.codeReviewLimit?.resetTime)
    }

    func testMissingOrNullCoreWindowIsDroppedNotFatal() throws {
        let response = try decodeUsage(#"""
        {
          "five_hour": null,
          "seven_day": {"utilization": 30, "resets_at": "2026-07-08T00:00:00Z"}
        }
        """#)

        let metrics = ClaudeCodeLocalService.metrics(from: response)

        XCTAssertNil(metrics.sessionLimit)
        XCTAssertEqual(metrics.weeklyLimit?.percentage ?? 0, 30, accuracy: 0.01)
        XCTAssertNotNil(metrics.weeklyLimit?.resetTime)
    }

    func testUnreadableWindowIsDroppedWithoutLosingTheOthers() throws {
        let response = try decodeUsage(#"""
        {
          "five_hour": {"resets_at": "2026-07-02T14:00:00Z"},
          "seven_day": {"utilization": "30.5", "resets_at": "2026-07-08T00:00:00Z"},
          "extra_usage": {"unexpected": true}
        }
        """#)

        XCTAssertNil(response.fiveHour)
        XCTAssertEqual(response.sevenDay?.utilization, 30.5)
        XCTAssertNotNil(response.sevenDay?.resetsAt)
        XCTAssertEqual(response.extraUsageStatus.state, .unknown)
    }

    func testPayloadWithNoReadableWindowIsAParseFailure() {
        XCTAssertThrowsError(try decodeUsage(#"{"five_hour": null, "seven_day": {}}"#))
        XCTAssertThrowsError(try decodeUsage("{}"))
    }

    // MARK: - Rate-limit cooldown (issue #595)

    func testRetryAfterSecondsAreHonoredAndClamped() {
        let gate = ClaudeUsageRateLimitGate.self
        XCTAssertEqual(gate.cooldown(retryAfter: "120"), 120)
        XCTAssertEqual(gate.cooldown(retryAfter: "0"), 1)
        XCTAssertEqual(gate.cooldown(retryAfter: "999999"), gate.maximumCooldown)
        XCTAssertEqual(gate.cooldown(retryAfter: nil), gate.defaultCooldown)
        XCTAssertEqual(gate.cooldown(retryAfter: "soon"), gate.defaultCooldown)
    }

    func testRetryAfterHTTPDateIsHonored() {
        let now = Date(timeIntervalSince1970: 1_782_986_400)
        let header = "Thu, 02 Jul 2026 10:12:00 GMT"
        XCTAssertEqual(ClaudeUsageRateLimitGate.cooldown(retryAfter: header, now: now), 720, accuracy: 1)
    }

    func testCooldownBlocksOnlyTheLimitedTokenUntilItExpires() {
        let gate = ClaudeUsageRateLimitGate()
        let now = Date(timeIntervalSince1970: 1_782_986_400)

        gate.recordRateLimit(token: "a", retryAfter: "60", now: now)

        XCTAssertNotNil(gate.cooldownEnd(token: "a", now: now.addingTimeInterval(30)))
        XCTAssertNil(gate.cooldownEnd(token: "b", now: now.addingTimeInterval(30)))
        XCTAssertNil(gate.cooldownEnd(token: "a", now: now.addingTimeInterval(61)))
    }

    // MARK: - Source-selection policy

    /// OAuth used to be restricted to the unscoped default account, because the
    /// single global Keychain item could belong to a different Claude identity.
    /// Credentials are now resolved per profile, so the switch is just the user's
    /// opt-out — and the anti-contamination guarantee moved into the resolver's
    /// candidate list, which is what these assertions pin.
    func testScopedProfilesResolveTheirOwnCredentialInsteadOfTheGlobalOne() {
        let unscoped = ClaudeCredentialResolver.candidates(
            for: .defaultAccount,
            environment: [:],
            realHomeDirectory: "/Users/tester"
        )
        XCTAssertTrue(
            unscoped.contains(.keychain(service: ClaudeCredentialResolver.bareKeychainService)),
            "The canonical profile is the one the unscoped item belongs to"
        )

        // A default-ID account that names its own config directory is a scoped
        // profile, not the canonical one — the case that previously forced the CLI.
        let savedDefault = ClaudeCodeAccount(
            id: ClaudeCodeAccount.defaultID,
            name: "genfeedai",
            configDirectory: "/Users/tester/.claude-genfeedai"
        )
        let custom = ClaudeCodeAccount(id: UUID(), name: "Work", configDirectory: "/Users/tester/.claude-work")

        for account in [savedDefault, custom] {
            let candidates = ClaudeCredentialResolver.candidates(
                for: account,
                environment: [:],
                realHomeDirectory: "/Users/tester"
            )
            XCTAssertFalse(
                candidates.contains(.keychain(service: ClaudeCredentialResolver.bareKeychainService)),
                "\(account.name) must never read the unscoped identity's credential"
            )
            XCTAssertEqual(
                candidates.first,
                .keychain(service: ClaudeCredentialResolver.keychainService(
                    forConfigDirectory: ClaudeCredentialResolver.configDirectory(
                        for: account,
                        environment: [:],
                        realHomeDirectory: "/Users/tester"
                    )
                ))
            )
        }
    }

    func testOnlyDefaultAccountPublishesProviderWideConnectionState() {
        let custom = ClaudeCodeAccount(id: UUID(), name: "Work", configDirectory: "/tmp/work")

        XCTAssertTrue(ClaudeCodeLocalService.publishesSharedConnectionState(for: .defaultAccount))
        XCTAssertFalse(ClaudeCodeLocalService.publishesSharedConnectionState(for: custom))
    }

    // MARK: - Pure OAuth fetch (side-effect-free)

    func testOAuthFetchThrowsInvalidURLForEmptyEndpoint() async {
        // The pure fetch validates the endpoint before touching the network, so
        // this exercises it without a request. It also proves the fetch is a
        // plain `static` callable from a nonisolated (background) context — the
        // property the session-wake path depends on.
        do {
            _ = try await ClaudeCodeLocalService.fetchOAuthMetrics(token: "token", endpoint: "")
            XCTFail("An empty endpoint must throw before any network call")
        } catch ServiceError.invalidURL {
            // expected
        } catch {
            XCTFail("Expected ServiceError.invalidURL, got \(error)")
        }
    }

    func testCredentialAccessDistinguishesMissingExpiredAndValidTokens() {
        XCTAssertEqual(ClaudeCodeLocalService.oauthCredentialAccess(from: nil), .missing)
        XCTAssertEqual(
            ClaudeCodeLocalService.oauthCredentialAccess(from: credentials(expiresAt: 0)),
            .expired
        )
        XCTAssertEqual(
            ClaudeCodeLocalService.oauthCredentialAccess(
                from: credentials(expiresAt: 4_102_444_800, accessToken: "current")
            ),
            .valid(token: "current")
        )
    }

    // MARK: - Shared usage request builder

    func testUsageRequestCarriesTheOAuthHeaderSet() throws {
        let request = try XCTUnwrap(ClaudeCodeLocalService.usageRequest(
            token: "secret-token",
            endpoint: ClaudeCodeLocalService.defaultUsageEndpoint,
            timeout: 30
        ))

        XCTAssertEqual(request.url?.absoluteString, ClaudeCodeLocalService.defaultUsageEndpoint)
        XCTAssertTrue(
            ClaudeCodeLocalService.defaultUsageEndpoint.contains("cedar_ember=1"),
            "Default usage endpoint must request the cedar_ember reset status block"
        )
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret-token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-beta"), "oauth-2025-04-20")
    }

    // MARK: - Banked rate-limit resets (cedar_ember / juniper_tide)

    func testDecodesCedarEmberResetsLeftTotal() throws {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let response = try decodeUsage(#"""
        {
          "five_hour": {"utilization": 10.0, "resets_at": "2026-12-17T14:00:00Z"},
          "seven_day": {"utilization": 50.0, "resets_at": "2026-12-20T00:00:00Z"},
          "cedar_ember": {"resets_left_total": 2, "resets_total": 2}
        }
        """#)

        let metrics = ClaudeCodeLocalService.metrics(from: response, now: now)
        XCTAssertEqual(metrics.resetCreditsAvailable, 2)
    }

    func testDecodesCedarEmberPersistentGrantsFilteringExpiredAndMalformed() throws {
        let now = Date(timeIntervalSince1970: 1_797_500_000) // 2026-12-17T09:33:20Z
        let response = try decodeUsage(#"""
        {
          "five_hour": {"utilization": 10.0, "resets_at": "2026-12-17T14:00:00Z"},
          "cedar_ember": {
            "persistent_grants": [
              {"resets_left_total": 1, "ends_at": "2026-12-26T00:00:00Z"},
              {"resets_left_total": 3, "ends_at": "2026-12-01T00:00:00Z"},
              {"resets_left": "2", "starts_at": "2026-12-01T00:00:00Z", "ends_at": "2026-12-30T00:00:00Z"},
              {"resets_left_total": 5, "starts_at": "2026-12-25T00:00:00Z", "ends_at": "2026-12-31T00:00:00Z"},
              "malformed-entry"
            ]
          }
        }
        """#)

        let metrics = ClaudeCodeLocalService.metrics(from: response, now: now)
        XCTAssertEqual(metrics.resetCreditsAvailable, 3)
    }

    func testDecodesJuniperTideWeeklyFiveHourResetEligibility() throws {
        let now = Date(timeIntervalSince1970: 1_797_500_000)

        let usable = try decodeUsage(#"""
        {
          "five_hour": {"utilization": 100.0},
          "juniper_tide": {"in_experiment": true, "usable_now": true}
        }
        """#)
        XCTAssertEqual(ClaudeCodeLocalService.metrics(from: usable, now: now).resetCreditsAvailable, 1)

        let requiresLimitUnblocked = try decodeUsage(#"""
        {
          "five_hour": {"utilization": 25.0},
          "juniper_tide": {"in_experiment": true, "usable_now": false, "use_requires_limit": true, "next_available_at": null}
        }
        """#)
        XCTAssertEqual(
            ClaudeCodeLocalService.metrics(from: requiresLimitUnblocked, now: now).resetCreditsAvailable,
            1
        )

        let spentThisWeek = try decodeUsage(#"""
        {
          "five_hour": {"utilization": 25.0},
          "juniper_tide": {"in_experiment": true, "usable_now": false, "use_requires_limit": true, "next_available_at": "2026-12-24T00:00:00Z"}
        }
        """#)
        XCTAssertEqual(ClaudeCodeLocalService.metrics(from: spentThisWeek, now: now).resetCreditsAvailable, 0)

        let outOfExperiment = try decodeUsage(#"""
        {
          "five_hour": {"utilization": 25.0},
          "juniper_tide": {"in_experiment": false, "usable_now": false}
        }
        """#)
        XCTAssertEqual(ClaudeCodeLocalService.metrics(from: outOfExperiment, now: now).resetCreditsAvailable, 0)
    }

    func testCombinesCedarEmberAndJuniperTideCounts() throws {
        let now = Date(timeIntervalSince1970: 1_797_500_000)
        let response = try decodeUsage(#"""
        {
          "five_hour": {"utilization": 10.0},
          "cedar_ember": {"resets_left_total": 1},
          "juniper_tide": {"in_experiment": true, "usable_now": true}
        }
        """#)

        XCTAssertEqual(ClaudeCodeLocalService.metrics(from: response, now: now).resetCreditsAvailable, 2)
    }

    func testGrantSumAtIntMaxIsPreservedExactly() throws {
        let now = Date(timeIntervalSince1970: 1_797_500_000)
        let response = try decodeUsage(#"""
        {
          "five_hour": {"utilization": 10.0},
          "cedar_ember": {"persistent_grants": [
            {"resets_left_total": \#(Int.max - 1)},
            {"resets_left_total": 1}
          ]}
        }
        """#)

        XCTAssertEqual(ClaudeCodeLocalService.metrics(from: response, now: now).resetCreditsAvailable, Int.max)
    }

    func testGrantSumPastIntMaxDiscardsResetCountAndKeepsQuotaWindows() throws {
        let now = Date(timeIntervalSince1970: 1_797_500_000)
        let response = try decodeUsage(#"""
        {
          "five_hour": {"utilization": 22.0, "resets_at": "2026-12-17T14:00:00Z"},
          "seven_day": {"utilization": 45.0, "resets_at": "2026-12-20T00:00:00Z"},
          "cedar_ember": {"persistent_grants": [
            {"resets_left_total": \#(Int.max)},
            {"resets_left_total": 1}
          ]}
        }
        """#)

        let metrics = ClaudeCodeLocalService.metrics(from: response, now: now)
        XCTAssertNil(metrics.resetCreditsAvailable)
        XCTAssertEqual(metrics.sessionLimit?.percentage ?? 0, 22.0, accuracy: 0.01)
        XCTAssertEqual(metrics.weeklyLimit?.percentage ?? 0, 45.0, accuracy: 0.01)
    }

    func testCrossBlockSumAtIntMaxIsPreservedExactly() throws {
        let now = Date(timeIntervalSince1970: 1_797_500_000)
        let response = try decodeUsage(#"""
        {
          "five_hour": {"utilization": 10.0},
          "cedar_ember": {"resets_left_total": \#(Int.max - 1)},
          "juniper_tide": {"in_experiment": true, "usable_now": true}
        }
        """#)

        XCTAssertEqual(ClaudeCodeLocalService.metrics(from: response, now: now).resetCreditsAvailable, Int.max)
    }

    func testCrossBlockSumPastIntMaxDiscardsResetCountAndKeepsQuotaWindows() throws {
        let now = Date(timeIntervalSince1970: 1_797_500_000)
        let response = try decodeUsage(#"""
        {
          "five_hour": {"utilization": 22.0, "resets_at": "2026-12-17T14:00:00Z"},
          "seven_day": {"utilization": 45.0, "resets_at": "2026-12-20T00:00:00Z"},
          "cedar_ember": {"resets_left_total": \#(Int.max)},
          "juniper_tide": {"in_experiment": true, "usable_now": true}
        }
        """#)

        let metrics = ClaudeCodeLocalService.metrics(from: response, now: now)
        XCTAssertNil(metrics.resetCreditsAvailable)
        XCTAssertEqual(metrics.sessionLimit?.percentage ?? 0, 22.0, accuracy: 0.01)
        XCTAssertEqual(metrics.weeklyLimit?.percentage ?? 0, 45.0, accuracy: 0.01)
    }

    func testInvalidResetSumIsDistinctFromAbsentBlock() throws {
        let now = Date(timeIntervalSince1970: 1_797_500_000)
        let overflowed = try XCTUnwrap(JSONDecoder().decode(
            ClaudeCedarEmberStatus.self,
            from: Data(#"{"persistent_grants":[{"resets_left_total":\#(Int.max)},{"resets_left_total":1}]}"#.utf8)
        ))
        let absent = try XCTUnwrap(JSONDecoder().decode(ClaudeCedarEmberStatus.self, from: Data("{}".utf8)))

        XCTAssertEqual(overflowed.availableCount(now: now), .invalid)
        XCTAssertEqual(absent.availableCount(now: now), .absent)
        XCTAssertEqual(ClaudeResetCount.absent.adding(.count(2)), .count(2))
        XCTAssertEqual(ClaudeResetCount.invalid.adding(.count(2)), .invalid)
        XCTAssertEqual(ClaudeResetCount.count(2).adding(.invalid), .invalid)
        XCTAssertEqual(ClaudeResetCount.invalid.adding(.absent), .invalid)
    }

    func testMalformedResetBlocksDoNotDropUsageWindows() throws {
        let response = try decodeUsage(#"""
        {
          "five_hour": {"utilization": 22.0, "resets_at": "2026-12-17T14:00:00Z"},
          "seven_day": {"utilization": 45.0, "resets_at": "2026-12-20T00:00:00Z"},
          "cedar_ember": "unexpected-string",
          "juniper_tide": [1, 2, 3]
        }
        """#)

        let metrics = ClaudeCodeLocalService.metrics(from: response)
        XCTAssertEqual(metrics.sessionLimit?.percentage ?? 0, 22.0, accuracy: 0.01)
        XCTAssertEqual(metrics.weeklyLimit?.percentage ?? 0, 45.0, accuracy: 0.01)
        XCTAssertNil(metrics.resetCreditsAvailable)
    }

    func testUsageRequestKeepsCallerTimeoutsDistinct() throws {
        // The two call sites deliberately differ: the metrics fetch is the
        // user-visible reading and gets 30s, while the extra-usage probe is
        // best-effort and must not stall a refresh, so it gets 15s. Collapsing
        // them onto one value would be a behaviour change, not a dedupe.
        let metrics = try XCTUnwrap(ClaudeCodeLocalService.usageRequest(
            token: "t",
            timeout: ClaudeCodeLocalService.usageRequestTimeout
        ))
        let extraUsage = try XCTUnwrap(ClaudeCodeLocalService.usageRequest(
            token: "t",
            timeout: ClaudeCodeLocalService.extraUsageRequestTimeout
        ))

        XCTAssertEqual(metrics.timeoutInterval, 30)
        XCTAssertEqual(extraUsage.timeoutInterval, 15)
    }

    func testUsageRequestRejectsAnUnusableEndpoint() {
        XCTAssertNil(ClaudeCodeLocalService.usageRequest(token: "t", endpoint: "", timeout: 30))
    }

    // MARK: - Off-main fetch regression

    /// Regression for the 1.8.39 SIGSEGV on launch: `fetchUsageViaOAuth` is a
    /// MainActor method (app + test targets set `SWIFT_DEFAULT_ACTOR_ISOLATION =
    /// MainActor`) and called `fetchOAuthMetrics` → `URLSession.data(for:)`
    /// without a detached hop. Same null-receiver hazard as Cursor 1.8.38 /
    /// OpenRouter 1.8.37 / Codex #328. Probing from the main actor through a
    /// real `URLSession` (URLProtocol stub) must still decode.
    func testFetchOAuthMetricsFromMainActorDoesNotCrashEnteringURLSessionData() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        StubURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.absoluteString, ClaudeCodeLocalService.defaultUsageEndpoint)
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
            )
            let body = Data(#"""
            {
              "five_hour": {"utilization": 61.5, "resets_at": "2026-07-02T14:00:00Z"},
              "seven_day": {"utilization": 30.0, "resets_at": "2026-07-08T00:00:00Z"}
            }
            """#.utf8)
            return (response, body)
        }
        defer { StubURLProtocol.handler = nil }

        let metrics = try await ClaudeCodeLocalService.fetchOAuthMetrics(
            token: "oauth-token",
            session: session
        )

        XCTAssertEqual(metrics.service, .claudeCode)
        XCTAssertEqual(metrics.sessionLimit?.percentage ?? 0, 61.5, accuracy: 0.01)
        XCTAssertEqual(metrics.weeklyLimit?.percentage ?? 0, 30.0, accuracy: 0.01)
    }

    // MARK: - Enabled-by-default flag

    func testOAuthUsageEnabledDefaultsTrueWhenUnset() throws {
        let defaults = try makeEmptyDefaults()
        XCTAssertTrue(ClaudeCodeLocalService.isOAuthUsageEnabled(defaults: defaults))
    }

    func testOAuthUsageRespectsExplicitOptOut() throws {
        let defaults = try makeEmptyDefaults()
        defaults.set(false, forKey: StorageKeys.claudeCodeOAuthFallback)
        XCTAssertFalse(ClaudeCodeLocalService.isOAuthUsageEnabled(defaults: defaults))

        defaults.set(true, forKey: StorageKeys.claudeCodeOAuthFallback)
        XCTAssertTrue(ClaudeCodeLocalService.isOAuthUsageEnabled(defaults: defaults))
    }

    // MARK: - Auth-state generation ordering (issue #547 part 2)

    /// `checkAccess()` and the OAuth/CLI fetch path both write `hasAccess`/
    /// `authState` for the default profile through this ticket. The two
    /// writers race with genuinely overlapping timing here: the "older"
    /// writer claims its ticket first, then suspends mid-probe (like
    /// `checkAccess()`'s blocking Keychain/CLI work), while a "newer" writer
    /// claims a ticket and finishes immediately (like a fast OAuth 200) before
    /// the older one resumes. Recency must be decided by *start* order, so
    /// the older writer's stale commit must be rejected even though it
    /// finishes last.
    func testGenerationRejectsAWriterThatStartedBeforeANewerOneEvenIfItFinishesLast() async {
        let generation = ClaudeAuthStateGeneration()
        let gate = ResumableGate()

        let olderStarted = expectation(description: "older ticket claimed")
        let olderTask = Task { () -> Bool in
            let olderTicket = generation.next()
            olderStarted.fulfill()
            await gate.wait()
            return generation.isCurrent(olderTicket)
        }
        await fulfillment(of: [olderStarted], timeout: 1)

        // The newer writer starts and commits while the older one is still
        // suspended mid-probe — a genuine overlap, not a sequential replay.
        let newerTicket = generation.next()
        XCTAssertTrue(generation.isCurrent(newerTicket), "the writer that started most recently must be current")

        await gate.resume()
        let olderWasStillCurrentWhenItFinished = await olderTask.value

        XCTAssertFalse(
            olderWasStillCurrentWhenItFinished,
            "a probe that started before a newer one must not win just because it finished later"
        )
        XCTAssertTrue(generation.isCurrent(newerTicket), "the newer writer's ticket must still be current")
    }

    func testGenerationAcceptsASingleWriterWithNoContention() {
        let generation = ClaudeAuthStateGeneration()

        let ticket = generation.next()

        XCTAssertTrue(generation.isCurrent(ticket))
    }

    // MARK: - Helpers

    private func decodeUsage(_ json: String) throws -> ClaudeCodeUsageResponse {
        let data = try XCTUnwrap(json.data(using: .utf8))
        return try ClaudeCodeLocalService.decodeUsageResponse(from: data)
    }

    private func credentials(
        expiresAt: Int64,
        accessToken: String = "token"
    ) -> ClaudeCodeCredentials {
        ClaudeCodeCredentials(
            claudeAiOauth: ClaudeAiOAuth(
                accessToken: accessToken,
                refreshToken: "refresh",
                expiresAt: expiresAt,
                scopes: [],
                subscriptionType: nil,
                rateLimitTier: nil
            )
        )
    }

    private func makeEmptyDefaults() throws -> UserDefaults {
        let suite = "ClaudeCodeOAuthUsageTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    /// Suspends `wait()` callers until `resume()` is called, so a test can
    /// force one Task to genuinely overlap another instead of racing on
    /// scheduler timing.
    private actor ResumableGate {
        private var continuation: CheckedContinuation<Void, Never>?

        func wait() async {
            await withCheckedContinuation { continuation = $0 }
        }

        func resume() {
            continuation?.resume()
            continuation = nil
        }
    }

    private final class StubURLProtocol: URLProtocol {
        static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let handler = Self.handler else {
                client?.urlProtocol(self, didFailWithError: URLError(.unknown))
                return
            }
            do {
                let (response, data) = try handler(request)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {}
    }
}
