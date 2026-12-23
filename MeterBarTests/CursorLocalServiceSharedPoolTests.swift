import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// The shared weekly pool reported by GetSandUsageStatus.
final class CursorLocalServiceSharedPoolTests: CursorLocalServiceTestCase {
    private func decodeSand(_ json: String) throws -> CursorSandUsageStatusResponse {
        try JSONDecoder().decode(CursorSandUsageStatusResponse.self, from: Data(json.utf8))
    }

    private func decodePlan(_ json: String) throws -> CursorPlanInfoResponse {
        try JSONDecoder().decode(CursorPlanInfoResponse.self, from: Data(json.utf8))
    }

    private let sandLiveKeysJSON = """
    {
      "currentPeriodStart": "2026-08-10T00:00:00.000Z",
      "nextResetTimestampUtc": "2026-08-17T00:00:00.000Z",
      "usagePercent": 18.5,
      "hasAvailableUsage": true,
      "hasNonZeroIncludedLimit": true
    }
    """

    // MARK: - Shared weekly pool (GetSandUsageStatus)

    func testSandUsageStatusDecodesLiveKeySet() throws {
        let status = try decodeSand(sandLiveKeysJSON)

        XCTAssertEqual(status.currentPeriodStart, "2026-08-10T00:00:00.000Z")
        XCTAssertEqual(status.nextResetTimestampUtc, "2026-08-17T00:00:00.000Z")
        XCTAssertEqual(status.usagePercent, 18.5)
        XCTAssertEqual(status.hasAvailableUsage, true)
        XCTAssertEqual(status.hasNonZeroIncludedLimit, true)
    }

    func testMapSummaryKeepsLegacyMonthlyPoolsBesideTheSharedWeeklyPool() throws {
        let summary = """
        {
          "billingCycleStart": "2026-08-01T00:00:00Z",
          "billingCycleEnd": "2026-09-01T00:00:00Z",
          "individualUsage": {
            "plan": { "autoPercentUsed": 4, "apiPercentUsed": 64 },
            "onDemand": { "used": 2, "limit": 10, "enabled": true }
          }
        }
        """
        let sand = """
        {
          "currentPeriodStart": "2026-08-10T00:00:00Z",
          "nextResetTimestampUtc": "2026-08-17T00:00:00Z",
          "usagePercent": 18.5,
          "hasAvailableUsage": true,
          "hasNonZeroIncludedLimit": true
        }
        """
        let metrics = CursorUsageParser.metrics(
            try decodeSummary(summary),
            sandStatus: try decodeSand(sand)
        )

        // The sand pool is the one weekly gauge; the legacy monthly Cursor
        // pools ride along as labelled extra rows, never as session/weekly.
        XCTAssertNil(metrics.sessionLimit)
        XCTAssertEqual(metrics.codeReviewLimit?.used, 2)
        let weekly = try XCTUnwrap(metrics.weeklyLimit)
        XCTAssertEqual(weekly.used, 18.5)
        XCTAssertEqual(weekly.total, ServiceType.xaiPercentPoolTotal)
        XCTAssertEqual(weekly.periodKind, .weekly)
        XCTAssertEqual(weekly.isEstimated, false)
        XCTAssertEqual(weekly.resetTime, FlexibleISO8601.date(from: "2026-08-17T00:00:00Z"))
        XCTAssertEqual(weekly.windowSeconds, 7 * 24 * 3_600)

        XCTAssertEqual(metrics.additionalLimits.count, 2)
        let models = try XCTUnwrap(metrics.additionalLimits.first)
        let other = try XCTUnwrap(metrics.additionalLimits.last)
        XCTAssertEqual(models.used, 4)
        XCTAssertEqual(other.used, 64)
        XCTAssertEqual(ServiceType.xai.additionalQuotaTitleKey(for: models), .cursorModels)
        XCTAssertEqual(ServiceType.xai.additionalQuotaTitleKey(for: other), .otherModels)
    }

