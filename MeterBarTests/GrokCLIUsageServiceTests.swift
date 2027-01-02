import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

final class GrokCLIUsageServiceTests: XCTestCase {
    // MARK: - Mapping

    func testBillingFixtureMapsWeeklyUsageResetAndCredits() throws {
        let result = try decodeResult(
            """
            {
              "config": {
                "creditUsagePercent": 73.5,
                "currentPeriod": {
                  "type": "USAGE_PERIOD_TYPE_WEEKLY",
                  "start": "2026-07-08T15:05:27.877598+00:00",
                  "end": "2026-07-15T15:05:27.877598+00:00"
                },
                "onDemandCap": { "val": 50 },
                "onDemandUsed": { "val": 12.25 },
                "prepaidBalance": { "val": 8.5 },
                "isUnifiedBillingUser": true
              },
              "subscription_tier": "SuperGrok Heavy"
            }
            """
        )

        let metrics = try GrokCLIUsageService.map(result, now: Date(timeIntervalSince1970: 1_000))

        XCTAssertEqual(metrics.service, .xai)
        // The account-wide percent is a billing-cycle number: it may back-fill the
        // weekly window, but inventing a session window from it would be the
        // fabricated zero this provider is supposed to stop reporting.
        XCTAssertNil(metrics.sessionLimit)
        XCTAssertEqual(metrics.weeklyLimit?.used, 73.5)
        XCTAssertEqual(metrics.weeklyLimit?.total, 100)
        XCTAssertEqual(metrics.weeklyLimit?.periodKind, .weekly)
        XCTAssertEqual(metrics.weeklyLimit?.windowSeconds, 7 * 24 * 60 * 60)
        XCTAssertTrue(metrics.additionalLimits.isEmpty)
        XCTAssertEqual(
            metrics.weeklyLimit?.resetTime,
            FlexibleISO8601.date(from: "2026-07-15T15:05:27.877598+00:00")
        )
        XCTAssertEqual(metrics.extraUsage?.state, .on)
        XCTAssertEqual(metrics.extraUsage?.detail, "$8.50 credits · $12.25 / $50.00 on demand")
    }

    /// Captured from a live `_x.ai/billing` call on grok 1.0.62 against an X
    /// Subscription Ultra account (2026-10-17). The weekly window carries no
    /// per-period percent and no on-demand cap, only the account-wide percent.
    func testLiveXSubscriptionPayloadMapsToWeeklyGaugeWithResetDate() throws {
        let result = try decodeResult(
            """
            {
              "config": {
                "creditUsagePercent": 30.0,
                "currentPeriod": {
                  "type": "USAGE_PERIOD_TYPE_WEEKLY",
                  "start": "2026-10-16T10:47:06.910+00:00",
                  "end": "2026-10-23T10:47:06.910+00:00"
                },
                "prepaidBalance": { "val": 0 },
                "isUnifiedBillingUser": true,
                "billingPeriodStart": "2026-10-16T10:47:06.910+00:00",
                "billingPeriodEnd": "2026-10-23T10:47:06.910+00:00"
              },
              "subscription_tier": "SuperGrok Heavy"
            }
            """
        )

        let metrics = try GrokCLIUsageService.map(result, now: Date(timeIntervalSince1970: 1_000))

        XCTAssertNil(metrics.sessionLimit)
        XCTAssertEqual(metrics.weeklyLimit?.used, 30)
        XCTAssertEqual(metrics.weeklyLimit?.periodKind, .weekly)
        XCTAssertEqual(metrics.weeklyLimit?.windowSeconds, 7 * 24 * 60 * 60)
        XCTAssertEqual(
            metrics.weeklyLimit?.resetTime,
            FlexibleISO8601.date(from: "2026-10-23T10:47:06.910+00:00")
        )
        XCTAssertTrue(metrics.additionalLimits.isEmpty)
        XCTAssertEqual(result.subscriptionTier, "SuperGrok Heavy")
        // The Grok app and Cursor call this account's plan "Ultra".
        XCTAssertEqual(result.planName, "Ultra")
    }

    func testUsagePeriodsMapOntoSessionAndWeeklyWindowsWithWorkingPace() throws {
        let result = try decodeResult(
            """
            {
              "config": {
                "creditUsagePercent": 73.5,
                "usagePeriods": [
                  {
                    "type": "USAGE_PERIOD_TYPE_SESSION",
                    "start": "2026-07-15T12:00:00Z",
                    "end": "2026-07-15T17:00:00Z",
                    "usagePercent": 40
                  },
                  {
                    "type": "USAGE_PERIOD_TYPE_WEEKLY",
                    "start": "2026-07-08T15:05:27Z",
                    "end": "2026-07-15T15:05:27Z",
                    "usagePercent": 73.5
                  }
                ],
                "onDemandCap": { "val": 50 },
                "onDemandUsed": { "val": 12.25 }
              },
              "subscription_tier": "SuperGrok"
            }
            """
        )

        let now = try XCTUnwrap(FlexibleISO8601.date(from: "2026-07-15T14:00:00Z"))
        let metrics = try GrokCLIUsageService.map(result, now: now)

        let session = try XCTUnwrap(metrics.sessionLimit)
        XCTAssertEqual(session.used, 40)
        XCTAssertEqual(session.total, 100)
        XCTAssertEqual(session.periodKind, .session)
        XCTAssertEqual(session.windowSeconds, 5 * 60 * 60)
        XCTAssertEqual(session.resetTime, FlexibleISO8601.date(from: "2026-07-15T17:00:00Z"))
        XCTAssertNotNil(session.pace(now: now), "A real session window must resolve pace")

        let weekly = try XCTUnwrap(metrics.weeklyLimit)
        XCTAssertEqual(weekly.used, 73.5)
        XCTAssertEqual(weekly.periodKind, .weekly)
        XCTAssertEqual(weekly.windowSeconds, 7 * 24 * 60 * 60)
        XCTAssertEqual(weekly.resetTime, FlexibleISO8601.date(from: "2026-07-15T15:05:27Z"))
        XCTAssertNotNil(weekly.pace(now: now), "A real weekly window must resolve pace")
        XCTAssertTrue(metrics.additionalLimits.isEmpty)
    }

