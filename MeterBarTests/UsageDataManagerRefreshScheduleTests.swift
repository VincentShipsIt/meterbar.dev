import Combine
import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// Refresh preferences, the background scheduler and wake refreshes.
@MainActor
final class UsageDataManagerRefreshScheduleTests: UsageDataManagerTestCase {
    // MARK: - Demo mode

    func testChangingRefreshIntervalPublishesToObservers() {
        let codex = StubProvider(hasAccess: true, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(codex: codex, cursor: cursor)
        var publicationCount = 0
        let cancellable = manager.objectWillChange.sink { publicationCount += 1 }
        let newInterval: RefreshInterval = manager.refreshInterval == .fiveMinutes ? .manual : .fiveMinutes

        manager.refreshInterval = newInterval

        XCTAssertEqual(publicationCount, 1)
        withExtendedLifetime(cancellable) {}
    }

    func testMissingRefreshPreferenceDefaultsToTenMinutes() {
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(codex: codex, cursor: cursor)

        XCTAssertEqual(manager.refreshInterval, .tenMinutes)
    }

    func testExistingRefreshPreferencesArePreserved() {
        let existingChoices: [RefreshInterval] = [
            .adaptive,
            .oneMinute,
            .twoMinutes,
            .fiveMinutes,
            .fifteenMinutes,
            .thirtyMinutes,
            .manual
        ]

        for existingChoice in existingChoices {
            let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
            let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
            let (manager, _) = makeManager(
                codex: codex,
                cursor: cursor,
                savedRefreshInterval: existingChoice
            )

            XCTAssertEqual(manager.refreshInterval, existingChoice)
        }
    }

    func testDefaultBackgroundSchedulerUsesTenMinuteCadence() throws {
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            schedulesAutoRefresh: true
        )

        XCTAssertEqual(try XCTUnwrap(manager.scheduledRefreshInterval), 600, accuracy: 0.01)

        manager.refreshInterval = .manual
        XCTAssertNil(manager.scheduledRefreshInterval)
    }

    func testEveryFixedIntervalKeepsItsRepeatingTimerCadence() throws {
        let fixedIntervals: [RefreshInterval] = [
            .oneMinute,
            .twoMinutes,
            .fiveMinutes,
            .tenMinutes,
            .fifteenMinutes,
            .thirtyMinutes,
        ]

        for fixedInterval in fixedIntervals {
            let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
            let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
            let (manager, _) = makeManager(
                codex: codex,
                cursor: cursor,
                savedRefreshInterval: fixedInterval,
                schedulesAutoRefresh: true
            )

            XCTAssertEqual(
                try XCTUnwrap(manager.scheduledRefreshInterval),
                fixedInterval.seconds,
                accuracy: 0.01
            )
            XCTAssertTrue(manager.scheduledRefreshRepeats)
        }
    }

    func testAdaptiveSchedulerStartsIdleAndReschedulesAfterExplicitInteraction() async {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            savedRefreshInterval: .adaptive,
            schedulesAutoRefresh: true,
            adaptiveNow: { now }
        )

        XCTAssertEqual(try XCTUnwrap(manager.scheduledRefreshInterval), 1_800, accuracy: 0.01)
        XCTAssertFalse(manager.scheduledRefreshRepeats)

        await manager.refreshForExplicitAction(.manualRefresh)

