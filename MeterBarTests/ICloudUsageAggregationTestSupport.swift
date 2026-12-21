import Combine
import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// Fixtures shared by the `ICloudUsageAggregation` test classes.
class ICloudUsageAggregationTestCase: XCTestCase {
    let firstDeviceID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))

    let secondDeviceID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2))

    let day = Date(timeIntervalSince1970: 1_799_971_200)

    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func isolatedDefaults() -> UserDefaults {
        let name = "ICloudUsageAggregationTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name) ?? UserDefaults()
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    func device(_ id: UUID, name: String = "Mac") -> ICloudUsageDevice {
        ICloudUsageDevice(id: id, name: name, lastSeenAt: now)
    }

    func quota(account: String, used: Double, capturedAt: Date) -> ICloudQuotaSnapshot {
        ICloudQuotaSnapshot(
            provider: .codexCli,
            accountIdentity: account,
            capturedAt: capturedAt,
            windows: [ICloudQuotaWindow(kind: "weekly", used: used, total: 100, resetAt: nil)]
        )
    }

    func providerSnapshot(
        accountID: UUID,
        used: Double,
        capturedAt: Date,
        provider: ServiceType = .codexCli
    ) -> ProviderSnapshot {
        ProviderSnapshot(
            id: "\(provider.rawValue)-\(accountID.uuidString)",
            title: provider.displayName,
            service: provider,
            updatedAt: capturedAt,
            limits: [
                SnapshotLimit(
                    id: "weekly",
                    kind: .weekly,
                    title: "Weekly",
                    usageLimit: UsageLimit(used: used, total: 100, resetTime: nil)
                )
            ],
            emptyDetail: "",
            extraUsage: nil,
            resetCreditsAvailable: nil,
            accountID: accountID
        )
    }

    func rollup(
        _ deviceID: UUID,
        day: Date? = nil,
        input: Int = 0,
        output: Int = 0,
        cost: Double = 0,
        quota: [ICloudQuotaSnapshot] = [],
        updatedAt: Date? = nil
    ) -> ICloudDailyUsageRollup {
        ICloudDailyUsageRollup(
            deviceID: deviceID,
            provider: .codexCli,
            day: day ?? self.day,
            inputTokens: input,
            outputTokens: output,
            cacheReadTokens: 0,
            estimatedCostUSD: cost,
            quotaSnapshots: quota,
            updatedAt: updatedAt ?? now
        )
    }

    func summary(dailyUsage: [DailyTokenUsage]? = nil) -> CostSummary {
        CostSummary(
            costs: [],
            totalCostUSD: 1,
            totalTokens: 42,
            periodDays: 30,
            dailyUsage: dailyUsage ?? [
                DailyTokenUsage(
                    date: day,
                    provider: .codexCli,
                    inputTokens: 42,
                    outputTokens: 0,
                    cacheReadTokens: 0,
                    estimatedCostUSD: 1
                )
            ]
        )
    }

    enum TestError: Error { case unavailable }
}

actor RepositorySpy: ICloudUsageRepository {
    private(set) var callCount = 0
    private(set) var synchronizedRollups: [ICloudDailyUsageRollup] = []
    let error: Error?

    init(error: Error? = nil) {
        self.error = error
    }

    func synchronize(device: ICloudUsageDevice, rollups: [ICloudDailyUsageRollup]) async throws
        -> ICloudUsageRepositorySnapshot {
        callCount += 1
        synchronizedRollups = rollups
        if let error { throw error }
        return ICloudUsageRepositorySnapshot(devices: [device], rollups: rollups)
    }

    func removeDevice(id: UUID) async throws {
        callCount += 1
        if let error { throw error }
    }
}