    func testUnknownFieldShapeStillMapsTheUsageItCanRead() throws {
        // Renamed containers, snake_case keys, string-encoded numbers and extra
        // fields MeterBar has never seen: upstream drift must degrade to "read
        // what is readable", not to a decode failure.
        let result = try decodeResult(
            """
            {
              "config": {
                "credit_usage_percent": "61",
                "usage_periods": [
                  {
                    "type": "USAGE_PERIOD_TYPE_5_HOUR",
                    "start_date": "2026-07-15T12:00:00Z",
                    "end_date": "2026-07-15T17:00:00Z",
                    "percent": "22.5",
                    "experimentalBucket": { "unexpected": true }
                  }
                ],
                "on_demand_cap": { "value": 25 },
                "on_demand_used": 5,
                "somethingBrandNew": ["ignored"]
              },
              "subscriptionTier": "SuperGrok",
              "unknownTopLevel": 1
            }
            """
        )

        let now = try XCTUnwrap(FlexibleISO8601.date(from: "2026-07-15T14:00:00Z"))
        let metrics = try GrokCLIUsageService.map(result, now: now)

        XCTAssertEqual(result.subscriptionTier, "SuperGrok")
        XCTAssertEqual(metrics.sessionLimit?.used, 22.5)
        XCTAssertEqual(metrics.sessionLimit?.windowSeconds, 5 * 60 * 60)
        XCTAssertEqual(metrics.weeklyLimit?.used, 61)
        XCTAssertEqual(metrics.extraUsage?.state, .on)
        XCTAssertEqual(metrics.extraUsage?.detail, "$5.00 / $25.00 on demand")
    }

    func testPeriodWithoutTypeIsClassifiedByItsDuration() throws {
        let result = try decodeResult(
            """
            {
              "config": {
                "usagePeriods": [
                  {
                    "start": "2026-07-15T12:00:00Z",
                    "end": "2026-07-15T17:00:00Z",
                    "usagePercent": 12
                  },
                  {
                    "start": "2026-07-08T15:05:27Z",
                    "end": "2026-07-15T15:05:27Z",
                    "usagePercent": 44
                  }
                ]
              }
            }
            """
        )

        let metrics = try GrokCLIUsageService.map(result, now: Date(timeIntervalSince1970: 1_000))

        XCTAssertEqual(metrics.sessionLimit?.used, 12)
        XCTAssertEqual(metrics.sessionLimit?.periodKind, .session)
        XCTAssertEqual(metrics.weeklyLimit?.used, 44)
        XCTAssertEqual(metrics.weeklyLimit?.periodKind, .weekly)
    }

    func testUsageWithoutAnyReadablePercentIsUnknownRatherThanZero() throws {
        let result = try decodeResult(
            """
            {
              "config": {
                "usagePeriods": [
                  {
                    "type": "USAGE_PERIOD_TYPE_WEEKLY",
                    "start": "2026-07-08T15:05:27Z",
                    "end": "2026-07-15T15:05:27Z"
                  }
                ],
                "onDemandCap": { "val": 50 }
              }
            }
            """
        )

        XCTAssertThrowsError(try GrokCLIUsageService.map(result)) { error in
            XCTAssertEqual(error as? GrokBillingRPC.Error, .invalidResponse)
        }
    }

