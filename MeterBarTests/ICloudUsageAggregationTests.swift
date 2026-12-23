import Combine
import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

final class ICloudUsageAggregationTests: ICloudUsageAggregationTestCase {
    func testFoldSumsDailyUsageAcrossDevices() {
        let result = ICloudUsageAggregation.fold(
            devices: [device(firstDeviceID, name: "Studio"), device(secondDeviceID, name: "Laptop")],
            rollups: [
                rollup(firstDeviceID, input: 100, output: 20, cost: 1.25),
                rollup(secondDeviceID, input: 40, output: 10, cost: 0.75),
            ],
            now: now
        )

        XCTAssertEqual(result.totalTokens, 170)
        XCTAssertEqual(result.totalCostUSD, 2, accuracy: 0.000_001)
        XCTAssertEqual(result.contributingDeviceIDs, [firstDeviceID, secondDeviceID])
        XCTAssertEqual(result.costSummary.dailyUsage.count, 1)
    }

    /// A poisoned rollup can arrive from another Mac — a peer on an older
    /// build, a buggy fork, or a corrupted zone — carrying a token count at
    /// (or near) the `Int` bound. Before issue #541, folding two such rows
    /// together, or folding one against an ordinary row, trapped in
    /// `ICloudDailyUsageRollup.totalTokens` or in `ICloudUsageAggregation`'s
    /// own summation. The fold must survive and produce a summary the
    /// dashboard can still render, not crash the app that receives it.
    func testFoldSurvivesAPoisonedRollupCarryingNearIntMaxTokenCounts() {
        let poisoned = rollup(firstDeviceID, input: Int.max, output: Int.max, cost: 1)
        let ordinary = rollup(secondDeviceID, input: 100, output: 20, cost: 0.5)

        let result = ICloudUsageAggregation.fold(
            devices: [device(firstDeviceID, name: "Poisoned"), device(secondDeviceID, name: "Laptop")],
            rollups: [poisoned, ordinary],
            now: now
        )

        // Saturates rather than traps or silently wraps negative.
        XCTAssertEqual(result.totalTokens, Int.max)
        XCTAssertEqual(result.contributingDeviceIDs, [firstDeviceID, secondDeviceID])
    }

    /// The write side (`ICloudUsageRecordSchema.fields(for:)`) now clamps a
    /// rollup's token fields into a sane range before it ever reaches
    /// CloudKit, so a value this device publishes cannot itself poison a peer.
    func testEgressClampsBothEndsOfEveryTokenField() throws {
        let hostile = rollup(firstDeviceID, input: Int.max, output: -5, cost: 1)

        let fields = try ICloudUsageRecordSchema.fields(for: hostile)

        XCTAssertEqual(fields["inputTokens"] as? Int, ICloudUsageRecordSchema.tokenFieldRange.upperBound)
        XCTAssertEqual(fields["outputTokens"] as? Int, 0)
    }

    func testOneMacRoundTripPreservesCacheCreationTokenParity() throws {
        let localCost = TokenCost(
            provider: .claudeCode,
            inputTokens: 100,
            outputTokens: 20,
            cacheCreationTokens: 30,
            cacheReadTokens: 40,
            estimatedCostUSD: 1.25,
            sessionCount: 1,
            periodStart: day,
            periodEnd: day
        )
        let localSummary = CostSummary(
            costs: [localCost],
            totalCostUSD: 1.25,
            totalTokens: localCost.totalTokens,
            periodDays: 1,
            dailyUsage: [
                DailyTokenUsage(
                    date: day,
                    provider: .claudeCode,
                    inputTokens: 100,
                    outputTokens: 20,
                    cacheCreationTokens: 30,
                    cacheReadTokens: 40,
                    estimatedCostUSD: 1.25
                )
            ]
        )

        let rollups = ICloudUsageAggregation.localRollups(
            deviceID: firstDeviceID,
            summary: localSummary,
            quotaSnapshots: [],
            now: now
        )
        let aggregate = ICloudUsageAggregation.fold(
            devices: [device(firstDeviceID)],
            rollups: rollups,
            now: now
        )
        let aggregateCost = try XCTUnwrap(aggregate.costSummary.costs.first)

        XCTAssertEqual(aggregateCost.cacheCreationTokens, localCost.cacheCreationTokens)
        XCTAssertEqual(aggregate.totalTokens, localSummary.totalTokens)
        XCTAssertEqual(aggregate.totalCostUSD, localSummary.totalCostUSD, accuracy: 0.000_001)
    }

