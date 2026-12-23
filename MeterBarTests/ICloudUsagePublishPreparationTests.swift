import Combine
import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// Nothing reaches the repository before legacy rows are prepared.
final class ICloudUsagePublishPreparationTests: ICloudUsageAggregationTestCase {
    @MainActor
    func testFirstOptInPreparesLegacyDailyRowsBeforePublishing() async throws {
        let repository = RepositorySpy()
        let settings = ICloudUsageSettingsStore(userDefaults: isolatedDefaults())
        settings.setEnabled(true)
        let legacySummary = summary(dailyUsage: [try legacyDailyUsage()])
        let authoritativeSummary = summary(dailyUsage: [
            DailyTokenUsage(
                date: day,
                provider: .codexCli,
                inputTokens: 42,
                outputTokens: 0,
                cacheCreationTokens: 7,
                cacheReadTokens: 0,
                estimatedCostUSD: 1
            ),
        ])
        var preparationCount = 0
        let service = ICloudUsageAggregationService(
            settings: settings,
            repository: repository,
            prepareLocalSummary: { candidate in
                preparationCount += 1
                XCTAssertFalse(candidate?.hasAuthoritativeDailyCacheCreationTokens ?? true)
                return .completed(authoritativeSummary)
            }
        )

        await service.sync(localSummary: legacySummary, quotaSnapshots: [])

        let published = await repository.synchronizedRollups
        XCTAssertEqual(preparationCount, 1)
        XCTAssertEqual(published.first?.cacheCreationTokens, 7)
    }

    @MainActor
    func testLegacyDailyRowsAreNotPublishedWhenPreparationCannotComplete() async throws {
        let repository = RepositorySpy()
        let settings = ICloudUsageSettingsStore(userDefaults: isolatedDefaults())
        settings.setEnabled(true)
        let legacySummary = summary(dailyUsage: [try legacyDailyUsage()])
        let service = ICloudUsageAggregationService(
            settings: settings,
            repository: repository,
            prepareLocalSummary: { _ in .failed }
        )

        await service.sync(localSummary: legacySummary, quotaSnapshots: [])

        let callCount = await repository.callCount
        XCTAssertEqual(callCount, 0)
        XCTAssertNotNil(service.lastError)
    }

    @MainActor
    func testNilSummaryRequiresCompletedPreparationBeforeRepositoryAccess() async {
        let repository = RepositorySpy()
        let settings = ICloudUsageSettingsStore(userDefaults: isolatedDefaults())
        settings.setEnabled(true)
        var preparationCount = 0
        let service = ICloudUsageAggregationService(
            settings: settings,
            repository: repository,
            prepareLocalSummary: { candidate in
                preparationCount += 1
                XCTAssertNil(candidate)
                return .completed(self.summary())
            }
        )

        await service.sync(localSummary: nil, quotaSnapshots: [])

        let callCount = await repository.callCount
        XCTAssertEqual(preparationCount, 1)
        XCTAssertEqual(callCount, 1)
    }

    @MainActor
    func testSummaryWithoutDailyRowsRequiresCompletedPreparation() async {
        let repository = RepositorySpy()
        let settings = ICloudUsageSettingsStore(userDefaults: isolatedDefaults())
        settings.setEnabled(true)
        let missingDailyCoverage = summary(dailyUsage: [])
        var preparationCount = 0
        let service = ICloudUsageAggregationService(
            settings: settings,
            repository: repository,
            prepareLocalSummary: { candidate in
                preparationCount += 1
                XCTAssertEqual(candidate?.dailyUsage.isEmpty, true)
                return .completed(self.summary())
            }
        )

        await service.sync(localSummary: missingDailyCoverage, quotaSnapshots: [])

        let callCount = await repository.callCount
        XCTAssertEqual(preparationCount, 1)
        XCTAssertEqual(callCount, 1)
    }

    @MainActor
    func testFailedPreparationMakesZeroRepositoryCalls() async {
        await assertPreparationDoesNotPublish(.failed)
    }

    @MainActor
    func testSkippedPreparationMakesZeroRepositoryCalls() async {
        await assertPreparationDoesNotPublish(.skipped)
    }

    @MainActor
    func testPartialPreparationMakesZeroRepositoryCalls() async {
        await assertPreparationDoesNotPublish(.partial)
    }