    /// Verbatim `_x.ai/billing` config from grok 0.2.112 on an X Premium
    /// account with nothing spent yet. proto3 omits scalar defaults, so
    /// `creditUsagePercent` is absent *because* it is `0.0` — the monetary
    /// submessages survive as `{"val": 0}` only because they are messages.
    /// Reading that omission as unknown is what left Grok stuck on "Failed to
    /// parse response" with a fully working CLI behind it.
    func testCurrentBillingCycleWithoutCreditPercentReadsAsZeroUsage() throws {
        let result = try decodeResult(
            """
            {
              "config": {
                "currentPeriod": {
                  "type": "USAGE_PERIOD_TYPE_WEEKLY",
                  "start": "2026-07-22T15:05:27.877598+00:00",
                  "end": "2026-07-29T15:05:27.877598+00:00"
                },
                "onDemandCap": { "val": 0 },
                "onDemandUsed": { "val": 0 },
                "prepaidBalance": { "val": 0 },
                "isUnifiedBillingUser": true,
                "billingPeriodStart": "2026-07-22T15:05:27.877598+00:00",
                "billingPeriodEnd": "2026-07-29T15:05:27.877598+00:00"
              },
              "subscription_tier": "X Premium"
            }
            """
        )

        let now = try XCTUnwrap(FlexibleISO8601.date(from: "2026-07-24T15:05:27Z"))
        let metrics = try GrokCLIUsageService.map(result, now: now)

        XCTAssertEqual(result.subscriptionTier, "X Premium")
        XCTAssertNil(metrics.sessionLimit, "Grok reports no session window")
        let weekly = try XCTUnwrap(metrics.weeklyLimit)
        XCTAssertEqual(weekly.used, 0)
        XCTAssertEqual(weekly.total, 100)
        XCTAssertEqual(weekly.windowSeconds, 7 * 24 * 60 * 60)
        XCTAssertEqual(
            weekly.resetTime,
            FlexibleISO8601.date(from: "2026-07-29T15:05:27.877598+00:00")
        )
        XCTAssertEqual(metrics.extraUsage?.state, .off)
    }

    /// The same omission with no billing cycle to anchor it stays unknown: an
    /// absent percent only means zero when the response is recognizably a
    /// populated billing config for a dated cycle.
    func testMissingCreditPercentWithoutABillingCycleStaysUnknown() throws {
        let result = try decodeResult(
            """
            {
              "config": {
                "onDemandCap": { "val": 0 },
                "isUnifiedBillingUser": true
              }
            }
            """
        )

        XCTAssertThrowsError(try GrokCLIUsageService.map(result)) { error in
            XCTAssertEqual(error as? GrokBillingRPC.Error, .invalidResponse)
        }
    }

    /// A dated cycle inside something that never identified itself as a billing
    /// config, and carries no other billing field, is a foreign shape — not a
    /// zero reading.
    func testDatedPeriodWithoutAnyBillingSignalStaysUnknown() throws {
        let result = try decodeResult(
            """
            {
              "currentPeriod": {
                "start": "2026-07-22T15:05:27Z",
                "end": "2026-07-29T15:05:27Z"
              }
            }
            """
        )

        XCTAssertThrowsError(try GrokCLIUsageService.map(result)) { error in
            XCTAssertEqual(error as? GrokBillingRPC.Error, .invalidResponse)
        }
    }

    /// Credit accounts report the allowance and the spend instead of a percent.
    /// Deriving it matters more than the zero default: falling through to `0`
    /// here would under-report real usage.
    func testCreditAccountDerivesPercentFromAllowanceAndSpend() throws {
        let result = try decodeResult(
            """
            {
              "config": {
                "currentPeriod": {
                  "type": "USAGE_PERIOD_TYPE_MONTHLY",
                  "start": "2026-07-01T00:00:00Z",
                  "end": "2026-08-01T00:00:00Z"
                },
                "monthlyLimit": { "val": 200 },
                "usage": {
                  "includedUsed": { "val": 30 },
                  "totalUsed": { "val": 50 }
                },
                "isUnifiedBillingUser": false
              },
              "subscription_tier": "SuperGrok"
            }
            """
        )

        let metrics = try GrokCLIUsageService.map(result)

        XCTAssertEqual(metrics.weeklyLimit?.used, 25, "50 of a 200 allowance is 25%")
        XCTAssertEqual(metrics.weeklyLimit?.periodKind, .monthly)
        XCTAssertEqual(metrics.weeklyLimit?.resetTime, FlexibleISO8601.date(from: "2026-08-01T00:00:00Z"))
    }

    /// A reported percent stays authoritative even when the credits pair could
    /// also produce one.
    func testReportedCreditPercentWinsOverTheDerivedOne() throws {
        let result = try decodeResult(
            """
            {
              "config": {
                "creditUsagePercent": 61,
                "billingPeriodStart": "2026-07-01T00:00:00Z",
                "billingPeriodEnd": "2026-08-01T00:00:00Z",
                "monthlyLimit": { "val": 200 },
                "usage": { "totalUsed": { "val": 50 } }
              }
            }
            """
        )

        XCTAssertEqual(try GrokCLIUsageService.map(result).weeklyLimit?.used, 61)
    }

    /// Issue #536 site 3: `GrokNumber.wrapperKeys` includes `"cents"`, and the
    /// nested value used to be returned unconverted — a 100x money error. Every
    /// other money field MeterBar reads is in major units (dollars), so a
    /// `{"cents": 2500}` wrapper must divide down to $25.00, not read as $2,500.
    func testOnDemandUsedCentsWrapperConvertsToDollars() throws {
        let result = try decodeResult(
            """
            {
              "config": {
                "onDemandCap": { "val": 50 },
                "onDemandUsed": { "cents": 2500 }
              }
            }
            """
        )

        let status = result.config.extraUsageStatus
        XCTAssertEqual(status.detail?.contains("$25.00"), true)
        XCTAssertEqual(status.detail?.contains("$2,500.00"), false)
    }