    /// Merged Cursor / SpaceXAI / X billing reports one weekly included pool
    /// on GetSandUsageStatus (`isUnified`). That pool is the Cursor card's
    /// bar. The usage-summary percent fields stay on the invoice cycle and
    /// must not keep drawing the old monthly Cursor Models / Other Models rows,
    /// and the same pool must not also draw a second gauge.
    func testUnifiedSandPoolReplacesMonthlyIncludedBars() throws {
        let summary = """
        {
          "billingCycleStart": "2026-10-01T00:00:00Z",
          "billingCycleEnd": "2026-11-01T00:00:00Z",
          "membershipType": "unified_ultra",
          "individualUsage": {
            "plan": { "autoPercentUsed": 0, "apiPercentUsed": 0 },
            "onDemand": { "used": 3, "limit": 20, "enabled": true }
          }
        }
        """
        let sand = """
        {
          "currentPeriodStart": "2026-10-16T10:47:06.910Z",
          "nextResetTimestampUtc": "2026-10-23T10:47:06.910Z",
          "usagePercent": 15.465294701687878,
          "hasAvailableUsage": true,
          "hasNonZeroIncludedLimit": true,
          "isUnified": true
        }
        """
        let metrics = CursorUsageParser.metrics(
            try decodeSummary(summary),
            sandStatus: try decodeSand(sand)
        )

        XCTAssertNil(metrics.sessionLimit)
        XCTAssertTrue(metrics.additionalLimits.isEmpty)
        let weekly = try XCTUnwrap(metrics.weeklyLimit)
        XCTAssertEqual(weekly.used, 15.465294701687878)
        XCTAssertEqual(weekly.total, ServiceType.xaiPercentPoolTotal)
        XCTAssertEqual(weekly.periodKind, .weekly)
        XCTAssertEqual(weekly.resetTime, FlexibleISO8601.date(from: "2026-10-23T10:47:06.910Z"))
        let start = try XCTUnwrap(FlexibleISO8601.date(from: "2026-10-16T10:47:06.910Z"))
        let end = try XCTUnwrap(weekly.resetTime)
        XCTAssertEqual(weekly.windowSeconds, end.timeIntervalSince(start))
        XCTAssertEqual(metrics.codeReviewLimit?.used, 3)
        XCTAssertEqual(metrics.codeReviewLimit?.resetTime, FlexibleISO8601.date(from: "2026-11-01T00:00:00Z"))
        XCTAssertEqual(
            ServiceType.xai.weeklyQuotaTitleKey(
                limitTotal: weekly.total,
                periodKind: weekly.periodKind
            ),
            .weekly
        )
    }

    /// A weekly plan period is enough on its own. Sand does not also have to
    /// set `isUnified` before its pool replaces the invoice-cycle bars.
    func testWeeklyPlanPeriodUsesSandPoolWithoutUnifiedFlag() throws {
        let summary = """
        {
          "billingCycleEnd": "2026-11-01T00:00:00Z",
          "individualUsage": {
            "plan": { "autoPercentUsed": 0, "apiPercentUsed": 0 }
          }
        }
        """
        let sand = """
        {
          "currentPeriodStart": "2026-10-16T10:47:06.910Z",
          "nextResetTimestampUtc": "2026-10-23T10:47:06.910Z",
          "usagePercent": 15.5,
          "hasNonZeroIncludedLimit": true
        }
        """
        let plan = """
        {
          "planInfo": { "includedUsagePeriod": "INCLUDED_USAGE_PERIOD_WEEKLY" }
        }
        """
        let metrics = CursorUsageParser.metrics(
            try decodeSummary(summary),
            sandStatus: try decodeSand(sand),
            planInfo: try decodePlan(plan)
        )

        XCTAssertNil(metrics.sessionLimit)
        XCTAssertEqual(metrics.weeklyLimit?.used, 15.5)
        XCTAssertEqual(metrics.weeklyLimit?.periodKind, .weekly)
        XCTAssertEqual(metrics.weeklyLimit?.resetTime, FlexibleISO8601.date(from: "2026-10-23T10:47:06.910Z"))
        XCTAssertTrue(metrics.additionalLimits.isEmpty)
    }

