import Combine
import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// Account quota snapshot deduplication and pseudonymity.
final class ICloudUsageQuotaSnapshotTests: ICloudUsageAggregationTestCase {
    func testSameAccountQuotaUsesLatestSnapshotInsteadOfSumming() throws {
        let old = quota(account: "acct-shared", used: 90, capturedAt: now.addingTimeInterval(-60))
        let latest = quota(account: "acct-shared", used: 12, capturedAt: now)
        let result = ICloudUsageAggregation.fold(
            devices: [device(firstDeviceID), device(secondDeviceID)],
            rollups: [
                rollup(firstDeviceID, quota: [old]),
                rollup(secondDeviceID, quota: [latest]),
            ],
            now: now
        )

        let snapshot = try XCTUnwrap(result.quotaSnapshots.first)
        XCTAssertEqual(result.quotaSnapshots.count, 1)
        XCTAssertEqual(snapshot.windows.first?.used, 12)
    }

    func testSameAccountQuotaUsesStableTieBreakForEqualTimestamps() throws {
        let lower = quota(account: "acct-shared", used: 12, capturedAt: now)
        let higher = quota(account: "acct-shared", used: 90, capturedAt: now)

        let forward = ICloudUsageAggregation.fold(
            devices: [device(firstDeviceID), device(secondDeviceID)],
            rollups: [
                rollup(firstDeviceID, quota: [lower]),
                rollup(secondDeviceID, quota: [higher]),
            ],
            now: now
        )
        let reverse = ICloudUsageAggregation.fold(
            devices: [device(firstDeviceID), device(secondDeviceID)],
            rollups: [
                rollup(secondDeviceID, quota: [higher]),
                rollup(firstDeviceID, quota: [lower]),
            ],
            now: now
        )

        XCTAssertEqual(try XCTUnwrap(forward.quotaSnapshots.first).windows.first?.used, 90)
        XCTAssertEqual(try XCTUnwrap(reverse.quotaSnapshots.first).windows.first?.used, 90)
    }

    func testDifferentLocalProfileIDsWithSameExternalIdentityDeduplicateQuota() throws {
        let first = providerSnapshot(
            accountID: UUID(),
            used: 90,
            capturedAt: now.addingTimeInterval(-60)
        )
        let second = providerSnapshot(accountID: UUID(), used: 12, capturedAt: now)
        let old = try XCTUnwrap(ICloudQuotaSnapshot(
            snapshot: first,
            externalAccountIdentity: "account-123"
        ))
        let latest = try XCTUnwrap(ICloudQuotaSnapshot(
            snapshot: second,
            externalAccountIdentity: "account-123"
        ))

        let result = ICloudUsageAggregation.fold(
            devices: [device(firstDeviceID), device(secondDeviceID)],
            rollups: [
                rollup(firstDeviceID, quota: [old]),
                rollup(secondDeviceID, quota: [latest]),
            ],
            now: now
        )

        XCTAssertEqual(result.quotaSnapshots.count, 1)
        XCTAssertEqual(result.quotaSnapshots.first?.windows.first?.used, 12)
        XCTAssertEqual(old.accountIdentity, latest.accountIdentity)
        XCTAssertTrue(old.accountIdentity.hasPrefix("v1:"))
        XCTAssertEqual(old.accountIdentity.count, 67)
        XCTAssertFalse(old.accountIdentity.contains("account-123"))
    }

    func testQuotaPseudonymIsProviderScoped() throws {
        let codex = try XCTUnwrap(ICloudQuotaSnapshot(
            snapshot: providerSnapshot(accountID: UUID(), used: 12, capturedAt: now),
            externalAccountIdentity: "shared-provider-id"
        ))
        let claude = try XCTUnwrap(ICloudQuotaSnapshot(
            snapshot: providerSnapshot(
                accountID: UUID(),
                used: 12,
                capturedAt: now,
                provider: .claudeCode
            ),
            externalAccountIdentity: "shared-provider-id"
        ))

        XCTAssertNotEqual(codex.accountIdentity, claude.accountIdentity)
    }

    func testQuotaSnapshotWithoutExternalIdentityIsNotPublishable() {
        let snapshot = providerSnapshot(accountID: UUID(), used: 12, capturedAt: now)

        XCTAssertNil(ICloudQuotaSnapshot(snapshot: snapshot, externalAccountIdentity: nil))
    }
}
