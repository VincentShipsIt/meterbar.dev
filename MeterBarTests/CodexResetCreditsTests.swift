import XCTest
import MeterBarShared
@testable import MeterBar

/// Tests for parsing and carrying Codex "banked rate-limit resets" — the
/// `rate_limit_reset_credits.available_count` field on the wham/usage payload,
/// surfaced in the UI as "N reset available".
final class CodexResetCreditsTests: XCTestCase {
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

    override func tearDown() {
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    private func decode(_ json: String) throws -> CodexCliUsageResponse {
        try JSONDecoder().decode(CodexCliUsageResponse.self, from: Data(json.utf8))
    }

    func testDecodesAvailableResetCount() throws {
        let response = try decode(#"""
        { "plan_type": "pro", "rate_limit": null, "rate_limit_reset_credits": { "available_count": 1 } }
        """#)
        XCTAssertEqual(response.resetCreditsAvailable, 1)
    }

    func testAbsentResetCreditsIsNil() throws {
        let response = try decode(#"{ "plan_type": "pro", "rate_limit": null }"#)
        XCTAssertNil(response.resetCreditsAvailable)
    }

    func testNullResetCreditsIsNil() throws {
        let response = try decode(#"{ "plan_type": "pro", "rate_limit_reset_credits": null }"#)
        XCTAssertNil(response.resetCreditsAvailable)
    }

    func testNullAvailableCountIsNil() throws {
        let response = try decode(#"{ "plan_type": "pro", "rate_limit_reset_credits": { "available_count": null } }"#)
        XCTAssertNil(response.resetCreditsAvailable)
    }

    /// #580: OpenAI reports two counts — `available_count` (total banked)
    /// and `applicable_available_count` (banked *and* applicable to the limit
    /// type actually reached). Once blocked (`limit_reached: true`), only the
    /// second predicts whether `consumeResetCredit` will find a match, so
    /// eligibility and the displayed count must follow it, not the larger total.
    func testPrefersApplicableCountWhenBlockedAndCountsDisagree() throws {
        let response = try decode(#"""
        {
          "plan_type": "pro",
          "rate_limit": {
            "allowed": false, "limit_reached": true,
            "primary_window": { "used_percent": 100, "limit_window_seconds": 18000, "reset_after_seconds": 3600, "reset_at": 1781959611 }
          },
          "rate_limit_reset_credits": { "available_count": 3, "applicable_available_count": 1 }
        }
        """#)
        XCTAssertEqual(response.resetCreditsAvailable, 1)
    }

    /// #580 strict gate: when blocked and none of the banked resets apply to
    /// the reached limit (`applicable_available_count: 0`), surface `0` so the
    /// "Use reset credit" button cannot fire an doomed redemption.
    func testZeroApplicableCountWhenBlockedHidesInapplicableBankedCredit() throws {
        let response = try decode(#"""
        {
          "plan_type": "prolite",
          "rate_limit": {
            "allowed": false, "limit_reached": true,
            "primary_window": { "used_percent": 100, "limit_window_seconds": 18000, "reset_after_seconds": 3600, "reset_at": 1781959611 }
          },
          "rate_limit_reset_credits": { "available_count": 1, "applicable_available_count": 0 }
        }
        """#)
        XCTAssertEqual(response.resetCreditsAvailable, 0)
    }

    /// Live-captured unblocked shape (2026-12-17): while `limit_reached` is
    /// false, OpenAI reports `applicable_available_count: 0` alongside
    /// `available_count: 1` because no limit has been hit yet. Surface the
    /// banked count so the user can see their available reset before hitting a wall.
    func testUsesAvailableCountWhenUnblockedAndApplicableCountIsZero() throws {
        let response = try decode(#"""
        {
          "plan_type": "prolite",
          "rate_limit": {
            "allowed": true, "limit_reached": false,
            "primary_window": { "used_percent": 6, "limit_window_seconds": 18000, "reset_after_seconds": 12000, "reset_at": 1781959611 },
            "secondary_window": { "used_percent": 48, "limit_window_seconds": 604800, "reset_after_seconds": 250000, "reset_at": 1782367907 }
          },
          "rate_limit_reset_credits": { "available_count": 1, "applicable_available_count": 0 }
        }
        """#)
        XCTAssertEqual(response.resetCreditsAvailable, 1)
    }

    /// Older payloads and accounts OpenAI hasn't rolled the new field out to
    /// send only `available_count`. Falling back to it (rather than treating
    /// its absence as "no applicable credit") preserves exactly the behavior
    /// that shipped and was safe before #580 — this endpoint reported both
    /// counts as 0 on the account the issue was filed from, so the fallback
    /// changes nothing for accounts that haven't seen a divergence yet.
    func testFallsBackToLegacyCountWhenApplicableCountIsAbsent() throws {
        let response = try decode(#"""
        { "plan_type": "pro", "rate_limit": null, "rate_limit_reset_credits": { "available_count": 2 } }
        """#)
        XCTAssertEqual(response.resetCreditsAvailable, 2)
    }

    /// Neither count present (or the object missing/null) still resolves to
    /// `nil`, never `0` — a decode failure or an absent field must never read
    /// as a confident "no credit", matching the `Credits.decodeBool` precedent
    /// from #536/#553.
    func testResetCreditsIsNilWhenNeitherCountIsPresent() throws {
        let response = try decode(#"""
        { "plan_type": "pro", "rate_limit": null, "rate_limit_reset_credits": {} }
        """#)
        XCTAssertNil(response.resetCreditsAvailable)
    }

    /// Mirrors the real wham/usage payload, including fields the app does not model
    /// (`additional_rate_limits`, `spend_control`, `promo`) to prove forward-compatible
    /// decoding doesn't break when ChatGPT adds keys.
    func testDecodesAlongsideUnknownFields() throws {
        let response = try decode(#"""
        {
          "plan_type": "pro",
          "rate_limit": {
            "allowed": true, "limit_reached": false,
            "primary_window": { "used_percent": 0, "limit_window_seconds": 18000, "reset_after_seconds": 18000, "reset_at": 1781959611 },
            "secondary_window": { "used_percent": 35, "limit_window_seconds": 604800, "reset_after_seconds": 426296, "reset_at": 1782367907 }
          },
          "additional_rate_limits": [ { "limit_name": "GPT-5.3-Codex-Spark", "metered_feature": "codex_bengalfox", "rate_limit": null } ],
          "credits": { "has_credits": false, "unlimited": false, "overage_limit_reached": false, "balance": "0" },
          "spend_control": { "reached": false, "individual_limit": null },
          "promo": null,
          "rate_limit_reset_credits": { "available_count": 1 }
        }
        """#)
        XCTAssertEqual(response.resetCreditsAvailable, 1)
        XCTAssertEqual(response.rateLimit?.secondaryWindow?.usedPercent, 35)
    }

    func testUsageMetricsCarriesResetCredits() {
        let metrics = UsageMetrics(service: .codexCli, resetCreditsAvailable: 2)
        XCTAssertEqual(metrics.resetCreditsAvailable, 2)

        // withExtraUsage must preserve the reset-credit count alongside the new status.
        let updated = metrics.withExtraUsage(.unknown)
        XCTAssertEqual(updated.resetCreditsAvailable, 2)
        XCTAssertEqual(updated.extraUsage, .unknown)
    }

    func testUsageMetricsResetCreditsDefaultsNil() {
        XCTAssertNil(UsageMetrics(service: .claudeCode).resetCreditsAvailable)
    }

    func testActionEligibilityRequiresBlockedCreditsAndAuthentication() {
        XCTAssertTrue(CodexResetCreditEligibility.isEligible(
            isBlocked: true,
            availableCredits: 1,
            isAuthenticated: true,
            hasResolvedAccount: true
        ))
        XCTAssertFalse(CodexResetCreditEligibility.isEligible(
            isBlocked: false,
            availableCredits: 1,
            isAuthenticated: true,
            hasResolvedAccount: true
        ))
        XCTAssertFalse(CodexResetCreditEligibility.isEligible(
            isBlocked: true,
            availableCredits: 0,
            isAuthenticated: true,
            hasResolvedAccount: true
        ))
        XCTAssertFalse(CodexResetCreditEligibility.isEligible(
            isBlocked: true,
            availableCredits: nil,
            isAuthenticated: true,
            hasResolvedAccount: true
        ))
        XCTAssertFalse(CodexResetCreditEligibility.isEligible(
            isBlocked: true,
            availableCredits: 1,
            isAuthenticated: false,
            hasResolvedAccount: true
        ))
    }

    /// An unresolvable account (snapshot without a matching stored profile) has
    /// nothing to redeem against. Hide the control rather than offering a button
    /// whose handler silently no-ops.
    func testActionIsIneligibleWithoutAResolvedAccount() {
        XCTAssertFalse(CodexResetCreditEligibility.isEligible(
            isBlocked: true,
            availableCredits: 1,
            isAuthenticated: true,
            hasResolvedAccount: false
        ))
    }

    // MARK: - Post-redemption action visibility

    private typealias Profile = CodexResetCreditConsumptionStore.Profile
    private let codexProfile = Profile(service: .codexCli, id: CodexAccount.defaultID)
    private let grokProfile = Profile(service: .xai, id: GrokAccount.defaultID)

    func testRedemptionSurvivesCardReplacementAndConcurrentPolling() {
        let store = CodexResetCreditConsumptionStore()
        for profile in [codexProfile, grokProfile] {
            XCTAssertTrue(store.begin(profile: profile, snapshotUpdatedAt: nil))
            XCTAssertFalse(store.begin(profile: profile, snapshotUpdatedAt: .distantFuture))
            XCTAssertTrue(store.inFlight.contains(profile))
        }
        store.finish(profile: codexProfile)
        XCTAssertTrue(store.begin(profile: codexProfile, snapshotUpdatedAt: nil))
        XCTAssertFalse(store.begin(profile: grokProfile, snapshotUpdatedAt: nil))
    }

    func testNoticeSurvivesDismissalWithoutHoldingTheRequestReservation() {
        let store = CodexResetCreditConsumptionStore()
        let profile = codexProfile
        let other = grokProfile
        let failure = ProviderCardResetCreditOutcome.alert(for: CodexResetCreditError.noAvailableCredit)
        XCTAssertTrue(store.begin(profile: profile, snapshotUpdatedAt: nil))
        store.finish(profile: profile, notice: failure)
        XCTAssertEqual(store.notices[profile], failure)
        XCTAssertTrue(store.begin(profile: profile, snapshotUpdatedAt: nil))
        store.dismissNotice(profile: profile)
        XCTAssertNil(store.notices[profile])
        XCTAssertTrue(store.inFlight.contains(profile))
        XCTAssertTrue(store.begin(profile: other, snapshotUpdatedAt: nil))
        store.finish(profile: other, notice: failure)
        store.finish(profile: profile)
        XCTAssertEqual(store.notices[other], failure)
    }

    func testUnconfirmedRedemptionRejectsAlreadyOpenConfirmation() {
        let store = CodexResetCreditConsumptionStore()
        let profile = codexProfile
        XCTAssertTrue(store.begin(profile: profile, snapshotUpdatedAt: nil))
        store.markConsumed(profile: profile, at: MetricsFixtures.referenceDate)
        store.finish(profile: profile)
        XCTAssertFalse(store.begin(profile: profile, snapshotUpdatedAt: MetricsFixtures.referenceDate))
        XCTAssertTrue(store.begin(profile: profile, snapshotUpdatedAt: .distantFuture))
    }

    func testFailoverPreservesNoticeButSettingsRedirectIsolatesOldSpend() throws {
        let suite = "ResetProfileTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let codex = CodexAccountStore(userDefaults: defaults)
        let grok = GrokAccountStore(userDefaults: defaults)
        codex.addAccount(name: "Work", homeDirectory: "/work")
        grok.addAccount(name: "Work", homeDirectory: "/work")
        let work = try XCTUnwrap(codex.customAccounts.first)
        let other = try XCTUnwrap(grok.customAccounts.first)
        let store = CodexResetCreditConsumptionStore()
        func resolve(_ service: ServiceType, _ id: UUID) throws -> Profile {
            try XCTUnwrap(Profile.resolve(service: service, id: id, codex: codex, grok: grok))
        }
        let original = try resolve(.codexCli, work.id)
        XCTAssertTrue(store.begin(profile: original, snapshotUpdatedAt: nil))
        XCTAssertTrue(codex.exchangeCredentialLocations(
            from: CodexAccount.defaultID, to: work.id, expectedSource: nil, expectedTarget: "/work"
        ))
        let moved = try resolve(.codexCli, work.id)
        XCTAssertEqual(moved, original)
        let warning = ProviderCardResetCreditOutcome.recordRedemption(
            profile: original, accepted: false, refreshError: "timeout", store: store
        )
        store.finish(profile: original, notice: warning)
        XCTAssertEqual(store.notices[moved]?.title, ProviderCardResetCreditOutcome.partialSuccessTitle)
        XCTAssertFalse(store.begin(profile: moved, snapshotUpdatedAt: nil))

        for profile in [moved, codexProfile, try resolve(.xai, other.id)] {
            if profile.service == .codexCli {
                codex.updateAccount(id: profile.id, name: "New", homeDirectory: "/new")
            } else {
                grok.updateAccount(id: profile.id, name: "New", homeDirectory: "/new")
            }
            let replacement = try resolve(profile.service, profile.id)
            XCTAssertNotEqual(replacement, profile)
            store.markConsumed(profile: profile)
            store.finish(profile: profile, notice: warning)
            XCTAssertNil(store.notices[replacement])
            XCTAssertTrue(store.begin(profile: replacement, snapshotUpdatedAt: .distantFuture))
        }
    }

    func testReturningToSpentDirectoryRequiresFreshQuotaForBothProviders() throws {
        let suite = "ResetRedirectTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let codex = CodexAccountStore(userDefaults: defaults)
        let grok = GrokAccountStore(userDefaults: defaults)
        codex.addAccount(name: "Work", homeDirectory: "/original")
        grok.addAccount(name: "Work", homeDirectory: "/original")
        let store = CodexResetCreditConsumptionStore()
        for service in [ServiceType.codexCli, .xai] {
            let id = try XCTUnwrap(
                service == .codexCli ? codex.customAccounts.first?.id : grok.customAccounts.first?.id
            )
            func current() throws -> Profile {
                try XCTUnwrap(Profile.resolve(service: service, id: id, codex: codex, grok: grok))
            }
            let original = try current()
            let cached = Date.distantPast
            XCTAssertTrue(store.begin(profile: original, snapshotUpdatedAt: cached))
            let warning = ProviderCardResetCreditOutcome.recordRedemption(
                profile: original, accepted: false, refreshError: "timeout", store: store
            )
            store.finish(profile: original, notice: warning)
            for path in ["/replacement", "/original"] {
                if service == .codexCli {
                    codex.updateAccount(id: id, name: "Work", homeDirectory: path)
                } else {
                    grok.updateAccount(id: id, name: "Work", homeDirectory: path)
                }
                let redirected = try current()
                XCTAssertNil(store.notices[redirected])
                let changedAt = try XCTUnwrap(redirected.revision?.changedAt)
                XCTAssertFalse(store.begin(profile: redirected, snapshotUpdatedAt: changedAt))
                XCTAssertFalse(store.begin(profile: redirected, snapshotUpdatedAt: nil))
                XCTAssertTrue(store.hasPendingConsumption(profile: redirected, snapshotUpdatedAt: cached))
                XCTAssertFalse(store.begin(profile: redirected, snapshotUpdatedAt: cached))
            }
            XCTAssertTrue(store.begin(profile: try current(), snapshotUpdatedAt: .distantFuture))
        }
    }

    /// Baseline: a blocked account with banked credits offers the action.
    func testActionIsOfferedForABlockedCardWithBankedCredits() {
        let store = CodexResetCreditConsumptionStore()
        let accountID = UUID()

        XCTAssertTrue(showsAction(blockedSnapshot(accountID: accountID), store: store))
    }

    /// A redemption whose follow-up refetch failed leaves the snapshot quoting
    /// the pre-spend count. Offering the action against that count is the
    /// double-spend: the next press redeems a second, real credit.
    func testActionIsSuppressedWhileASpentCreditIsUnconfirmed() {
        let store = CodexResetCreditConsumptionStore()
        let accountID = UUID()
        let snapshot = blockedSnapshot(accountID: accountID)

        store.markConsumed(profile: .init(service: .codexCli, id: accountID), at: MetricsFixtures.referenceDate)

        XCTAssertFalse(showsAction(snapshot, store: store))
    }

    /// Regression, dashboard card churn: the guard used to be per-card `@State`,
    /// so a card that changed masonry column mid-poll came back with the spent
    /// credit re-offered. Keyed by account, the record outlives any card.
    func testSuppressionSurvivesACardBeingRebuilt() {
        let store = CodexResetCreditConsumptionStore()
        let accountID = UUID()

        store.markConsumed(profile: .init(service: .codexCli, id: accountID), at: MetricsFixtures.referenceDate)

        // A freshly constructed snapshot for the same account — what a torn-down
        // and re-created card evaluates against.
        let rebuilt = blockedSnapshot(accountID: accountID)
        XCTAssertFalse(showsAction(rebuilt, store: store))
    }

    /// Spending one account's credit must not disarm another account's button.
    func testSuppressionIsScopedToTheRedeemingAccount() {
        let store = CodexResetCreditConsumptionStore()
        let spender = UUID()
        let bystander = UUID()

        store.markConsumed(profile: .init(service: .codexCli, id: spender), at: MetricsFixtures.referenceDate)

        XCTAssertTrue(showsAction(blockedSnapshot(accountID: bystander), store: store))
    }

    /// The suppression covers a stale count, not the account. Once a poll
    /// delivers metrics fetched after the spend, that count is authoritative and
    /// eligibility alone decides — an account with a second banked credit gets
    /// its button back.
    func testSuppressionLiftsOnceNewerMetricsArrive() {
        let store = CodexResetCreditConsumptionStore()
        let accountID = UUID()

        store.markConsumed(profile: .init(service: .codexCli, id: accountID), at: MetricsFixtures.referenceDate)

        let polled = blockedSnapshot(
            accountID: accountID,
            resetCreditsAvailable: 1,
            updatedAt: MetricsFixtures.referenceDate.addingTimeInterval(60)
        )
        XCTAssertTrue(showsAction(polled, store: store))
    }

    /// The redemption's own refresh is the fastest newer-metrics path, and the
    /// card clears the record explicitly rather than waiting for a poll. With a
    /// credit still banked the action must come straight back — this is the
    /// stuck-button bug the permanent latch caused.
    func testClearingAfterARefreshRestoresTheActionForARemainingCredit() {
        let store = CodexResetCreditConsumptionStore()
        let accountID = UUID()

        store.markConsumed(profile: .init(service: .codexCli, id: accountID), at: MetricsFixtures.referenceDate)
        store.clear(profile: .init(service: .codexCli, id: accountID))

        XCTAssertTrue(showsAction(blockedSnapshot(accountID: accountID, resetCreditsAvailable: 1), store: store))
    }

    /// The mirror case: refreshed numbers showing the last credit spent must
    /// leave nothing to press, via the eligibility rule rather than the guard.
    func testSpendingTheLastCreditHidesTheActionOnRefreshedNumbers() {
        let store = CodexResetCreditConsumptionStore()
        let accountID = UUID()

        store.clear(profile: .init(service: .codexCli, id: accountID))

        XCTAssertFalse(showsAction(blockedSnapshot(accountID: accountID, resetCreditsAvailable: 0), store: store))
    }

    // MARK: - Consumption store

    /// A card with no cached metrics has no count that could postdate the spend,
    /// so it can never clear the record on its own.
    func testUndatedSnapshotNeverSupersedesARecordedSpend() {
        let store = CodexResetCreditConsumptionStore()
        let accountID = UUID()
        store.markConsumed(profile: .init(service: .codexCli, id: accountID), at: MetricsFixtures.referenceDate)

        XCTAssertTrue(store.hasPendingConsumption(profile: .init(service: .codexCli, id: accountID), snapshotUpdatedAt: nil))
    }

    /// Metrics that predate the spend describe the world before it happened.
    func testOlderMetricsDoNotSupersedeARecordedSpend() {
        let store = CodexResetCreditConsumptionStore()
        let accountID = UUID()
        store.markConsumed(profile: .init(service: .codexCli, id: accountID), at: MetricsFixtures.referenceDate)

        XCTAssertTrue(store.hasPendingConsumption(
            profile: .init(service: .codexCli, id: accountID),
            snapshotUpdatedAt: MetricsFixtures.referenceDate.addingTimeInterval(-60)
        ))
        // A fetch that completed at the same instant proves nothing either.
        XCTAssertTrue(store.hasPendingConsumption(
            profile: .init(service: .codexCli, id: accountID),
            snapshotUpdatedAt: MetricsFixtures.referenceDate
        ))
    }

    /// Snapshots without an account id (the shared non-account providers) can
    /// never match a record, and must not read as pending.
    func testAccountlessSnapshotsHaveNoPendingConsumption() {
        let store = CodexResetCreditConsumptionStore()
        store.markConsumed(profile: .init(service: .codexCli, id: UUID()), at: MetricsFixtures.referenceDate)

        XCTAssertFalse(store.hasPendingConsumption(profile: nil, snapshotUpdatedAt: nil))
    }

    func testClearAllDropsEveryRecordedSpend() {
        let store = CodexResetCreditConsumptionStore()
        let first = UUID()
        let second = UUID()
        store.markConsumed(profile: .init(service: .codexCli, id: first), at: MetricsFixtures.referenceDate)
        store.markConsumed(profile: .init(service: .codexCli, id: second), at: MetricsFixtures.referenceDate)

        store.clearAll()

        XCTAssertFalse(store.hasPendingConsumption(profile: .init(service: .codexCli, id: first), snapshotUpdatedAt: nil))
        XCTAssertFalse(store.hasPendingConsumption(profile: .init(service: .codexCli, id: second), snapshotUpdatedAt: nil))
    }

    // MARK: - Confirmation copy

    func testConfirmationNamesTheTargetAccount() {
        let title = CodexResetCreditConfirmation.title(accountName: "Work")
        XCTAssertTrue(title.contains("Work"), "confirmation title must name the account being spent from")
    }

    func testConfirmationMessageNamesAccountAndRemainingCredits() {
        let message = CodexResetCreditConfirmation.message(accountName: "Work", availableCredits: 3)
        XCTAssertTrue(message.contains("Work"), "message must name the target account")
        XCTAssertTrue(message.contains("3"), "message must state the remaining credit count")
        XCTAssertTrue(
            message.lowercased().contains("cannot be undone"),
            "message must state that the spend is irreversible"
        )
    }

    func testConfirmationMessageCallsOutTheFinalCredit() {
        let message = CodexResetCreditConfirmation.message(accountName: "Default CLI Profile", availableCredits: 1)
        XCTAssertTrue(message.contains("Default CLI Profile"))
        XCTAssertTrue(message.lowercased().contains("last reset credit"))
    }

    /// Defensive: a missing or negative count must never render "1 of -1" copy
    /// on a dialog that authorizes an irreversible spend.
    func testConfirmationMessageToleratesMissingCount() {
        let message = CodexResetCreditConfirmation.message(accountName: "Work", availableCredits: nil)
        XCTAssertFalse(message.contains("-"), "unknown counts must not render a negative remainder")
        XCTAssertTrue(message.contains("Work"))
    }

    func testConsumeUsesAvailableCreditAndImmediatelyRefreshesUsage() async throws {
        let session = makeStubSession()
        let service = CodexCliLocalService(
            authFileDataProvider: { self.authFileData() },
            urlSession: session
        )
        var requests: [URLRequest] = []

        StubURLProtocol.handler = { request in
            requests.append(request)
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
            )

            switch (request.httpMethod, url.path) {
            case ("GET", "/backend-api/wham/rate-limit-reset-credits"):
                return (response, Data(#"{"credits":[{"id":"credit-1","reset_type":"codex_rate_limits","status":"available"}],"available_count":1}"#.utf8))
            case ("POST", "/backend-api/wham/rate-limit-reset-credits/consume"):
                XCTAssertEqual(request.value(forHTTPHeaderField: "ChatGPT-Account-Id"), "account-1")
                let body = try self.requestBodyData(from: request)
                let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: String])
                XCTAssertEqual(json["credit_id"], "credit-1")
                XCTAssertFalse(try XCTUnwrap(json["redeem_request_id"]).isEmpty)
                return (response, Data(#"{"code":"reset","credit":null,"windows_reset":2}"#.utf8))
            case ("GET", "/backend-api/wham/usage"):
                return (response, Data(#"{"plan_type":"pro","rate_limit":null,"rate_limit_reset_credits":{"available_count":0}}"#.utf8))
            default:
                XCTFail("Unexpected request: \(request.httpMethod ?? "nil") \(url.path)")
                return (response, Data())
            }
        }

        let result = try await service.consumeResetCredit()

        XCTAssertEqual(result.windowsReset, 2)
        XCTAssertEqual(result.refreshedMetrics?.resetCreditsAvailable, 0)
        XCTAssertNil(result.usageRefreshErrorDescription)
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "POST", "GET"])
    }

    func testConsumeWithNoAvailableCreditNeverPosts() async {
        let service = CodexCliLocalService(
            authFileDataProvider: { self.authFileData() },
            urlSession: makeStubSession()
        )
        var requestCount = 0
        StubURLProtocol.handler = { request in
            requestCount += 1
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
            )
            return (response, Data(#"{"credits":[],"available_count":0}"#.utf8))
        }

        do {
            _ = try await service.consumeResetCredit()
            XCTFail("Expected noAvailableCredit")
        } catch let error as CodexResetCreditError {
            XCTAssertEqual(error.localizedDescription, CodexResetCreditError.noAvailableCredit.localizedDescription)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(requestCount, 1)
    }

    func testSuccessfulConsumeReportsRefreshFailureWithoutInvitingRetry() async throws {
        let service = CodexCliLocalService(
            authFileDataProvider: { self.authFileData() },
            urlSession: makeStubSession()
        )
        StubURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let statusCode = url.path == "/backend-api/wham/usage" ? 500 : 200
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: nil, headerFields: nil)
            )
            if url.path.hasSuffix("/consume") {
                return (response, Data(#"{"code":"reset","credit":null,"windows_reset":1}"#.utf8))
            }
            if url.path.hasSuffix("rate-limit-reset-credits") {
                return (response, Data(#"{"credits":[{"id":"credit-1","reset_type":"codex_rate_limits","status":"available"}]}"#.utf8))
            }
            return (response, Data())
        }

        let result = try await service.consumeResetCredit()

        XCTAssertEqual(result.windowsReset, 1)
        XCTAssertNil(result.refreshedMetrics)
        XCTAssertEqual(result.usageRefreshErrorDescription, "HTTP 500")
    }

    /// Multi-account targeting: the redemption must read the acted-on card's
    /// `CODEX_HOME` and address the provider with that profile's account id, not
    /// the default profile's.
    func testConsumeTargetsTheAccountWhoseCardActed() async throws {
        let work = CodexAccount(id: UUID(), name: "Work", homeDirectory: "/tmp/codex-work")
        let readAccounts = AccountRecorder()
        let service = CodexCliLocalService(
            accountAuthFileDataProvider: { account in
                readAccounts.record(account.homeDirectory)
                return self.authFileData(accountID: account.isDefault ? "account-default" : "account-work")
            },
            urlSession: makeStubSession()
        )
        var accountHeaders: [String?] = []

        StubURLProtocol.handler = { request in
            accountHeaders.append(request.value(forHTTPHeaderField: "ChatGPT-Account-Id"))
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
            )

            switch (request.httpMethod, url.path) {
            case ("GET", "/backend-api/wham/rate-limit-reset-credits"):
                return (response, Self.availableCreditsBody)
            case ("POST", "/backend-api/wham/rate-limit-reset-credits/consume"):
                return (response, Data(#"{"code":"reset","credit":null,"windows_reset":1}"#.utf8))
            default:
                return (response, Data(#"{"plan_type":"pro","rate_limit":null}"#.utf8))
            }
        }

        _ = try await service.consumeResetCredit(account: work)

        // `nil` is the default profile's (unset) CODEX_HOME, read by the
        // init-time access probe. What matters is that no *other* configured
        // profile's home was consulted for this redemption.
        XCTAssertEqual(Set(readAccounts.homeDirectories.compactMap { $0 }), ["/tmp/codex-work"])
        XCTAssertEqual(Set(accountHeaders.compactMap { $0 }), ["account-work"])
    }

    /// A failed redemption must surface an error and never claim a credit was
    /// spent, so the caller can leave the previously displayed metrics intact.
    func testFailedConsumeThrowsAndSkipsTheUsageRefresh() async {
        let service = CodexCliLocalService(
            authFileDataProvider: { self.authFileData() },
            urlSession: makeStubSession()
        )
        var paths: [String] = []

        StubURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            paths.append(url.path)
            let statusCode = request.httpMethod == "POST" ? 500 : 200
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: nil, headerFields: nil)
            )
            if request.httpMethod == "POST" {
                return (response, Data())
            }
            return (response, Self.availableCreditsBody)
        }

        do {
            _ = try await service.consumeResetCredit()
            XCTFail("Expected the failed redemption to throw")
        } catch {
            XCTAssertFalse(
                error.localizedDescription.isEmpty,
                "failure must carry an actionable message for the UI alert"
            )
        }

        XCTAssertFalse(
            paths.contains("/backend-api/wham/usage"),
            "a failed redemption must not refresh usage and overwrite displayed metrics"
        )
    }

    /// `homeDirectory` values seen by the auth-file provider, recorded across the
    /// concurrency boundary the provider closure crosses.
    private final class AccountRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String?] = []

        func record(_ homeDirectory: String?) {
            lock.lock()
            defer { lock.unlock() }
            values.append(homeDirectory)
        }

        var homeDirectories: [String?] {
            lock.lock()
            defer { lock.unlock() }
            return values
        }
    }

    private func makeStubSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func requestBodyData(from request: URLRequest) throws -> Data {
        if let body = request.httpBody {
            return body
        }

        let stream = try XCTUnwrap(request.httpBodyStream)
        stream.open()
        defer { stream.close() }

        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 {
                throw try XCTUnwrap(stream.streamError)
            }
            if count == 0 {
                break
            }
            body.append(buffer, count: count)
        }
        return body
    }

    /// A Codex card in the only state that offers the reset action: a weekly
    /// window at its limit with credits still banked.
    private func blockedSnapshot(
        accountID: UUID,
        resetCreditsAvailable: Int? = 2,
        updatedAt: Date = MetricsFixtures.referenceDate
    ) -> ProviderSnapshot {
        let metrics = UsageMetrics(
            service: .codexCli,
            weeklyLimit: UsageLimit(
                used: 100,
                total: 100,
                resetTime: updatedAt.addingTimeInterval(24 * 3_600),
                windowSeconds: 7 * 24 * 3_600
            ),
            resetCreditsAvailable: resetCreditsAvailable,
            lastUpdated: updatedAt
        )
        return ProviderSnapshotBuilder.snapshot(
            title: "Codex CLI",
            service: .codexCli,
            metrics: metrics,
            emptyDetail: "No data",
            accountID: accountID
        )
    }

    /// The presentation rule as the card asks it: authenticated, account
    /// resolved, with the store answering the pending-spend question.
    private func showsAction(_ snapshot: ProviderSnapshot, store: CodexResetCreditConsumptionStore) -> Bool {
        ProviderCardPresentation.showsResetCreditAction(
            snapshot: snapshot,
            hasPendingConsumption: store.hasPendingConsumption(
                profile: snapshot.accountID.map { .init(service: snapshot.service, id: $0) },
                snapshotUpdatedAt: snapshot.updatedAt
            ),
            isAuthenticated: true,
            hasResolvedAccount: true
        )
    }

    /// One available credit, the shape the GET endpoint returns.
    private static let availableCreditsBody = Data(#"""
    {"credits":[{"id":"credit-1","reset_type":"codex_rate_limits","status":"available"}]}
    """#.utf8)

    private func authFileData(accountID: String = "account-1") -> Data {
        let payload = Data(#"{"exp":4102444800}"#.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return Data(#"{"tokens":{"access_token":"header.\#(payload).signature","account_id":"\#(accountID)"}}"#.utf8)
    }
}