    /// `isMerged` is the billing-account flag. The included pool stays on the
    /// invoice cycle until the plan period is weekly or sand says `isUnified`.
    func testMergedFlagAloneKeepsMonthlyIncludedBars() throws {
        let summary = """
        {
          "billingCycleStart": "2026-10-01T00:00:00Z",
          "billingCycleEnd": "2026-11-01T00:00:00Z",
          "individualUsage": {
            "plan": { "autoPercentUsed": 4, "apiPercentUsed": 64 }
          }
        }
        """
        let sand = """
        {
          "currentPeriodStart": "2026-08-10T00:00:00Z",
          "nextResetTimestampUtc": "2026-08-17T00:00:00Z",
          "usagePercent": 18.5,
          "hasNonZeroIncludedLimit": true
        }
        """
        let plan = """
        {
          "isMerged": true,
          "planInfo": {
            "planName": "Ultra",
            "includedUsagePeriod": "INCLUDED_USAGE_PERIOD_MONTHLY"
          }
        }
        """
        let metrics = CursorUsageParser.metrics(
            try decodeSummary(summary),
            sandStatus: try decodeSand(sand),
            planInfo: try decodePlan(plan)
        )

        // The sand pool is the weekly gauge; the monthly invoice pools stay
        // as labelled rows on the invoice cycle.
        XCTAssertNil(metrics.sessionLimit)
        XCTAssertEqual(metrics.weeklyLimit?.used, 18.5)
        XCTAssertEqual(metrics.weeklyLimit?.periodKind, .weekly)
        XCTAssertEqual(metrics.additionalLimits.count, 2)
        let models = try XCTUnwrap(metrics.additionalLimits.first)
        let other = try XCTUnwrap(metrics.additionalLimits.last)
        XCTAssertEqual(models.used, 4)
        XCTAssertEqual(models.periodKind, .monthly)
        XCTAssertEqual(models.resetTime, FlexibleISO8601.date(from: "2026-11-01T00:00:00Z"))
        XCTAssertEqual(other.used, 64)
        XCTAssertEqual(other.periodKind, .monthly)
        XCTAssertEqual(ServiceType.xai.additionalQuotaTitleKey(for: other), .otherModels)
    }

    /// Sand reported unified billing but no usable percent. There is no weekly
    /// pool to draw, and no plan reset to move the invoice bars onto.
    func testUnifiedFlagWithoutSandPoolKeepsMonthlyIncludedBars() throws {
        let summary = """
        {
          "billingCycleEnd": "2026-11-01T00:00:00Z",
          "individualUsage": {
            "plan": { "autoPercentUsed": 0, "apiPercentUsed": 0 }
          }
        }
        """
        let sand = """
        {
          "isUnified": true,
          "hasNonZeroIncludedLimit": true
        }
        """
        let metrics = CursorUsageParser.metrics(
            try decodeSummary(summary),
            sandStatus: try decodeSand(sand)
        )

        XCTAssertEqual(metrics.additionalLimits.first?.used, 0)
        XCTAssertEqual(metrics.additionalLimits.first?.periodKind, .monthly)
        XCTAssertEqual(metrics.weeklyLimit?.periodKind, .monthly)
        XCTAssertEqual(metrics.weeklyLimit?.resetTime, FlexibleISO8601.date(from: "2026-11-01T00:00:00Z"))
        XCTAssertEqual(metrics.additionalLimits.count, 2)
    }

    /// The plan says the included pool is weekly, but sand did not map. Keep
    /// the usage-summary percents and point them at the plan reset. Do not
    /// invent a 7-day window from the invoice cycle.
    func testWeeklyPlanWithoutSandPoolRetargetsIncludedBars() throws {
        let summary = """
        {
          "billingCycleStart": "2026-10-01T00:00:00Z",
          "billingCycleEnd": "2026-11-01T00:00:00Z",
          "individualUsage": {
            "plan": { "autoPercentUsed": 4, "apiPercentUsed": 64 },
            "onDemand": { "used": 2, "limit": 10, "enabled": true }
          }
        }
        """
        let plan = """
        {
          "planInfo": {
            "planName": "Ultra",
            "includedUsagePeriod": "INCLUDED_USAGE_PERIOD_WEEKLY",
            "includedUsageResetsAt": "1792752426910"
          }
        }
        """
        let metrics = CursorUsageParser.metrics(
            try decodeSummary(summary),
            planInfo: try decodePlan(plan)
        )
        let reset = Date(timeIntervalSince1970: Double(1_792_752_426_910) / 1000)

        // One weekly gauge: the binding (higher) of the two summary percents.
        XCTAssertNil(metrics.sessionLimit)
        XCTAssertEqual(metrics.weeklyLimit?.used, 64)
        XCTAssertEqual(metrics.weeklyLimit?.periodKind, .weekly)
        XCTAssertEqual(metrics.weeklyLimit?.resetTime, reset)
        XCTAssertNil(metrics.weeklyLimit?.windowSeconds)
        XCTAssertEqual(metrics.codeReviewLimit?.resetTime, FlexibleISO8601.date(from: "2026-11-01T00:00:00Z"))
        XCTAssertNotNil(metrics.codeReviewLimit?.windowSeconds)
        XCTAssertTrue(metrics.additionalLimits.isEmpty)
    }