    /// Issue #536 site 3 (mixed-unit case): if `monthlyLimit` arrives in
    /// dollars and `totalUsed` arrives wrapped in cents, failing to convert the
    /// cents value overshoots 100% of the allowance and the gauge clamps to a
    /// solid "out of quota" for someone who has actually spent 1%.
    func testMixedUnitCreditsDoNotOvershootThePercentClamp() throws {
        let result = try decodeResult(
            """
            {
              "config": {
                "currentPeriod": {
                  "type": "USAGE_PERIOD_TYPE_MONTHLY",
                  "start": "2026-07-01T00:00:00Z",
                  "end": "2026-08-01T00:00:00Z"
                },
                "monthlyLimit": { "val": 100 },
                "usage": { "totalUsed": { "cents": 100 } }
              }
            }
            """
        )

        let metrics = try GrokCLIUsageService.map(result)
        XCTAssertEqual(metrics.weeklyLimit?.used, 1, "$1.00 of a $100 allowance is 1%, not a clamped 100%")
    }

    func testPercentagesAreClampedIntoRange() throws {
        let result = try decodeResult(
            """
            {
              "config": {
                "usagePeriods": [
                  {
                    "type": "USAGE_PERIOD_TYPE_SESSION",
                    "start": "2026-07-15T12:00:00Z",
                    "end": "2026-07-15T17:00:00Z",
                    "usagePercent": -5
                  },
                  {
                    "type": "USAGE_PERIOD_TYPE_WEEKLY",
                    "start": "2026-07-08T15:05:27Z",
                    "end": "2026-07-15T15:05:27Z",
                    "usagePercent": 145
                  }
                ]
              }
            }
            """
        )

        let metrics = try GrokCLIUsageService.map(result, now: Date(timeIntervalSince1970: 1_000))

        XCTAssertEqual(metrics.sessionLimit?.used, 0)
        XCTAssertEqual(metrics.weeklyLimit?.used, 100)
    }

    func testZeroCreditFixtureMapsExtraUsageOff() throws {
        let result = try decodeResult(
            """
            {
              "config": {
                "creditUsagePercent": 30,
                "currentPeriod": {
                  "type": "USAGE_PERIOD_TYPE_WEEKLY",
                  "start": "2026-07-08T15:05:27Z",
                  "end": "2026-07-15T15:05:27Z"
                },
                "onDemandCap": { "val": 0 },
                "onDemandUsed": { "val": 0 },
                "prepaidBalance": { "val": 0 },
                "isUnifiedBillingUser": true
              },
              "subscription_tier": "X Premium"
            }
            """
        )

        let metrics = try GrokCLIUsageService.map(result)

        XCTAssertEqual(metrics.extraUsage?.state, .off)
        XCTAssertNil(metrics.extraUsage?.detail)
    }

    func testMissingCreditFieldsMapsExtraUsageUnknown() throws {
        let result = try decodeResult(
            """
            {
              "config": {
                "creditUsagePercent": 10,
                "billingPeriodStart": "2026-07-08T15:05:27Z",
                "billingPeriodEnd": "2026-07-15T15:05:27Z"
              },
              "subscription_tier": "Free"
            }
            """
        )

        let metrics = try GrokCLIUsageService.map(result)

        XCTAssertEqual(metrics.weeklyLimit?.used, 10)
        XCTAssertNotNil(metrics.weeklyLimit?.resetTime)
        XCTAssertEqual(metrics.extraUsage?.state, .unknown)
    }

    func testMonthlyPeriodOccupiesTheWeeklySlotWithHonestPeriodKind() throws {
        let result = try decodeResult(
            """
            {
              "config": {
                "usagePeriods": [
                  {
                    "type": "USAGE_PERIOD_TYPE_MONTHLY",
                    "start": "2026-07-01T00:00:00Z",
                    "end": "2026-08-01T00:00:00Z",
                    "usagePercent": 41
                  }
                ]
              }
            }
            """
        )

        let metrics = try GrokCLIUsageService.map(result)

        let weekly = try XCTUnwrap(metrics.weeklyLimit)
        XCTAssertEqual(weekly.used, 41)
        XCTAssertEqual(weekly.periodKind, .monthly)
        XCTAssertEqual(weekly.windowSeconds, 31 * 24 * 60 * 60)
        XCTAssertEqual(weekly.resetTime, FlexibleISO8601.date(from: "2026-08-01T00:00:00Z"))
        XCTAssertNil(metrics.sessionLimit)
        XCTAssertTrue(metrics.additionalLimits.isEmpty)
    }

    func testBillingPeriodOccupiesTheWeeklySlotWhenWeeklyIsEmpty() throws {
        let result = try decodeResult(
            """
            {
              "config": {
                "usagePeriods": [
                  {
                    "type": "USAGE_PERIOD_TYPE_BILLING_CYCLE",
                    "start": "2026-07-01T00:00:00Z",
                    "end": "2026-08-01T00:00:00Z",
                    "usagePercent": 18
                  }
                ]
              }
            }
            """
        )

        let weekly = try XCTUnwrap(try GrokCLIUsageService.map(result).weeklyLimit)
        XCTAssertEqual(weekly.used, 18)
        XCTAssertEqual(weekly.periodKind, .billing)
    }

