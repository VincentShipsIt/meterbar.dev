import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// Direct coverage for `CursorLocalService`'s pure slices — the summary →
/// `UsageMetrics` mapping and the JWT `sub` → userId extraction — neither of
/// which requires Cursor's SQLite DB or the dashboard API.
final class CursorLocalServiceTests: CursorLocalServiceTestCase {
    private func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func makeJWT(sub: String) -> String {
        let header = base64URL(Data(#"{"alg":"none"}"#.utf8))
        let body = base64URL(try! JSONSerialization.data(withJSONObject: ["sub": sub]))
        return "\(header).\(body).sig"
    }

    // MARK: - Summary mapping

    func testMapSummaryUsesPlanUsageForBillingCycleLimit() throws {
        // Current /api/usage-summary shape: the quota lives in `plan.limit`
        // with the grant broken out under `plan.breakdown`.
        let json = """
        {
          "billingCycleStart": "2026-07-01T00:00:00Z",
          "billingCycleEnd": "2026-08-01T00:00:00Z",
          "membershipType": "pro",
          "individualUsage": {
            "plan": {
              "used": 137,
              "limit": 750,
              "remaining": 613,
              "breakdown": { "included": 500, "bonus": 250, "total": 750 }
            },
            "onDemand": { "used": 4, "limit": 20, "enabled": true }
          }
        }
        """
        let metrics = CursorUsageParser.metrics(try decodeSummary(json))

        XCTAssertEqual(metrics.service, .xai)
        XCTAssertEqual(metrics.weeklyLimit?.used, 137)
        XCTAssertEqual(metrics.weeklyLimit?.total, 750)
        XCTAssertEqual(metrics.weeklyLimit?.isEstimated, false)
        XCTAssertEqual(metrics.weeklyLimit?.resetTime, FlexibleISO8601.date(from: "2026-08-01T00:00:00Z"))
        XCTAssertEqual(metrics.weeklyLimit?.windowSeconds, 31 * 24 * 3_600)
        XCTAssertEqual(metrics.codeReviewLimit?.used, 4)
        XCTAssertEqual(metrics.codeReviewLimit?.total, 20)
        XCTAssertEqual(metrics.codeReviewLimit?.isEstimated, false)
        XCTAssertEqual(metrics.codeReviewLimit?.windowSeconds, 31 * 24 * 3_600)
        XCTAssertNotNil(metrics.weeklyLimit?.pace(now: Date(timeIntervalSince1970: 1_783_036_800)))
        XCTAssertTrue(metrics.additionalLimits.isEmpty)
    }

    func testMapSummaryFallsBackToBreakdownTotalWhenPlanLimitAbsent() throws {
        let json = """
        {
          "individualUsage": {
            "plan": { "used": 60, "breakdown": { "included": 500, "bonus": 250, "total": 750 } }
          }
        }
        """
        let metrics = CursorUsageParser.metrics(try decodeSummary(json))
        XCTAssertEqual(metrics.weeklyLimit?.total, 750)
        XCTAssertEqual(metrics.weeklyLimit?.isEstimated, false)
    }

    func testMapSummaryDerivesBreakdownTotalFromIncludedAndBonus() throws {
        // `breakdown.total` omitted: included + bonus is still a server-provided
        // quota, so it must not fall through to the estimated default.
        let json = """
        {
          "individualUsage": {
            "plan": { "used": 60, "breakdown": { "included": 500, "bonus": 100 } }
          }
        }
        """
        let metrics = CursorUsageParser.metrics(try decodeSummary(json))
        XCTAssertEqual(metrics.weeklyLimit?.total, 600)
        XCTAssertEqual(metrics.weeklyLimit?.isEstimated, false)
    }

    func testMapSummaryIgnoresNonPositiveBreakdownParts() throws {
        // A negative or zeroed part is an absent grant, not a debit: summing it
        // would shrink the denominator below what the server actually granted.
        let json = """
        {
          "individualUsage": {
            "plan": { "used": 60, "breakdown": { "included": 500, "bonus": -100 } }
          }
        }
        """
        let metrics = CursorUsageParser.metrics(try decodeSummary(json))
        XCTAssertEqual(metrics.weeklyLimit?.total, 500)
        XCTAssertEqual(metrics.weeklyLimit?.isEstimated, false)
    }

    func testMapSummaryTreatsAllNonPositiveBreakdownPartsAsAbsent() throws {
        // Nothing positive left to sum, so the quota is unknown rather than a
        // zero or negative denominator.
        let json = """
        {
          "individualUsage": {
            "plan": { "used": 60, "breakdown": { "included": 0, "bonus": -100 } }
          }
        }
        """
        XCTAssertNil(CursorUsageParser.metrics(try decodeSummary(json)).weeklyLimit)
    }

    func testMapSummaryHonorsLegacyFlatPlanTotal() throws {
        // Older payloads exposed the grant as flat `included`/`bonus`/`total`.
        let json = """
        { "individualUsage": { "plan": { "used": 137, "included": 500, "bonus": 0, "total": 500 } } }
        """
        let metrics = CursorUsageParser.metrics(try decodeSummary(json))
        XCTAssertEqual(metrics.weeklyLimit?.used, 137)
        XCTAssertEqual(metrics.weeklyLimit?.total, 500)
        XCTAssertEqual(metrics.weeklyLimit?.isEstimated, false)
    }

    func testMapSummaryReportsNoQuotaWhenTheServerOmitsIt() throws {
        // Issue #735: this used to show a guessed 500-request quota.
        let json = """
        { "individualUsage": { "plan": { "used": 50 } } }
        """
        let metrics = CursorUsageParser.metrics(try decodeSummary(json))
        XCTAssertNil(metrics.weeklyLimit)
        XCTAssertTrue(metrics.additionalLimits.isEmpty)
        XCTAssertEqual(metrics.requestsUsed, 50)
    }

    func testMapSummaryReportsABareCountOnlyWithoutAQuota() throws {
        for (plan, expected) in [
            (#"{ "used": 50, "limit": 500 }"#, nil),
            (#"{ "used": 0 }"#, 0),
            (#"{ "used": -5 }"#, nil),
            (#"{ "limit": 500 }"#, nil),
            (#"{ "used": 50, "autoPercentUsed": 1, "apiPercentUsed": 2 }"#, nil)
        ] as [(String, Int?)] {
            let summary = try decodeSummary(#"{ "individualUsage": { "plan": \#(plan) } }"#)
            XCTAssertEqual(CursorUsageParser.metrics(summary).requestsUsed, expected, plan)
        }
    }

    func testMapSummaryTreatsZeroQuotaFieldsAsAbsent() throws {
        // A zeroed plan block carries no usable denominator.
        let json = """
        {
          "individualUsage": {
            "plan": { "used": 0, "limit": 0, "breakdown": { "included": 0, "bonus": 0, "total": 0 } }
          }
        }
        """
        XCTAssertNil(CursorUsageParser.metrics(try decodeSummary(json)).weeklyLimit)
    }

    func testMapSummaryOmitsOnDemandLimitWhenOnDemandDisabled() throws {
        let json = """
        {
          "individualUsage": {
            "plan": { "used": 10, "total": 500 },
            "onDemand": { "used": 5, "limit": 20, "enabled": false }
          }
        }
        """
        let metrics = CursorUsageParser.metrics(try decodeSummary(json))
        // On-demand spend is routed to the code-review window; disabled spend
        // must not produce one even when used/limit are populated.
        XCTAssertNil(metrics.codeReviewLimit)
        XCTAssertNil(metrics.sessionLimit)
    }

    func testMapSummaryOmitsOnDemandLimitWhenEnabledFlagMissing() throws {
        let json = """
        {
          "individualUsage": {
            "plan": { "used": 10, "total": 500 },
            "onDemand": { "used": 5, "limit": 20 }
          }
        }
        """
        let metrics = CursorUsageParser.metrics(try decodeSummary(json))
        XCTAssertNil(metrics.codeReviewLimit)
        XCTAssertNil(metrics.sessionLimit)
    }

    func testMapSummaryUsesHeadroomEstimateWhenOnDemandLimitZero() throws {
        // enabled + used>0 but limit==0 → total falls back to used * 1.5 headroom.
        let json = """
        {
          "individualUsage": {
            "plan": { "used": 10, "total": 500 },
            "onDemand": { "used": 8, "limit": 0, "enabled": true }
          }
        }
        """
        let metrics = CursorUsageParser.metrics(try decodeSummary(json))
        XCTAssertEqual(metrics.codeReviewLimit?.used, 8)
        XCTAssertEqual(metrics.codeReviewLimit?.total ?? 0, 12, accuracy: 0.0001)
        XCTAssertEqual(metrics.codeReviewLimit?.isEstimated, true)
    }

    func testMapSummaryOmitsOnDemandLimitWhenOnDemandAllZero() throws {
        let json = """
        {
          "individualUsage": {
            "plan": { "used": 10, "total": 500 },
            "onDemand": { "used": 0, "limit": 0, "enabled": true }
          }
        }
        """
        let metrics = CursorUsageParser.metrics(try decodeSummary(json))
        XCTAssertNil(metrics.codeReviewLimit)
        XCTAssertNil(metrics.sessionLimit)
    }

    func testMapSummaryFallsBackToTeamUsageWithServerQuota() throws {
        let json = """
        {
          "teamUsage": {
            "plan": { "used": 340, "limit": 1200, "remaining": 860 }
          }
        }
        """
        let metrics = CursorUsageParser.metrics(try decodeSummary(json))

        XCTAssertEqual(metrics.weeklyLimit?.used, 340)
        XCTAssertEqual(metrics.weeklyLimit?.total, 1200)
        XCTAssertEqual(metrics.weeklyLimit?.isEstimated, false)
    }

    func testMapSummaryReportsNoTeamQuotaWhenDenominatorMissing() throws {
        let json = """
        {
          "teamUsage": {
            "plan": { "used": 85 },
            "onDemand": { "used": 18, "limit": 60, "enabled": true }
          }
        }
        """
        let metrics = CursorUsageParser.metrics(try decodeSummary(json))

        XCTAssertNil(metrics.weeklyLimit)
        XCTAssertEqual(metrics.codeReviewLimit?.total, 60, "What the server did report stays")
    }

    func testMapSummaryPrefersIndividualUsageWhenBothShapesHavePlanCounters() throws {
        let json = """
        {
          "individualUsage": {
            "plan": { "used": 40, "limit": 500 },
            "onDemand": { "used": 3, "limit": 15, "enabled": true }
          },
          "teamUsage": {
            "plan": { "used": 900, "limit": 2000 },
            "onDemand": { "used": 70, "limit": 100, "enabled": true }
          }
        }
        """
        let metrics = CursorUsageParser.metrics(try decodeSummary(json))

        XCTAssertEqual(metrics.weeklyLimit?.used, 40)
        XCTAssertEqual(metrics.weeklyLimit?.total, 500)
        XCTAssertEqual(metrics.codeReviewLimit?.used, 3)
        XCTAssertEqual(metrics.codeReviewLimit?.total, 15)
    }

    func testMapSummaryUsesTeamOnDemandWithTeamPlan() throws {
        let json = """
        {
          "individualUsage": {
            "plan": { "limit": 500 },
            "onDemand": { "used": 2, "limit": 10, "enabled": true }
          },
          "teamUsage": {
            "plan": { "used": 240, "limit": 1000 },
            "onDemand": { "used": 18, "limit": 60, "enabled": true }
          }
        }
        """
        let metrics = CursorUsageParser.metrics(try decodeSummary(json))

        XCTAssertEqual(metrics.weeklyLimit?.used, 240)
        XCTAssertEqual(metrics.codeReviewLimit?.used, 18)
        XCTAssertEqual(metrics.codeReviewLimit?.total, 60)
        XCTAssertEqual(metrics.codeReviewLimit?.isEstimated, false)
    }

    func testMapSummaryTreatsMissingUsedCounterAsUnknownNotZero() throws {
        // Issue #536 site 1: Cursor renames `used` while keeping `limit`. Zero
        // is not unknown — `observation()` above already refuses this exact
        // shape; `mapSummary` must follow it instead of defaulting the missing
        // counter to 0 and reporting a confident "0% used, 500 left".
        let json = #"{"individualUsage":{"plan":{"limit":500}}}"#
        let metrics = CursorUsageParser.metrics(try decodeSummary(json))

        XCTAssertNil(metrics.weeklyLimit, "A missing counter must yield no weekly window, not a confident 0/500")
    }

    func testMapSummaryUsesAutoAndApiPercentsAsTwoIncludedPools() throws {
        let json = """
        {
          "billingCycleEnd": "2026-09-10T00:00:00Z",
          "membershipType": "ultra",
          "individualUsage": {
            "plan": {
              "used": 495,
              "limit": 500,
              "autoPercentUsed": 4,
              "apiPercentUsed": 64,
              "totalPercentUsed": 99
            },
            "onDemand": { "used": 0, "limit": 0, "enabled": false }
          }
        }
        """
        let metrics = CursorUsageParser.metrics(try decodeSummary(json))

        XCTAssertEqual(metrics.additionalLimits.first?.used, 4)
        XCTAssertEqual(metrics.additionalLimits.first?.total, 100)
        XCTAssertEqual(metrics.additionalLimits.first?.isEstimated, false)
        XCTAssertEqual(metrics.weeklyLimit?.used, 4)
        XCTAssertEqual(metrics.weeklyLimit?.total, 100)
        XCTAssertEqual(metrics.weeklyLimit?.resetTime, FlexibleISO8601.date(from: "2026-09-10T00:00:00Z"))
        XCTAssertNil(metrics.weeklyLimit?.windowSeconds, "End without start cannot invent a cycle length")
        XCTAssertNil(metrics.additionalLimits.first?.windowSeconds)
        XCTAssertNil(metrics.codeReviewLimit)
        XCTAssertNotEqual(metrics.overallStatus, .critical)
        XCTAssertEqual(metrics.additionalLimits.count, 2)
    }

    /// Cursor's included pools reset with the monthly billing cycle. Both
    /// percent-of-100 pools must carry that cadence so the blocked-card
    /// headline reads "Monthly reset in Xd" instead of the raw window name.
    func testMapSummaryPercentPoolsCarryMonthlyPeriodKind() throws {
        let json = """
        {
          "billingCycleEnd": "2026-09-10T00:00:00Z",
          "individualUsage": {
            "plan": { "autoPercentUsed": 4, "apiPercentUsed": 64 }
          }
        }
        """
        let metrics = CursorUsageParser.metrics(try decodeSummary(json))

        XCTAssertEqual(metrics.additionalLimits.first?.periodKind, .monthly)
        XCTAssertEqual(metrics.weeklyLimit?.periodKind, .monthly)
    }

    func testMapSummaryUsesBillingCycleStartAndEndForPace() throws {
        let json = """
        {
          "billingCycleStart": "2026-08-10T00:00:00Z",
          "billingCycleEnd": "2026-09-10T00:00:00Z",
          "individualUsage": {
            "plan": {
              "autoPercentUsed": 30,
              "apiPercentUsed": 100
            },
            "onDemand": { "used": 2, "limit": 10, "enabled": true }
          }
        }
        """
        let metrics = CursorUsageParser.metrics(try decodeSummary(json))
        let expectedWindow = 31 * 24 * 3_600.0
        let reset = FlexibleISO8601.date(from: "2026-09-10T00:00:00Z")

        XCTAssertEqual(metrics.additionalLimits.first?.resetTime, reset)
        XCTAssertEqual(metrics.weeklyLimit?.resetTime, reset)
        XCTAssertEqual(metrics.codeReviewLimit?.resetTime, reset)
        XCTAssertEqual(metrics.additionalLimits.first?.windowSeconds, expectedWindow)
        XCTAssertEqual(metrics.weeklyLimit?.windowSeconds, expectedWindow)
        XCTAssertEqual(metrics.codeReviewLimit?.windowSeconds, expectedWindow)

        let start = try XCTUnwrap(FlexibleISO8601.date(from: "2026-08-10T00:00:00Z"))
        let now = start.addingTimeInterval(15 * 24 * 3_600)
        XCTAssertNotNil(metrics.additionalLimits.first?.pace(now: now))
        XCTAssertNotNil(metrics.weeklyLimit?.pace(now: now))
    }

    func testMapSummaryIgnoresNonPositiveBillingCycleDuration() throws {
        let json = """
        {
          "billingCycleStart": "2026-09-10T00:00:00Z",
          "billingCycleEnd": "2026-09-10T00:00:00Z",
          "individualUsage": {
            "plan": { "autoPercentUsed": 4, "apiPercentUsed": 64 }
          }
        }
        """
        let metrics = CursorUsageParser.metrics(try decodeSummary(json))

        XCTAssertEqual(metrics.weeklyLimit?.resetTime, FlexibleISO8601.date(from: "2026-09-10T00:00:00Z"))
        XCTAssertNil(metrics.weeklyLimit?.windowSeconds)
        XCTAssertNil(metrics.sessionLimit?.windowSeconds)
        XCTAssertNil(metrics.weeklyLimit?.pace())
    }

    func testMapSummaryIgnoresTotalPercentUsedInFavorOfTheTwoPools() throws {
        let json = """
        {
          "individualUsage": {
            "plan": { "used": 495, "limit": 500, "autoPercentUsed": 4, "apiPercentUsed": 64, "totalPercentUsed": 99 }
          }
        }
        """
        let metrics = CursorUsageParser.metrics(try decodeSummary(json))

        XCTAssertEqual(metrics.weeklyLimit?.used, 4)
        XCTAssertNotEqual(metrics.weeklyLimit?.used, 99)
        XCTAssertNotEqual(metrics.weeklyLimit?.used, 495)
    }

    func testMapSummaryMovesOnDemandToTheThirdWindowWhenPercentPoolsArePresent() throws {
        let json = """
        {
          "individualUsage": {
            "plan": { "autoPercentUsed": 4, "apiPercentUsed": 64, "used": 10, "limit": 500 },
            "onDemand": { "used": 12, "limit": 40, "enabled": true }
          }
        }
        """
        let metrics = CursorUsageParser.metrics(try decodeSummary(json))

        XCTAssertEqual(metrics.additionalLimits.first?.used, 4)
        XCTAssertEqual(metrics.weeklyLimit?.used, 4)
        XCTAssertEqual(metrics.codeReviewLimit?.used, 12)
        XCTAssertEqual(metrics.codeReviewLimit?.total, 40)
        XCTAssertEqual(metrics.codeReviewLimit?.isEstimated, false)
    }

    func testMapSummaryZeroPercentIsARealEmptyPoolNotAMissingField() throws {
        let json = """
        {
          "individualUsage": {
            "plan": { "autoPercentUsed": 0, "apiPercentUsed": 0 }
          }
        }
        """
        let metrics = CursorUsageParser.metrics(try decodeSummary(json))

        XCTAssertEqual(metrics.additionalLimits.first?.used, 0)
        XCTAssertEqual(metrics.weeklyLimit?.used, 0)
        XCTAssertEqual(metrics.additionalLimits.first?.total, 100)
        XCTAssertEqual(metrics.weeklyLimit?.total, 100)
        XCTAssertEqual(metrics.additionalLimits.count, 2)
    }

    func testMapSummaryRejectsOutOfRangeIncludedPoolPercent() throws {
        // Issue #536 site 4 (speculative hardening, no observed trigger): an
        // implausible percent — here an out-of-range 150 — must not be trusted
        // into a plausible-looking clamped gauge. The in-range 0-to-1 fraction
        // shape described in the issue is not caught by this range check; see
        // `plausiblePercent`'s doc comment.
        let json = #"""
        { "individualUsage": { "plan": { "autoPercentUsed": 150, "apiPercentUsed": 40 } } }
        """#
        let metrics = CursorUsageParser.metrics(try decodeSummary(json))

        XCTAssertEqual(metrics.additionalLimits.count, 1, "An out-of-range percent must be reported unknown, not clamped")
        XCTAssertEqual(metrics.additionalLimits.first?.label, ServiceType.legacyOtherModelsLabel)
        XCTAssertEqual(metrics.weeklyLimit?.used, 40)
    }

    func testMapSummaryWithoutSandStatusKeepsOnlyTheLegacyPoolRows() throws {
        let json = """
        {
          "individualUsage": {
            "plan": { "autoPercentUsed": 4, "apiPercentUsed": 64 }
          }
        }
        """
        let metrics = CursorUsageParser.metrics(try decodeSummary(json))
        XCTAssertEqual(
            metrics.additionalLimits.map(\.label),
            [ServiceType.legacyCursorModelsLabel, ServiceType.legacyOtherModelsLabel]
        )
        XCTAssertEqual(metrics.weeklyLimit?.used, 4, "Roomiest legacy pool is the headline gauge")
        XCTAssertNil(metrics.weeklyLimit?.label)
    }

    // MARK: - JWT userId extraction

    func testExtractUserIdSplitsAuth0PrefixedSub() {
        let token = makeJWT(sub: "auth0|user-abc123")
        XCTAssertEqual(CursorLocalService.extractUserIdFromJWT(token), "user-abc123")
    }

    func testExtractUserIdReturnsPlainSub() {
        let token = makeJWT(sub: "user-xyz")
        XCTAssertEqual(CursorLocalService.extractUserIdFromJWT(token), "user-xyz")
    }

    func testExtractUserIdReturnsNilForMalformedToken() {
        XCTAssertNil(CursorLocalService.extractUserIdFromJWT("not-a-jwt"))
    }
}
