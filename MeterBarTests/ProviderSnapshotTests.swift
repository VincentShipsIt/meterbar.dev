import XCTest
@testable import MeterBar
import MeterBarShared

final class ProviderSnapshotTests: ProviderSnapshotTestCase {
    func testCredentialFailureSuppressesResetCountdownWithoutDiscardingCachedQuota() throws {
        let metrics = UsageMetrics(
            service: .xai,
            weeklyLimit: UsageLimit(used: 100, total: 100, resetTime: Date(timeIntervalSince1970: 1_900_000_000))
        )
        var snapshot = ProviderSnapshotBuilder.snapshot(
            title: "xAI", service: .xai, metrics: metrics, emptyDetail: "", authNotice: nil
        )
        XCTAssertFalse(snapshot.resetWindows.isEmpty)
        for notice in [ProviderAuthNotice.loginRequired, .attention("Credential access failed"), .notConnected] {
            snapshot.authNotice = notice
            XCTAssertFalse(snapshot.showsQuotaReset)
            XCTAssertTrue(snapshot.resetWindows.isEmpty)
            XCTAssertTrue(snapshot.hasExhaustedLimit)
            XCTAssertEqual(snapshot.limits.count, 1)
        }
        snapshot.authNotice = nil
        snapshot.issues = ProviderReadinessEvaluator.cursor(CursorReadinessInput(
            isInstalled: true, database: .needsKeychainAccess, now: Date(timeIntervalSince1970: 1_800_000_000)
        )).checks.filter { $0.level == .fail }
        XCTAssertFalse(snapshot.showsQuotaReset)
        XCTAssertTrue(snapshot.resetWindows.isEmpty)
    }

    func testTokenOnlyProvidersUseKeyNoticesWhileKimiKeepsLoginGuidance() throws {
        for service in [ServiceType.zaiCodingPlan, .githubCopilot, .kimiCode] {
            for rejected in [false, true] {
                var input = makeInput(
                    metrics: [service: makeMetrics(service: service, session: 20)],
                    enabledServices: [service]
                )
                if rejected {
                    input.lastErrors.simpleProviders[service] = .notAuthenticated
                } else {
                    input.simpleProviderAccess[service] = false
                }
                let snapshot = try XCTUnwrap(ProviderSnapshotBuilder.snapshots(input).first)
                XCTAssertEqual(snapshot.authNotice, service == .kimiCode ? .loginRequired : .notConnected)
                XCTAssertNil(snapshot.accountID)
            }
        }
    }

    func testCopilotBudgetSnapshotIsCurrencyAndEmptyStatesInventNoQuota() throws {
        let metrics = UsageMetrics(
            service: .githubCopilot,
            sessionLimit: UsageLimit(used: 12, total: 30, resetTime: nil, periodKind: .monthly)
        )
        let snapshot = try XCTUnwrap(ProviderSnapshotBuilder.snapshots(makeInput(
            metrics: [.githubCopilot: metrics], enabledServices: [.githubCopilot]
        )).first)
        XCTAssertEqual(snapshot.limits.count, 1)
        XCTAssertEqual(snapshot.limits.first?.valueStyle, .currency)
        XCTAssertNil(snapshot.accountID)
        let empty = try XCTUnwrap(ProviderSnapshotBuilder.snapshots(makeInput(
            metrics: [.githubCopilot: UsageMetrics(service: .githubCopilot)], enabledServices: [.githubCopilot]
        )).first)
        XCTAssertTrue(empty.limits.isEmpty)
    }