    func testMultipleACPPeriodsAreKeptRatherThanDiscarded() throws {
        let result = try decodeResult(
            """
            {
              "config": {
                "usagePeriods": [
                  {
                    "type": "USAGE_PERIOD_TYPE_SESSION",
                    "start": "2026-07-15T12:00:00Z",
                    "end": "2026-07-15T17:00:00Z",
                    "usagePercent": 22
                  },
                  {
                    "type": "USAGE_PERIOD_TYPE_DAILY",
                    "start": "2026-07-15T00:00:00Z",
                    "end": "2026-07-16T00:00:00Z",
                    "usagePercent": 33
                  },
                  {
                    "type": "USAGE_PERIOD_TYPE_WEEKLY",
                    "start": "2026-07-08T15:05:27Z",
                    "end": "2026-07-15T15:05:27Z",
                    "usagePercent": 44
                  },
                  {
                    "type": "USAGE_PERIOD_TYPE_MONTHLY",
                    "start": "2026-07-01T00:00:00Z",
                    "end": "2026-08-01T00:00:00Z",
                    "usagePercent": 55
                  },
                  {
                    "type": "USAGE_PERIOD_TYPE_BILLING_CYCLE",
                    "start": "2026-06-01T00:00:00Z",
                    "end": "2026-07-01T00:00:00Z",
                    "usagePercent": 66
                  }
                ]
              }
            }
            """
        )

        let metrics = try GrokCLIUsageService.map(result)

        XCTAssertEqual(metrics.sessionLimit?.used, 22)
        XCTAssertEqual(metrics.sessionLimit?.periodKind, .session)
        XCTAssertEqual(metrics.weeklyLimit?.used, 44)
        XCTAssertEqual(metrics.weeklyLimit?.periodKind, .weekly)
        XCTAssertEqual(metrics.additionalLimits.map(\.used), [33, 55, 66])
        XCTAssertEqual(
            metrics.additionalLimits.map(\.periodKind),
            [.daily, .monthly, .billing]
        )
    }

    func testUnknownPeriodTypeWithPercentIsKeptAndWithoutPercentIsSkipped() throws {
        let result = try decodeResult(
            """
            {
              "config": {
                "usagePeriods": [
                  {
                    "type": "USAGE_PERIOD_TYPE_EXPERIMENTAL_BUCKET",
                    "usagePercent": 17
                  },
                  {
                    "type": "USAGE_PERIOD_TYPE_EXPERIMENTAL_BUCKET"
                  },
                  {
                    "type": "USAGE_PERIOD_TYPE_WEEKLY",
                    "start": "2026-07-08T15:05:27Z",
                    "end": "2026-07-15T15:05:27Z",
                    "usagePercent": 40
                  }
                ]
              }
            }
            """
        )

        let metrics = try GrokCLIUsageService.map(result)

        XCTAssertEqual(metrics.weeklyLimit?.used, 40)
        XCTAssertEqual(metrics.weeklyLimit?.periodKind, .weekly)
        XCTAssertEqual(metrics.additionalLimits.count, 1)
        XCTAssertEqual(metrics.additionalLimits.first?.used, 17)
        XCTAssertEqual(metrics.additionalLimits.first?.periodKind, .unknown)
        XCTAssertNil(metrics.additionalLimits.first?.resetTime)
        XCTAssertNil(metrics.additionalLimits.first?.windowSeconds)
    }

    func testUnknownPeriodWithoutPercentAndNoOtherReadingIsUnknownRatherThanZero() throws {
        let result = try decodeResult(
            """
            {
              "config": {
                "usagePeriods": [
                  { "type": "USAGE_PERIOD_TYPE_EXPERIMENTAL_BUCKET" }
                ]
              }
            }
            """
        )

        XCTAssertThrowsError(try GrokCLIUsageService.map(result)) { error in
            XCTAssertEqual(error as? GrokBillingRPC.Error, .invalidResponse)
        }
    }

    // MARK: - Transport

    func testACPRequestSequenceUsesCachedLoginAndPrivateBillingMethod() throws {
        let requests = GrokBillingRPC.requests(clientVersion: "1.2.3")

        XCTAssertEqual(requests.map(\.id), [1, 2, 3])
        XCTAssertEqual(requests.map(\.method), ["initialize", "authenticate", "_x.ai/billing"])
        XCTAssertEqual(GrokBillingRPC.accountUsageRequest.id, 4)
        XCTAssertEqual(GrokBillingRPC.accountUsageRequest.method, "_x.ai/account/usage")
        XCTAssertEqual(requests[1].stringParameter("methodId"), "cached_token")
        XCTAssertEqual(requests[0].nestedStringParameter("clientInfo", key: "version"), "1.2.3")
    }

    func testACPProcessEnvironmentScopesTheOfficialCLIToOneGrokHome() {
        let environment = GrokBillingRPC.processEnvironment(
            grokHome: "/tmp/grok-work",
            base: ["PATH": "/usr/bin", "GROK_HOME": "/tmp/wrong"]
        )

        XCTAssertEqual(environment["GROK_HOME"], "/tmp/grok-work")
        XCTAssertEqual(environment["NO_COLOR"], "1")
        XCTAssertEqual(environment["FORCE_COLOR"], "0")
        XCTAssertEqual(environment["TERM"], "dumb")
    }