        XCTAssertEqual(try XCTUnwrap(manager.scheduledRefreshInterval), 120, accuracy: 0.01)
        XCTAssertEqual(manager.effectiveRefreshReason, AdaptiveRefreshReason.recentInteraction.displayText)
    }

    func testAdaptiveSchedulerReschedulesToFastBoundWhenQuotaMoves() async {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let cached = UsageMetrics(
            service: .xai,
            weeklyLimit: UsageLimit(used: 10, total: 100, resetTime: nil),
            lastUpdated: now.addingTimeInterval(-60)
        )
        let refreshed = UsageMetrics(
            service: .xai,
            weeklyLimit: UsageLimit(used: 11, total: 100, resetTime: nil),
            lastUpdated: now
        )
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .success(refreshed))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            hidden: [.codexCli],
            preload: [.xai: cached],
            savedRefreshInterval: .adaptive,
            schedulesAutoRefresh: true,
            adaptiveNow: { now }
        )

        await manager.refreshAll()

        XCTAssertEqual(try XCTUnwrap(manager.scheduledRefreshInterval), 60, accuracy: 0.01)
        XCTAssertEqual(manager.effectiveRefreshReason, AdaptiveRefreshReason.recentQuotaMovement.displayText)
    }

    /// Reset-credit publish skips refresh methods; movement must still reschedule Adaptive.
    func testAdaptiveSchedulerReschedulesWhenNonRepresentativeGrokQuotaMoves() async throws {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let accountSuite = "UsageDataManagerTests-grok-adaptive-\(UUID().uuidString)"
        createdSuiteNames.append(accountSuite)
        let accountDefaults = try XCTUnwrap(UserDefaults(suiteName: accountSuite))
        let accountStore = GrokAccountStore(userDefaults: accountDefaults)
        accountStore.addAccount(name: "Work", homeDirectory: "/tmp/grok-work")
        let work = try XCTUnwrap(accountStore.customAccounts.first)
        let cachedDefault = MetricsFixtures.grok(weeklyUsedPercent: 18)
        let cachedWork = MetricsFixtures.grok(weeklyUsedPercent: 67)
        let provider = MultiAccountGrokProvider(metricsByAccount: [
            GrokAccount.defaultID: cachedDefault,
            work.id: MetricsFixtures.grok(weeklyUsedPercent: 88)
        ])
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            grok: provider,
            grokAccountStore: accountStore,
            hidden: [.codexCli, .openRouter],
            preloadGrokAccountMetrics: [
                GrokAccount.defaultID: cachedDefault,
                work.id: cachedWork
            ],
            savedRefreshInterval: .adaptive,
            schedulesAutoRefresh: true,
            adaptiveNow: { now }
        )

        XCTAssertEqual(try XCTUnwrap(manager.scheduledRefreshInterval), 1_800, accuracy: 0.01)

        await manager.refreshAll()

        XCTAssertEqual(manager.metrics[.xai]?.weeklyLimit?.used, 18)
        XCTAssertEqual(manager.grokAccountMetrics[work.id]?.weeklyLimit?.used, 88)
        XCTAssertEqual(try XCTUnwrap(manager.scheduledRefreshInterval), 60, accuracy: 0.01)
        XCTAssertEqual(manager.effectiveRefreshReason, AdaptiveRefreshReason.recentQuotaMovement.displayText)
    }

    func testAdaptiveSchedulerReschedulesWhenResetCreditPublishMovesQuota() {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let cached = MetricsFixtures.codexCli(sessionUsedPercent: 40)
        let codex = StubProvider(hasAccess: true, result: .success(cached))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            preload: [.codexCli: cached],
            savedRefreshInterval: .adaptive,
            schedulesAutoRefresh: true,
            adaptiveNow: { now }
        )

        XCTAssertEqual(try XCTUnwrap(manager.scheduledRefreshInterval), 1_800, accuracy: 0.01)

        manager.applyCodexResetCreditRefresh(
            MetricsFixtures.codexCli(sessionUsedPercent: 0, resetCreditsAvailable: 0),
            accountID: CodexAccount.defaultID
        )

        XCTAssertEqual(try XCTUnwrap(manager.scheduledRefreshInterval), 60, accuracy: 0.01)
        XCTAssertEqual(manager.effectiveRefreshReason, AdaptiveRefreshReason.recentQuotaMovement.displayText)
    }

    func testAdaptiveSchedulerUsesInjectedPowerAndThermalSignals() {
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            savedRefreshInterval: .adaptive,
            schedulesAutoRefresh: true,
            adaptivePowerState: {
                AdaptiveRefreshPowerState(
                    isOnBattery: false,
                    isLowPowerModeEnabled: false,
                    thermalState: .serious
                )
            }
        )

        XCTAssertEqual(manager.scheduledRefreshInterval, 1_800)
        XCTAssertEqual(manager.effectiveRefreshReason, AdaptiveRefreshReason.thermalPressure.displayText)
    }

    func testExplicitActionsBypassCadenceWithoutMakingPopoverCredentialReadsInteractive() async {
        let claude = StubClaudeProvider(
            hasAccess: true,
            result: .success(MetricsFixtures.claudeCode())
        )
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: false, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            claude: claude,
            savedRefreshInterval: .adaptive
        )

        await manager.refreshForExplicitAction(.popoverOpened)
        await manager.refreshForExplicitAction(.manualRefresh)

        XCTAssertEqual(claude.refreshTriggers, [.background, .userInitiated])
    }

    // MARK: - Refresh generation

    func testWakeRefreshesWhenEnabledCachedDataIsTenMinutesOld() async {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let staleMetrics = UsageMetrics(
            service: .xai,
            weeklyLimit: UsageLimit(used: 1, total: 10, resetTime: now),
            lastUpdated: now.addingTimeInterval(-RefreshInterval.tenMinutes.seconds)
        )
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            hidden: [.codexCli],
            preload: [.xai: staleMetrics]
        )

        await manager.refreshAfterWakeIfNeeded(now: now)

        XCTAssertEqual(cursor.fetchCount, 1)
    }

    func testWakeDoesNotRefreshFreshOrManualOnlyData() async {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let freshMetrics = UsageMetrics(
            service: .xai,
            weeklyLimit: UsageLimit(used: 1, total: 10, resetTime: now),
            lastUpdated: now.addingTimeInterval(-RefreshInterval.tenMinutes.seconds + 1)
        )
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            hidden: [.codexCli],
            preload: [.xai: freshMetrics]
        )

        await manager.refreshAfterWakeIfNeeded(now: now)
        XCTAssertEqual(cursor.fetchCount, 0)

        manager.metrics[.xai] = UsageMetrics(
            service: .xai,
            weeklyLimit: freshMetrics.weeklyLimit,
            lastUpdated: now.addingTimeInterval(-RefreshInterval.tenMinutes.seconds)
        )
        manager.refreshInterval = .manual
        await manager.refreshAfterWakeIfNeeded(now: now)

        XCTAssertEqual(cursor.fetchCount, 0)
    }

    func testWakeIgnoresMissingMetricsForInaccessibleCodexAccounts() async {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let freshMetrics = UsageMetrics(
            service: .xai,
            weeklyLimit: UsageLimit(used: 1, total: 10, resetTime: now),
            lastUpdated: now
        )
        let codex = StubProvider(hasAccess: false, result: .success(MetricsFixtures.codexCli()))
        let cursor = StubProvider(hasAccess: true, result: .success(MetricsFixtures.cursor()))
        let (manager, _) = makeManager(
            codex: codex,
            cursor: cursor,
            preload: [.xai: freshMetrics]
        )

        await manager.refreshAfterWakeIfNeeded(now: now)

        XCTAssertEqual(cursor.fetchCount, 0)
    }
}