    @MainActor
    func testConnectedIdleMuseCardSaysIdleAndExplainsMissingQuota() throws {
        var input = makeInput(
            metrics: [.museCode: UsageMetrics(service: .museCode)],
            enabledServices: [.museCode]
        )
        input.simpleProviderAccess[.museCode] = true
        input.simpleProviderNotes[.museCode] = MuseCodeCopy.idle
        input.planLabels[.museCode] = "High Usage"
        let snapshot = try XCTUnwrap(ProviderSnapshotBuilder.snapshots(input).first)
        XCTAssertFalse(snapshot.hasMetrics)
        XCTAssertTrue(snapshot.limits.isEmpty, "An idle answer must not invent a percentage")
        XCTAssertNil(snapshot.authNotice)
        XCTAssertEqual(ProviderCardPresentation.statusText(for: snapshot), "Idle")
        XCTAssertEqual(ProviderCardHeader.Content(snapshot: snapshot).statusText, "Idle")
        XCTAssertEqual(ProviderCardHeader.Content(snapshot: snapshot).subtitle, MuseCodeCopy.idle)
        XCTAssertEqual(ProviderCardHeader.Content(snapshot: snapshot).planLabel, "High Usage")
        XCTAssertTrue(snapshot.accessibilityLabel.contains("Idle"))
        XCTAssertTrue(PopoverOverviewPanel.errorSnapshots(in: [snapshot]).isEmpty)
    }

    @MainActor
    func testIdleMuseNoteDoesNotMaskALaterRefreshFailure() throws {
        var input = makeInput(enabledServices: [.museCode])
        input.simpleProviderAccess[.museCode] = true
        input.simpleProviderNotes[.museCode] = MuseCodeCopy.idle
        input.lastErrors.simpleProviders[.museCode] = .apiError("HTTP 503")
        let snapshot = try XCTUnwrap(ProviderSnapshotBuilder.snapshots(input).first)
        XCTAssertNil(snapshot.emptyStatusLabel)
        XCTAssertNotEqual(ProviderCardPresentation.statusText(for: snapshot), "Idle")
    }

    @MainActor
    func testAMuseAnswerWithoutAPercentageIsNotOffline() throws {
        for (support, label) in [(MuseAppAccountSupport.unlimited, "No limit"), (.notReported, "Not reported")] {
            var input = makeInput(metrics: [.museApp: UsageMetrics(service: .museApp)], enabledServices: [.museApp])
            input.simpleProviderAccess[.museApp] = true
            input.simpleProviderNotes[.museApp] = support.message
            let answered = try XCTUnwrap(ProviderSnapshotBuilder.snapshots(input).first)
            XCTAssertEqual(ProviderCardPresentation.statusText(for: answered), label)
            XCTAssertEqual(ProviderCardHeader.Content(snapshot: answered).subtitle, support.message)

            input.lastErrors.simpleProviders[.museApp] = .apiError("HTTP 503")
            XCTAssertNil(try XCTUnwrap(ProviderSnapshotBuilder.snapshots(input).first).emptyStatusLabel)
        }
    }

    @MainActor
    func testARejectedMuseSessionAsksForALogin() throws {
        let cached = UsageMetrics(service: .museApp, weeklyLimit: UsageLimit(used: 3, total: 100, resetTime: nil))
        var input = makeInput(metrics: [.museApp: cached], enabledServices: [.museApp])
        input.simpleProviderAccess[.museApp] = false
        input.lastErrors.simpleProviders[.museApp] = .notAuthenticated
        XCTAssertEqual(try XCTUnwrap(ProviderSnapshotBuilder.snapshots(input).first).authNotice, .loginRequired)
    }

    /// Cursor answered without a quota (#735). "Waiting for refresh" would
    /// promise a number that is not coming.
    func testXAIReadingWithoutAnyLimitSaysSoInsteadOfWaiting() {
        for accounts in [[GrokAccount.defaultAccount], []] {
            var input = makeInput(
                metrics: [.xai: UsageMetrics(service: .xai, lastUpdated: Date())],
                grokAccounts: accounts,
                enabledServices: [.xai]
            )
            input.cursorHasAccess = true
            let snapshots = ProviderSnapshotBuilder.snapshots(input)
            XCTAssertEqual(snapshots.map(\.emptyDetail), ["No quota limit reported"])
            XCTAssertEqual(snapshots.map(ProviderCardPresentation.noLimitText), ["No quota limit reported"])
        }

        var unread = makeInput(enabledServices: [.xai])
        unread.cursorHasAccess = true
        XCTAssertEqual(ProviderSnapshotBuilder.snapshots(unread).map(\.emptyDetail), ["Waiting for refresh"])
        XCTAssertEqual(ProviderSnapshotBuilder.snapshots(unread).map(ProviderCardPresentation.noLimitText), [nil])
    }