    func testAccountFetchUsesOnlyThatProfilesGrokHome() async throws {
        let work = GrokAccount(id: UUID(), name: "Work", homeDirectory: "/tmp/grok-work")
        let defaultResult = try decodeResult(
            #"{"config":{"creditUsagePercent":11},"subscription_tier":"Default"}"#
        )
        let workResult = try decodeResult(
            #"{"config":{"creditUsagePercent":73},"subscription_tier":"Work"}"#
        )
        let service = GrokCLIUsageService(
            binaryPathProvider: { "/usr/local/bin/grok" },
            authAvailableProvider: { _ in true },
            billingResultProvider: { _, grokHome in
                grokHome == "/tmp/grok-work" ? workResult : defaultResult
            },
            authFileDataProvider: { _ in nil },
            remainingResetsProvider: { _ in nil }
        )

        let defaultMetrics = try await service.fetchUsageMetrics(account: .defaultAccount)
        let workMetrics = try await service.fetchUsageMetrics(account: work)

        XCTAssertEqual(defaultMetrics.weeklyLimit?.used, 11)
        XCTAssertEqual(workMetrics.weeklyLimit?.used, 73)
    }

    func testFetchPublishesTheCurrentXSubscriptionPlanName() async throws {
        let result = try decodeResult(
            #"{"config":{"creditUsagePercent":49},"subscription_tier":"SuperGrok Heavy"}"#
        )
        let service = GrokCLIUsageService(
            binaryPathProvider: { "/usr/local/bin/grok" },
            authAvailableProvider: { _ in true },
            billingResultProvider: { _, _ in result },
            authFileDataProvider: { _ in nil },
            remainingResetsProvider: { _ in nil }
        )

        _ = try await service.fetchUsageMetrics(account: .defaultAccount)

        XCTAssertEqual(service.subscriptionType, "Ultra")
    }

    /// Profiles are fetched concurrently, so the recorded error has to stay
    /// keyed to the profile that produced it — a default-profile success that
    /// lands afterwards must not blank a signed-out profile's error.
    func testDefaultProfileSuccessKeepsASecondaryProfilesError() async throws {
        let work = GrokAccount(id: UUID(), name: "Work", homeDirectory: "/tmp/grok-work")
        let defaultResult = try decodeResult(
            #"{"config":{"creditUsagePercent":11},"subscription_tier":"Default"}"#
        )
        let service = GrokCLIUsageService(
            binaryPathProvider: { "/usr/local/bin/grok" },
            authAvailableProvider: { $0.isDefault },
            billingResultProvider: { _, _ in defaultResult },
            authFileDataProvider: { _ in nil },
            remainingResetsProvider: { _ in nil }
        )

        do {
            _ = try await service.fetchUsageMetrics(account: work)
            XCTFail("Expected the signed-out work profile to fail")
        } catch {
            XCTAssertEqual(
                (error as? ServiceError)?.localizedDescription,
                ServiceError.notAuthenticated.localizedDescription
            )
        }
        _ = try await service.fetchUsageMetrics(account: .defaultAccount)

        XCTAssertEqual(
            service.firstError(for: [work])?.localizedDescription,
            ServiceError.notAuthenticated.localizedDescription
        )
        XCTAssertNil(service.firstError(for: [.defaultAccount]))
    }

    /// Issue #586: the reporter's cached login was fine and only the binary was
    /// missing, so the two facts have to stay separable for Settings.
    @MainActor
    func testCLIInstallationIsReportedSeparatelyFromProfileAuthentication() {
        let missingCLI = GrokCLIUsageService(
            binaryPathProvider: { nil },
            authAvailableProvider: { _ in true },
            billingResultProvider: { _, _ in throw ServiceError.notAuthenticated },
            authFileDataProvider: { _ in nil },
            remainingResetsProvider: { _ in nil }
        )

        XCTAssertFalse(missingCLI.isCLIInstalled)
        XCTAssertFalse(missingCLI.canAccess(account: .defaultAccount))

        let signedOut = GrokCLIUsageService(
            binaryPathProvider: { "/usr/local/bin/grok" },
            authAvailableProvider: { _ in false },
            billingResultProvider: { _, _ in throw ServiceError.notAuthenticated },
            authFileDataProvider: { _ in nil },
            remainingResetsProvider: { _ in nil }
        )

        XCTAssertTrue(signedOut.isCLIInstalled)
        XCTAssertFalse(signedOut.canAccess(account: .defaultAccount))
    }