    func testPlanInfoDecodesStringMillisecondReset() throws {
        let plan = """
        {
          "planInfo": {
            "planName": "Ultra",
            "includedUsagePeriod": "included_usage_period_weekly",
            "includedUsageResetsAt": "1792752426910"
          },
          "isMerged": true
        }
        """
        let decoded = try decodePlan(plan)

        XCTAssertEqual(decoded.isMerged, true)
        XCTAssertEqual(decoded.planInfo?.planName, "Ultra")
        XCTAssertEqual(decoded.planInfo?.isWeeklyIncluded, true)
        XCTAssertEqual(
            decoded.planInfo?.includedUsageResetsAt,
            Date(timeIntervalSince1970: Double(1_792_752_426_910) / 1000)
        )
    }

    func testPlanInfoDecodesNumericSecondResetAndMonthlyPeriod() throws {
        let plan = """
        {
          "planInfo": {
            "includedUsagePeriod": "INCLUDED_USAGE_PERIOD_MONTHLY",
            "includedUsageResetsAt": 1792752426
          }
        }
        """
        let decoded = try decodePlan(plan)

        XCTAssertEqual(decoded.planInfo?.isWeeklyIncluded, false)
        XCTAssertEqual(
            decoded.planInfo?.includedUsageResetsAt,
            Date(timeIntervalSince1970: 1_792_752_426)
        )
    }

    func testMembershipPrefersNonEmptyPlanName() throws {
        let named = #"{ "planInfo": { "planName": " Ultra " } }"#
        XCTAssertEqual(
            CursorUsageParser.membershipType(summary: "unified_ultra", planInfo: try decodePlan(named)),
            "Ultra"
        )

        let blank = #"{ "planInfo": { "planName": "  " } }"#
        XCTAssertEqual(
            CursorUsageParser.membershipType(summary: "unified_ultra", planInfo: try decodePlan(blank)),
            "unified_ultra"
        )
    }

    func testMapSandOmitsWindowWhenPeriodStartMissing() throws {
        let summary = #"{ "individualUsage": { "plan": { "autoPercentUsed": 4, "apiPercentUsed": 64 } } }"#
        let sand = """
        {
          "nextResetTimestampUtc": "2026-08-17T00:00:00Z",
          "usagePercent": 12,
          "hasNonZeroIncludedLimit": true
        }
        """
        let metrics = CursorUsageParser.metrics(
            try decodeSummary(summary),
            sandStatus: try decodeSand(sand)
        )
        let grokBot = try XCTUnwrap(metrics.weeklyLimit)
        XCTAssertEqual(grokBot.resetTime, FlexibleISO8601.date(from: "2026-08-17T00:00:00Z"))
        XCTAssertNil(grokBot.windowSeconds, "Start missing must not invent a 7-day window")
    }

    func testMapSandOmitsWindowWhenDurationIsNotPositive() throws {
        let summary = #"{ "individualUsage": { "plan": { "autoPercentUsed": 4, "apiPercentUsed": 64 } } }"#
        let equal = """
        {
          "currentPeriodStart": "2026-08-17T00:00:00Z",
          "nextResetTimestampUtc": "2026-08-17T00:00:00Z",
          "usagePercent": 12,
          "hasNonZeroIncludedLimit": true
        }
        """
        let inverted = """
        {
          "currentPeriodStart": "2026-08-17T00:00:00Z",
          "nextResetTimestampUtc": "2026-08-10T00:00:00Z",
          "usagePercent": 12,
          "hasNonZeroIncludedLimit": true
        }
        """

        for sand in [equal, inverted] {
            let metrics = CursorUsageParser.metrics(
                try decodeSummary(summary),
                sandStatus: try decodeSand(sand)
            )
            let grokBot = try XCTUnwrap(metrics.weeklyLimit)
            XCTAssertNil(grokBot.windowSeconds)
        }
    }