    func testXAIRequestCountWithoutALimitIsShownAsACount() throws {
        func snapshot(_ metrics: UsageMetrics) throws -> ProviderSnapshot {
            var input = makeInput(metrics: [.xai: metrics], enabledServices: [.xai])
            input.cursorHasAccess = true
            return try XCTUnwrap(ProviderSnapshotBuilder.snapshots(input).first)
        }

        let countOnly = try snapshot(UsageMetrics(service: .xai, requestsUsed: 1_234))
        let text = "1,234 requests used, no quota limit reported"
        XCTAssertTrue(countOnly.limits.isEmpty)
        XCTAssertEqual(ProviderCardPresentation.noLimitText(for: countOnly), text)
        XCTAssertNil(ProviderCardPresentation.requestsUsedNote(for: countOnly))

        let withGauge = try snapshot(UsageMetrics(
            service: .xai,
            weeklyLimit: UsageLimit(used: 10, total: 100, resetTime: nil),
            requestsUsed: 1
        ))
        XCTAssertNil(ProviderCardPresentation.noLimitText(for: withGauge))
        XCTAssertEqual(
            ProviderCardPresentation.requestsUsedNote(for: withGauge),
            "Cursor: 1 request used, no quota limit reported"
        )
    }

    // MARK: - Codex empty-state honesty (issue #304)

    /// A signed-in custom `CODEX_HOME` profile with no metrics yet is waiting on
    /// a refresh, not logged out — the card used to tell every custom profile to
    /// "Run codex login" because the check was gated on the default sentinel.
    func testConnectedCustomCodexProfileWaitsForRefreshInsteadOfAskingForLogin() {
        let work = CodexAccount(id: UUID(), name: "Work", homeDirectory: "/tmp/codex-work")
        let snapshots = ProviderSnapshotBuilder.snapshots(makeInput(
            codexAccounts: [work],
            enabledServices: [.codexCli],
            codexAccountAccess: [work.id: true]
        ))

        XCTAssertEqual(snapshots.map(\.emptyDetail), ["Waiting for refresh"])
    }

    func testLoggedOutCodexProfilesStillAskForLoginPerAccount() {
        let work = CodexAccount(id: UUID(), name: "Work", homeDirectory: "/tmp/codex-work")
        let snapshots = ProviderSnapshotBuilder.snapshots(makeInput(
            codexAccounts: [.defaultAccount, work],
            enabledServices: [.codexCli],
            codexAccountAccess: [CodexAccount.defaultID: true, work.id: false],
            codexCliHasAccess: true
        ))

        XCTAssertEqual(snapshots.map(\.emptyDetail), ["Waiting for refresh", "Run codex login"])
    }

    // MARK: - Ordering and inclusion

    func testDisplayOrderIsAlphabeticalByVisibleLabels() {
        let snapshots = ProviderSnapshotBuilder.snapshots(makeInput(
            metrics: [
                .codexCli: makeMetrics(service: .codexCli, weekly: 10),
                .claudeCode: makeMetrics(service: .claudeCode, weekly: 20),
                .xai: makeMetrics(service: .xai, weekly: 30),
                .openRouter: makeMetrics(service: .openRouter, weekly: 40),
                .kimiCode: makeMetrics(service: .kimiCode, weekly: 60),
                .zaiCodingPlan: makeMetrics(service: .zaiCodingPlan, weekly: 70),
                .githubCopilot: makeMetrics(service: .githubCopilot, weekly: 80),
                .museCode: makeMetrics(service: .museCode, weekly: 85),
                .museApp: makeMetrics(service: .museApp, weekly: 3),
                .claudePlatform: makeMetrics(service: .claudePlatform, weekly: 15)
            ]
        ))

        XCTAssertEqual(
            snapshots.map(\.service),
            [
                .antigravity, .claudeCode, .claudePlatform, .codexCli, .githubCopilot, .zaiCodingPlan,
                .kimiCode, .museApp, .museCode, .openRouter, .xai
            ]
        )
        XCTAssertEqual(
            snapshots.map(\.title),
            [
                "Antigravity", "Claude", "Claude Platform", "Codex", "Copilot", "GLM",
                "Kimi", "Muse", "Muse Code", "OpenRouter", "xAI"
            ]
        )
    }