    func testDemoOneMacRoundTripPreservesTokenProviderParity() {
        let calendar = Calendar(identifier: .gregorian)
        let providers = Set(ServiceType.allCases.filter(\.writesLocalTokenLogs))
        let localSummary = DemoData.costSummary(now: now, calendar: calendar).filtered(to: providers)
        let rollups = ICloudUsageAggregation.localRollups(
            deviceID: firstDeviceID,
            summary: localSummary,
            quotaSnapshots: [],
            now: now,
            calendar: calendar
        )
        let aggregate = ICloudUsageAggregation.fold(
            devices: [device(firstDeviceID)],
            rollups: rollups,
            now: now,
            calendar: calendar
        )

        XCTAssertEqual(aggregate.totalTokens, localSummary.totalTokens)
        XCTAssertEqual(aggregate.totalCostUSD, localSummary.totalCostUSD, accuracy: 0.000_001)
    }

    func testContributorsRespectSelectedWindowAndExcludeZeroRows() throws {
        let calendar = Calendar(identifier: .gregorian)
        let oldDay = try XCTUnwrap(calendar.date(byAdding: .day, value: -8, to: day))
        let recent = rollup(firstDeviceID, input: 10)
        let old = rollup(secondDeviceID, day: oldDay, input: 20)
        let zero = rollup(secondDeviceID)
        let aggregate = ICloudUsageAggregation.fold(
            devices: [device(firstDeviceID, name: "Studio"), device(secondDeviceID, name: "Laptop")],
            rollups: [recent, old, zero],
            now: now,
            calendar: calendar
        )
        let weekStart = try XCTUnwrap(calendar.date(byAdding: .day, value: -6, to: day))

        let contributors = aggregate.contributingDevices(
            for: .codexCli,
            startingAt: weekStart,
            now: now,
            calendar: calendar
        )

        XCTAssertEqual(contributors.map(\.id), [firstDeviceID])
    }

    func testCloudKitResultCollectorPropagatesPerRecordFailure() {
        let results: [String: Result<Int, Error>] = [
            "good": .success(1),
            "bad": .failure(TestError.unavailable),
        ]

        XCTAssertThrowsError(try CloudKitResultCollector.values(from: results))
    }

    func testRemovedDeviceAndItsRollupsDoNotContribute() {
        let result = ICloudUsageAggregation.fold(
            devices: [device(firstDeviceID)],
            rollups: [rollup(firstDeviceID, input: 10), rollup(secondDeviceID, input: 999)],
            now: now
        )

        XCTAssertEqual(result.totalTokens, 10)
        XCTAssertEqual(result.contributingDeviceIDs, [firstDeviceID])
    }

    func testLastWriterWinsForClockSkewedDuplicateKey() {
        let newest = rollup(firstDeviceID, input: 7, updatedAt: now.addingTimeInterval(120))
        let staleArrival = rollup(firstDeviceID, input: 900, updatedAt: now)

        let result = ICloudUsageAggregation.fold(
            devices: [device(firstDeviceID)],
            rollups: [newest, staleArrival],
            now: now
        )

        XCTAssertEqual(result.totalTokens, 7)
    }

    func testOfflineDeviceAgesOutOfActiveListWithoutLosingHistory() {
        let offline = ICloudUsageDevice(
            id: secondDeviceID,
            name: "Travel Mac",
            lastSeenAt: now.addingTimeInterval(-ICloudUsageAggregation.activeDeviceInterval - 1)
        )
        let result = ICloudUsageAggregation.fold(
            devices: [device(firstDeviceID), offline],
            rollups: [rollup(firstDeviceID, input: 10), rollup(secondDeviceID, input: 20)],
            now: now
        )

        XCTAssertEqual(result.activeDevices.map(\.id), [firstDeviceID])
        XCTAssertEqual(result.totalTokens, 30)
        XCTAssertEqual(result.devices.count, 2)
    }