    func testMapSandOmitsBarWhenUsagePercentIsOutOfRange() throws {
        // Issue #536 site 4 (speculative hardening): a negative or >100 percent
        // must not render at all rather than clamp into a plausible-looking bar.
        for outOfRange in [-25.0, 150.0] {
            let sand = """
            {
              "usagePercent": \(outOfRange),
              "hasNonZeroIncludedLimit": true
            }
            """
            XCTAssertNil(CursorUsageParser.mapSandUsage(try decodeSand(sand)))
        }
    }

    func testMapSandOmitsBarWhenUsagePercentMissing() throws {
        let summary = #"{ "individualUsage": { "plan": { "autoPercentUsed": 4, "apiPercentUsed": 64 } } }"#
        let sand = """
        {
          "currentPeriodStart": "2026-08-10T00:00:00Z",
          "nextResetTimestampUtc": "2026-08-17T00:00:00Z",
          "hasNonZeroIncludedLimit": true
        }
        """
        let metrics = CursorUsageParser.metrics(
            try decodeSummary(summary),
            sandStatus: try decodeSand(sand)
        )
        XCTAssertEqual(metrics.additionalLimits.count, 2)
        XCTAssertEqual(metrics.additionalLimits.first?.used, 4)
        XCTAssertEqual(metrics.weeklyLimit?.used, 4)
    }

    func testMapSandOmitsBarWhenUsesPooledEnterpriseAllowance() throws {
        let summary = #"{ "individualUsage": { "plan": { "autoPercentUsed": 4, "apiPercentUsed": 64 } } }"#
        let sand = """
        {
          "usagePercent": 40,
          "hasNonZeroIncludedLimit": true,
          "usesPooledEnterpriseAllowance": true
        }
        """
        let metrics = CursorUsageParser.metrics(
            try decodeSummary(summary),
            sandStatus: try decodeSand(sand)
        )
        XCTAssertEqual(metrics.additionalLimits.count, 2)
    }

    func testMapSandOmitsPhantomZeroWhenIncludedLimitIsZero() throws {
        let summary = #"{ "individualUsage": { "plan": { "autoPercentUsed": 4, "apiPercentUsed": 64 } } }"#
        let sand = """
        {
          "usagePercent": 0,
          "hasNonZeroIncludedLimit": false
        }
        """
        let metrics = CursorUsageParser.metrics(
            try decodeSummary(summary),
            sandStatus: try decodeSand(sand)
        )
        XCTAssertEqual(metrics.weeklyLimit?.used, 4, "No sand bar; the roomiest legacy pool is the gauge")
        XCTAssertEqual(metrics.weeklyLimit?.periodKind, .monthly)
    }

    func testMapSandKeepsZeroPercentWhenIncludedLimitIsNonZero() throws {
        let summary = #"{ "individualUsage": { "plan": { "autoPercentUsed": 4, "apiPercentUsed": 64 } } }"#
        let sand = """
        {
          "usagePercent": 0,
          "hasNonZeroIncludedLimit": true
        }
        """
        let metrics = CursorUsageParser.metrics(
            try decodeSummary(summary),
            sandStatus: try decodeSand(sand)
        )
        let grokBot = try XCTUnwrap(metrics.weeklyLimit)
        XCTAssertEqual(grokBot.used, 0)
        XCTAssertEqual(grokBot.total, 100)
        XCTAssertEqual(grokBot.periodKind, .weekly)
    }

    func testAiserverHeadersCarryBearerAndConnectContract() {
        let headers = CursorLocalService.aiserverHeaders(token: "dummy-token")

        XCTAssertEqual(headers["Authorization"], "Bearer dummy-token")
        XCTAssertEqual(headers["Connect-Protocol-Version"], "1")
        XCTAssertEqual(headers["Content-Type"], "application/json")
        XCTAssertEqual(headers["x-cursor-client-type"], "ide")
        XCTAssertFalse((headers["Authorization"] ?? "").contains("cursorAuth"))
    }
}