    func testReplayedTranscriptDecodesBillingResult() throws {
        let result = try GrokBillingRPC.result(
            replaying: transcript(
                billing: #"""
                {"jsonrpc":"2.0","id":3,"result":{"config":{"creditUsagePercent":55},"subscription_tier":"SuperGrok"}}
                """#
            )
        )

        XCTAssertEqual(result.subscriptionTier, "SuperGrok")
        XCTAssertEqual(try GrokCLIUsageService.map(result).weeklyLimit?.used, 55)
    }

    /// End-to-end guard for the failure this provider actually shipped with:
    /// the real 0.2.112 transcript has to reach a usable reading, not a
    /// `.parsingError`.
    func testReplayedZeroUsageTranscriptMapsInsteadOfFailingToParse() throws {
        // The CLI sends this frame on one line, so it is assembled from segments
        // rather than wrapped: a newline would split it into two frames and stop
        // testing the transcript the provider actually receives.
        let window = #""start":"2026-07-22T15:05:27.877598+00:00","end":"2026-07-29T15:05:27.877598+00:00""#
        let config = [
            #""currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY",\#(window)}"#,
            #""onDemandCap":{"val":0},"onDemandUsed":{"val":0},"prepaidBalance":{"val":0}"#,
            #""isUnifiedBillingUser":true"#,
            #""billingPeriodStart":"2026-07-22T15:05:27.877598+00:00""#,
            #""billingPeriodEnd":"2026-07-29T15:05:27.877598+00:00""#
        ].joined(separator: ",")
        let frame = #"{"jsonrpc":"2.0","id":3,"result":{"config":{\#(config)},"subscription_tier":"X Premium"}}"#

        let result = try GrokBillingRPC.result(replaying: transcript(billing: frame))

        XCTAssertEqual(result.subscriptionTier, "X Premium")
        XCTAssertEqual(try GrokCLIUsageService.map(result).weeklyLimit?.used, 0)
    }

    func testNoiseAndUnrelatedFramesBeforeBillingAreIgnored() throws {
        let noisy = [
            "Checking for updates…",
            #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}"#,
            #"{"jsonrpc":"2.0","method":"session/update","params":{"kind":"log"}}"#,
            #"{"jsonrpc":"2.0","id":2,"result":{}}"#,
            "{ not json at all",
            #"{"jsonrpc":"2.0","id":3,"result":{"config":{"creditUsagePercent":12}}}"#
        ]

        let result = try GrokBillingRPC.result(replaying: noisy)

        XCTAssertEqual(try GrokCLIUsageService.map(result).weeklyLimit?.used, 12)
    }

    func testTruncatedResponseIsReportedAsUnparseable() {
        let truncated = transcript(billing: #"{"jsonrpc":"2.0","id":3,"result":{"config":{"creditUsa"#)

        assertReplayFails(with: .invalidResponse, truncated)
    }

    func testBillingResultInAnUnreadableShapeIsReportedAsUnparseable() {
        let wrongShape = transcript(billing: #"{"jsonrpc":"2.0","id":3,"result":"not-an-object"}"#)

        assertReplayFails(with: .invalidResponse, wrongShape)
    }

    func testLoggedOutTranscriptIsReportedAsNotAuthenticated() {
        let loggedOut = [
            #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}"#,
            #"{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"no cached credentials"}}"#
        ]

        assertReplayFails(with: .notAuthenticated, loggedOut)
    }

    /// Captured live from Grok 2.0.31, which answers `_x.ai/billing` with
    /// "method not found" and reports plan usage here instead.
    func testAgentWithoutBillingReadsAccountUsageInstead() throws {
        let result = try GrokBillingRPC.result(
            replaying: accountUsageTranscript(
                #"{"kind":"planUsage","plan":"Premium","period":"weekly","usedPercent":20.36836403033586,"#
                    + #""resetsAtMs":1799405226910,"onDemand":{"mode":"unlimited","usedCents":0},"partialFailure":null}"#
            )
        )
        let metrics = try GrokCLIUsageService.map(result)
        let weekly = try XCTUnwrap(metrics.weeklyLimit)

        XCTAssertEqual(result.planName, "Premium")
        XCTAssertEqual(weekly.used, 20.368, accuracy: 0.001)
        XCTAssertEqual(weekly.periodKind, .weekly)
        XCTAssertEqual(weekly.windowSeconds ?? 0, 7 * 24 * 60 * 60, accuracy: 1)
        XCTAssertEqual(weekly.resetTime?.timeIntervalSince1970 ?? 0, 1_799_405_226.910, accuracy: 0.01)
        XCTAssertEqual(metrics.extraUsage, ExtraUsageStatus(state: .on, detail: "$0.00 on demand"))
    }

    func testAccountUsageMonthlyPeriodKeepsItsKindWithoutAnInventedWindow() throws {
        let result = try GrokBillingRPC.result(
            replaying: accountUsageTranscript(
                #"{"kind":"planUsage","period":"monthly","usedPercent":40,"resetsAtMs":1799405226910}"#
            )
        )
        let limit = try XCTUnwrap(try GrokCLIUsageService.map(result).weeklyLimit)

        XCTAssertEqual(limit.periodKind, .monthly)
        XCTAssertNil(limit.windowSeconds)
        XCTAssertNotNil(limit.resetTime)
    }

    func testAccountUsageOnDemandModes() throws {
        let expected: [(String, ExtraUsageStatus)] = [
            (#"{"mode":"limited","usedCents":250,"limitCents":2000}"#,
             ExtraUsageStatus(state: .on, detail: "$2.50 / $20.00 on demand")),
            (#"{"mode":"noPersonalLimit","usedCents":1234}"#,
             ExtraUsageStatus(state: .on, detail: "$12.34 on demand")),
            (#"{"mode":"unlimited"}"#, ExtraUsageStatus(state: .on)),
            (#"{"mode":"disabled"}"#, ExtraUsageStatus(state: .off)),
            (#"{"mode":"unknown"}"#, .unknown),
            (#"{"mode":"somethingNew","usedCents":5}"#, .unknown),
            ("null", .unknown)
        ]

        for (onDemand, status) in expected {
            let result = try GrokBillingRPC.result(
                replaying: accountUsageTranscript(
                    #"{"kind":"planUsage","period":"weekly","usedPercent":1,"onDemand":\#(onDemand)}"#
                )
            )
            XCTAssertEqual(try GrokCLIUsageService.map(result).extraUsage, status, onDemand)
        }
    }

    /// Grok sends `null` for a percent it does not know. That must never draw
    /// as an untouched allowance.
    func testAccountUsageWithoutAPercentIsUnknownRatherThanZero() throws {
        let result = try GrokBillingRPC.result(
            replaying: accountUsageTranscript(
                #"{"kind":"planUsage","period":"weekly","usedPercent":null,"resetsAtMs":1799405226910,"#
                    + #""onDemand":{"mode":"unlimited","usedCents":0},"partialFailure":"plan"}"#
            )
        )

        XCTAssertThrowsError(try GrokCLIUsageService.map(result)) { error in
            XCTAssertEqual(error as? GrokBillingRPC.Error, .invalidResponse)
        }
    }

    func testAccountUsageWithoutPlanUsageIsReportedAsAFailedRequest() {
        for kind in ["managedByTeam", "apiKey", "modelEndpoint", "noBillingData"] {
            assertReplayFails(with: .commandFailed, accountUsageTranscript(#"{"kind":"\#(kind)"}"#))
        }
    }

    func testAgentWithNeitherUsageMethodIsReportedAsAnUnsupportedVersion() {
        let neither = transcript(billing: Self.billingNotFound) + [
            #"{"jsonrpc":"2.0","id":4,"error":{"code":-32601,"message":"Method not found"}}"#
        ]

        assertReplayFails(with: .unsupportedVersion, neither)
    }

    func testOtherBillingErrorsAreReportedAsAFailedRequest() {
        let refused = transcript(
            billing: #"{"jsonrpc":"2.0","id":3,"error":{"code":-32000,"message":"billing unavailable"}}"#
        )

        assertReplayFails(with: .commandFailed, refused)
    }

    func testAgentThatExitsWithoutAnsweringIsReportedAsAFailedRequest() {
        let silent = [
            #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}"#,
            #"{"jsonrpc":"2.0","id":2,"result":{}}"#
        ]

        assertReplayFails(with: .commandFailed, silent)
    }

    // MARK: - Readiness hand-off

    func testTransportFailuresSurviveSanitizationAsActionableHints() {
        let expected: [(GrokBillingRPC.Error, GrokRefreshFailure)] = [
            (.notAuthenticated, .notSignedIn),
            (.invalidResponse, .unparseableResponse),
            (.timedOut, .agentTimedOut),
            (.launchFailed, .agentStartFailed),
            (.unsupportedVersion, .unsupportedVersion),
            (.commandFailed, .requestFailed)
        ]

        for (transportError, failure) in expected {
            let serviceError = GrokCLIUsageService.serviceError(from: transportError)
            let sanitized = ProviderReadinessInspector.sanitize(serviceError)

            XCTAssertEqual(sanitized, failure.message, "\(transportError) lost its hint")
            XCTAssertEqual(
                sanitized.flatMap(GrokRefreshFailure.init(message:)),
                failure,
                "\(transportError) did not round-trip back to a recovery hint"
            )
        }
    }

    func testUnexpectedTransportErrorsStillSanitizeToAGenericMessage() {
        let sanitized = ProviderReadinessInspector.sanitize(
            GrokCLIUsageService.serviceError(from: URLError(.notConnectedToInternet))
        )

        XCTAssertNotNil(sanitized)
        XCTAssertNil(sanitized.flatMap(GrokRefreshFailure.init(message:)))
    }

    // MARK: - Helpers

    private func transcript(billing: String) -> [String] {
        [
            #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}"#,
            #"{"jsonrpc":"2.0","id":2,"result":{}}"#,
            billing
        ]
    }

    private static let billingNotFound =
        #"{"jsonrpc":"2.0","id":3,"error":{"code":-32601,"message":"Method not found"}}"#

    private func accountUsageTranscript(_ result: String) -> [String] {
        transcript(billing: Self.billingNotFound) + [#"{"jsonrpc":"2.0","id":4,"result":\#(result)}"#]
    }

    private func assertReplayFails(
        with expected: GrokBillingRPC.Error,
        _ transcript: [String],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try GrokBillingRPC.result(replaying: transcript), file: file, line: line) { error in
            XCTAssertEqual(error as? GrokBillingRPC.Error, expected, file: file, line: line)
        }
    }

    private func decodeResult(_ json: String) throws -> GrokBillingResult {
        try JSONDecoder().decode(GrokBillingResult.self, from: Data(json.utf8))
    }
}