    func testFreshnessNoteOverridesTheUpdatedStampWhileBarsRemain() throws {
        let note = "Window idle, usage not reported. As of 2026-10-13 12:00 UTC."
        var input = makeInput(
            metrics: [.museCode: makeMetrics(service: .museCode, session: 21)],
            enabledServices: [.museCode]
        )
        input.simpleProviderFreshness[.museCode] = note
        let snapshot = try XCTUnwrap(ProviderSnapshotBuilder.snapshots(input).first)
        XCTAssertEqual(snapshot.updatedText, note)
        XCTAssertTrue(snapshot.hasMetrics)

        var empty = makeInput(enabledServices: [.museCode])
        empty.simpleProviderFreshness[.museCode] = note
        let blank = try XCTUnwrap(ProviderSnapshotBuilder.snapshots(empty).first { $0.service == .museCode })
        XCTAssertNotEqual(blank.updatedText, note)
    }

    /// Two accounts on one subscription stay adjacent even when their labels
    /// would otherwise split around another provider. The group sits where its
    /// earliest label belongs, then labels inside the group are alphabetical.
    func testDisplayOrderGroupsSubscriptionTypeThenSortsLabelsAlphabetically() {
        let personal = ClaudeCodeAccount(id: UUID(), name: "Personal", configDirectory: "/tmp/personal")
        let work = ClaudeCodeAccount(id: UUID(), name: "Work", configDirectory: "/tmp/work")
        let snapshots = ProviderSnapshotBuilder.snapshots(makeInput(
            metrics: [
                .codexCli: makeMetrics(service: .codexCli, weekly: 10),
                .xai: makeMetrics(service: .xai, weekly: 30)
            ],
            claudeAccounts: [work, personal],
            claudeAccountMetrics: [
                work.id: makeMetrics(service: .claudeCode, weekly: 20),
                personal.id: makeMetrics(service: .claudeCode, weekly: 40)
            ],
            enabledServices: [.codexCli, .claudeCode, .xai]
        ))

        XCTAssertEqual(snapshots.map(\.title), ["Codex", "Personal", "Work", "xAI"])
        XCTAssertEqual(snapshots.map(\.service), [.codexCli, .claudeCode, .claudeCode, .xai])
    }

    func testDisplayOrderKeepsSameProviderAccountsTogetherWhenLabelsWouldOtherwiseSplit() {
        let alpha = ClaudeCodeAccount(id: UUID(), name: "alpha", configDirectory: "/tmp/alpha")
        let zLab = ClaudeCodeAccount(id: UUID(), name: "z-lab", configDirectory: "/tmp/z")
        let snapshots = ProviderSnapshotBuilder.snapshots(makeInput(
            metrics: [.codexCli: makeMetrics(service: .codexCli, weekly: 10)],
            claudeAccounts: [zLab, alpha],
            claudeAccountMetrics: [
                zLab.id: makeMetrics(service: .claudeCode, weekly: 20),
                alpha.id: makeMetrics(service: .claudeCode, weekly: 40)
            ],
            enabledServices: [.codexCli, .claudeCode]
        ))

        XCTAssertEqual(snapshots.map(\.title), ["alpha", "z-lab", "Codex"])
        XCTAssertEqual(snapshots.map(\.service), [.claudeCode, .claudeCode, .codexCli])
    }

    func testDisabledProvidersAreExcluded() {
        let snapshots = ProviderSnapshotBuilder.snapshots(makeInput(
            metrics: [.xai: makeMetrics(service: .xai, weekly: 30)],
            enabledServices: [.xai]
        ))

        XCTAssertEqual(snapshots.map(\.service), [.xai])
    }

    func testProvidersWithoutMetricsAreIncludedForThePopoverAndFilterableForTheDashboard() {
        let snapshots = ProviderSnapshotBuilder.snapshots(makeInput(
            metrics: [.xai: makeMetrics(service: .xai, weekly: 30)]
        ))

        // Popover shows every enabled provider, including empty-state cards.
        XCTAssertEqual(snapshots.count, 11)
        XCTAssertFalse(snapshots[0].hasMetrics)
        // …the dashboard filters to providers with data.
        XCTAssertEqual(snapshots.filter(\.hasMetrics).map(\.service), [.xai])
    }
}