    func testHistoryOutsideVisibleWindowDoesNotInflateDashboardTotals() throws {
        let calendar = Calendar(identifier: .gregorian)
        // `visibleDayCount` is `CostWindow.scanWindowDays` (31, issue #544), so
        // the oldest day still inside the window is 30 days back; one day
        // further than that is the first day genuinely outside it.
        let oldDay = try XCTUnwrap(
            calendar.date(byAdding: .day, value: -ICloudUsageAggregation.visibleDayCount, to: day)
        )
        let oldRollup = ICloudDailyUsageRollup(
            deviceID: firstDeviceID,
            provider: .codexCli,
            day: oldDay,
            inputTokens: 500,
            outputTokens: 0,
            cacheReadTokens: 0,
            estimatedCostUSD: 5,
            quotaSnapshots: [],
            updatedAt: now
        )
        let result = ICloudUsageAggregation.fold(
            devices: [device(firstDeviceID)],
            rollups: [rollup(firstDeviceID, input: 10), oldRollup],
            now: now,
            calendar: calendar
        )

        XCTAssertEqual(result.totalTokens, 10)
        XCTAssertEqual(result.rollups.count, 2)
    }

    /// `America/Santiago` springs forward *at* local midnight on 2026-09-06,
    /// so `startOfDay(now)` on that day is 01:00, not 00:00. Computing the
    /// `visibleDayCount`-day `visibleCutoff` by stepping back from that
    /// instant without re-normalizing every hop preserves 01:00 on the earlier
    /// day, pushing a rollup that is really inside the window outside the
    /// `>=` bound — underreporting the dashboard total by exactly the oldest
    /// visible day. The `Calendar(identifier: .gregorian)` fixture above (no
    /// explicit time zone) cannot reliably exercise this.
    func testVisibleWindowSurvivesTheSantiagoMidnightTransition() throws {
        var santiago = Calendar(identifier: .gregorian)
        santiago.timeZone = TimeZone(identifier: "America/Santiago") ?? .current
        let dstNow = ISO8601DateFormatter().date(from: "2026-09-06T13:00:00Z") ?? now

        func exactDay(_ year: Int, _ month: Int, _ day: Int) -> Date {
            var components = DateComponents()
            components.year = year
            components.month = month
            components.day = day
            let date = santiago.date(from: components) ?? dstNow
            return santiago.startOfDay(for: date)
        }

        XCTAssertEqual(santiago.component(.hour, from: exactDay(2026, 9, 6)), 1)

        let device = ICloudUsageDevice(id: firstDeviceID, name: "Studio", lastSeenAt: dstNow)
        // The (`visibleDayCount` - 1)th day back — the 30th, since
        // `visibleDayCount` is 31 (issue #544) — is the oldest day the window
        // still owes, exactly the boundary the bug drops first.
        let oldestVisibleDay = exactDay(2026, 8, 7)
        let recentRollup = ICloudDailyUsageRollup(
            deviceID: firstDeviceID,
            provider: .codexCli,
            day: exactDay(2026, 9, 6),
            inputTokens: 10,
            outputTokens: 0,
            cacheReadTokens: 0,
            estimatedCostUSD: 1,
            quotaSnapshots: [],
            updatedAt: dstNow
        )
        let oldestRollup = ICloudDailyUsageRollup(
            deviceID: firstDeviceID,
            provider: .codexCli,
            day: oldestVisibleDay,
            inputTokens: 20,
            outputTokens: 0,
            cacheReadTokens: 0,
            estimatedCostUSD: 2,
            quotaSnapshots: [],
            updatedAt: dstNow
        )

        let result = ICloudUsageAggregation.fold(
            devices: [device],
            rollups: [recentRollup, oldestRollup],
            now: dstNow,
            calendar: santiago
        )

        XCTAssertEqual(result.totalTokens, 30)
        XCTAssertEqual(result.totalCostUSD, 3, accuracy: 0.000_001)
    }