    @MainActor
    func testPartialPreparationCannotPublishOnLaterLifecycleSync() async {
        let repository = RepositorySpy()
        let settings = ICloudUsageSettingsStore(userDefaults: isolatedDefaults())
        settings.setEnabled(true)
        let tracker = CostTracker(demoMode: true)
        let partialSummary = summary()
        var preparationCount = 0
        let service = ICloudUsageAggregationService(
            settings: settings,
            repository: repository,
            prepareLocalSummary: { _ in
                preparationCount += 1
                if preparationCount == 1 {
                    tracker.apply(
                        CostSummaryBuilder.CostSummaryScan(
                            summary: partialSummary,
                            deferredProviders: [.claude]
                        )
                    )
                }
                return .partial
            }
        )

        await service.sync(localSummary: nil, quotaSnapshots: [])
        await service.sync(localSummary: tracker.costSummary, quotaSnapshots: [])

        let callCount = await repository.callCount
        XCTAssertEqual(preparationCount, 2)
        XCTAssertEqual(callCount, 0)
        XCTAssertEqual(tracker.costSummary?.totalTokens, partialSummary.totalTokens)
    }

    @MainActor
    func testCompletedEmptyScanDoesNotPrepareAgainOnLaterLifecycleSync() async {
        let repository = RepositorySpy()
        let settings = ICloudUsageSettingsStore(userDefaults: isolatedDefaults())
        settings.setEnabled(true)
        let tracker = CostTracker(demoMode: true)
        let emptySummary = CostSummary(
            costs: [],
            totalCostUSD: 0,
            totalTokens: 0,
            periodDays: 30,
            dailyUsage: []
        )
        var preparationCount = 0
        let service = ICloudUsageAggregationService(
            settings: settings,
            repository: repository,
            prepareLocalSummary: { _ in
                preparationCount += 1
                tracker.apply(CostSummaryBuilder.CostSummaryScan(summary: emptySummary))
                guard let prepared = tracker.costSummary else { return .failed }
                return .completed(prepared)
            }
        )

        await service.sync(localSummary: nil, quotaSnapshots: [])
        await service.sync(localSummary: tracker.costSummary, quotaSnapshots: [])

        let callCount = await repository.callCount
        let published = await repository.synchronizedRollups
        XCTAssertEqual(preparationCount, 1)
        XCTAssertEqual(callCount, 2)
        XCTAssertTrue(published.isEmpty)
    }

    @MainActor
    func testDisablingDuringSuspendedPreparationMakesZeroRepositoryCalls() async {
        let repository = RepositorySpy()
        let settings = ICloudUsageSettingsStore(userDefaults: isolatedDefaults())
        settings.setEnabled(true)
        let preparationStarted = expectation(description: "preparation suspended")
        let gate = SuspendedPreparationGate()
        let service = ICloudUsageAggregationService(
            settings: settings,
            repository: repository,
            prepareLocalSummary: { _ in
                preparationStarted.fulfill()
                await gate.wait()
                return .completed(self.summary())
            }
        )

        let syncTask = Task {
            await service.sync(localSummary: nil, quotaSnapshots: [])
        }
        await fulfillment(of: [preparationStarted], timeout: 1)
        settings.setEnabled(false)
        await gate.resume()
        await syncTask.value

        let callCount = await repository.callCount
        XCTAssertEqual(callCount, 0)
    }

    private func legacyDailyUsage() throws -> DailyTokenUsage {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        return try decoder.decode(
            DailyTokenUsage.self,
            from: encoder.encode(
                LegacyDailyUsageWire(
                    date: day,
                    provider: .codexCli,
                    inputTokens: 42,
                    outputTokens: 0,
                    cacheReadTokens: 0,
                    estimatedCostUSD: 1
                )
            )
        )
    }

    @MainActor
    private func assertPreparationDoesNotPublish(
        _ result: ICloudUsageSummaryPreparationResult
    ) async {
        let repository = RepositorySpy()
        let settings = ICloudUsageSettingsStore(userDefaults: isolatedDefaults())
        settings.setEnabled(true)
        let service = ICloudUsageAggregationService(
            settings: settings,
            repository: repository,
            prepareLocalSummary: { _ in result }
        )

        await service.sync(localSummary: nil, quotaSnapshots: [])

        let callCount = await repository.callCount
        XCTAssertEqual(callCount, 0)
    }
}

private struct LegacyDailyUsageWire: Encodable {
    let date: Date
    let provider: ServiceType
    let inputTokens: Int
    let outputTokens: Int
    let cacheReadTokens: Int
    let estimatedCostUSD: Double
}

private actor SuspendedPreparationGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func resume() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}