    /// The "All Macs" aggregate path folds straight into a `CostSummary` that
    /// `UsageDashboardView` swaps in for the local one wholesale, so it needs
    /// the same one-day margin the local scan does for Month-to-Date on the
    /// 31st of a 31-day month (issue #544) — otherwise "All Macs" drops the
    /// 1st for every Mac at once even though CloudKit retains far more than
    /// `visibleDayCount`. Companion to `CostWindowTests`'s local-path assertion
    /// of the same scenario.
    func testMonthToDateOnThe31stCoversTheFirstInTheAggregatePath() throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        let thirtyFirst = utc.date(from: DateComponents(year: 2026, month: 1, day: 31, hour: 12))!
        let firstOfMonth = utc.date(from: DateComponents(year: 2026, month: 1, day: 1))!

        let device = ICloudUsageDevice(id: firstDeviceID, name: "Studio", lastSeenAt: thirtyFirst)
        let firstRollup = ICloudDailyUsageRollup(
            deviceID: firstDeviceID,
            provider: .claudeCode,
            day: firstOfMonth,
            inputTokens: 100,
            outputTokens: 50,
            cacheReadTokens: 5,
            estimatedCostUSD: 2,
            quotaSnapshots: [],
            updatedAt: thirtyFirst
        )
        let lastRollup = ICloudDailyUsageRollup(
            deviceID: firstDeviceID,
            provider: .claudeCode,
            day: thirtyFirst,
            inputTokens: 10,
            outputTokens: 5,
            cacheReadTokens: 1,
            estimatedCostUSD: 1,
            quotaSnapshots: [],
            updatedAt: thirtyFirst
        )

        let result = ICloudUsageAggregation.fold(
            devices: [device],
            rollups: [firstRollup, lastRollup],
            now: thirtyFirst,
            calendar: utc
        )

        let window = result.costSummary.monthToDateCostWindow(now: thirtyFirst, calendar: utc)

        XCTAssertEqual(window.requestedDays, 31)
        XCTAssertFalse(window.isTruncated, "the aggregate path must cover the same span the local path does")
        XCTAssertEqual(window.totalCostUSD, 3, accuracy: 0.000_001, "the 1st must not read $0.00")
    }

    func testDeviceSchemaContainsOnlyReviewedFields() {
        let payload = ICloudUsageRecordSchema.fields(for: device(firstDeviceID, name: "Studio"))

        XCTAssertEqual(Set(payload.keys), ICloudUsageRecordSchema.deviceFieldNames)
    }

    func testSchemaContainsOnlyReviewedAggregateFields() throws {
        let source = rollup(firstDeviceID, input: 42, cost: 1.5)
        let payload = try ICloudUsageRecordSchema.fields(for: source)

        XCTAssertEqual(Set(payload.keys), ICloudUsageRecordSchema.rollupFieldNames)
        XCTAssertEqual(payload["cacheCreationTokens"] as? Int, 0)
        let encodedDay = try XCTUnwrap(payload["day"] as? String)
        XCTAssertEqual(ICloudUsageRecordSchema.date(fromDayString: encodedDay), source.day)
        XCTAssertFalse(payload.keys.contains { key in
            let forbiddenNames = [
                "rawLog", "credential", "accessToken", "refreshToken", "cookie", "path", "project", "session", "model",
            ]
            return forbiddenNames.contains {
                key.localizedCaseInsensitiveContains($0)
            }
        })
        let quotaData = try XCTUnwrap(payload["quotaSnapshots"] as? Data)
        let quotaObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: quotaData) as? [[String: Any]]
        )
        XCTAssertTrue(quotaObject.allSatisfy {
            Set($0.keys) == ["provider", "accountIdentity", "capturedAt", "windows"]
        })
    }

    func testCloudKitPayloadDoesNotContainRawProviderAccountIdentity() throws {
        let rawIdentity = "provider-account-secret-123"
        let snapshot = try XCTUnwrap(ICloudQuotaSnapshot(
            snapshot: providerSnapshot(accountID: UUID(), used: 12, capturedAt: now),
            externalAccountIdentity: rawIdentity
        ))
        let payload = try ICloudUsageRecordSchema.fields(
            for: rollup(firstDeviceID, quota: [snapshot])
        )
        let quotaData = try XCTUnwrap(payload["quotaSnapshots"] as? Data)
        let serialized = try XCTUnwrap(String(data: quotaData, encoding: .utf8))

        XCTAssertFalse(serialized.contains(rawIdentity))
        XCTAssertTrue(serialized.contains(snapshot.accountIdentity))
    }
}
