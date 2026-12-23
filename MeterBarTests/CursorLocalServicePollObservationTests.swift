import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// Usage observations derived from a summary poll.
final class CursorLocalServicePollObservationTests: CursorLocalServiceTestCase {
    // MARK: - Poll observations

    /// The single most important assertion about Cursor in this codebase.
    /// `/api/usage-summary` carries no currency field anywhere — `plan.used`,
    /// `plan.limit` and the on-demand figures are all integer counts against a
    /// plan allowance — so the observation is `.requests`. Flipping this to
    /// `.usd` would publish a request count as dollars in the spend chart, the
    /// dashboard total, and the share card.
    func testSummaryObservesPlanUsageAsRequestsNotDollars() throws {
        let json = """
        {
          "billingCycleStart": "2026-07-01T00:00:00Z",
          "billingCycleEnd": "2026-08-01T00:00:00Z",
          "individualUsage": {
            "plan": { "used": 137, "limit": 750 },
            "onDemand": { "used": 4, "limit": 20, "enabled": true }
          }
        }
        """
        let observedAt = Date(timeIntervalSince1970: 1_780_000_000)

        let observation = try XCTUnwrap(CursorUsageParser.observation(try decodeSummary(json), at: observedAt))

        XCTAssertEqual(observation.provider, .xai)
        XCTAssertEqual(observation.unit, .requests)
        XCTAssertEqual(observation.runningTotal, 137)
        XCTAssertEqual(observation.observedAt, observedAt)
        XCTAssertEqual(observation.dayBoundary, .local, "deltas are dated when MeterBar saw them")
    }

    /// On-demand spend is billed separately and counted separately, so adding it
    /// to the plan count would produce a number in neither unit. It is left out
    /// rather than folded in.
    func testOnDemandUsageIsNotAddedToThePlanCount() throws {
        let json = """
        {
          "individualUsage": {
            "plan": { "used": 100, "limit": 500 },
            "onDemand": { "used": 25, "limit": 50, "enabled": true }
          }
        }
        """

        let observation = try XCTUnwrap(CursorUsageParser.observation(try decodeSummary(json), at: Date()))

        XCTAssertEqual(observation.runningTotal, 100)
    }

    /// Cursor publishes no per-day figure at all, so there is nothing
    /// authoritative to prefer over the poll-to-poll delta.
    func testSummaryPublishesNoAuthoritativeDailyTotal() throws {
        let json = #"{ "individualUsage": { "plan": { "used": 3, "limit": 500 } } }"#

        let observation = try XCTUnwrap(CursorUsageParser.observation(try decodeSummary(json), at: Date()))

        XCTAssertNil(observation.authoritativeDailyTotal)
    }

    /// A payload with no plan counter is not a reading of zero, and must not be
    /// reported as one: the ledger reads a drop as a billing-cycle reset and
    /// re-baselines, so the next complete poll would charge the whole
    /// cycle-to-date count to a single day.
    func testMissingPlanCounterYieldsNoObservationRatherThanZero() throws {
        XCTAssertNil(CursorUsageParser.observation(try decodeSummary("{}"), at: Date()))
        XCTAssertNil(
            CursorUsageParser.observation(try decodeSummary(#"{ "individualUsage": {} }"#), at: Date())
        )
    }

    func testEmptySummaryStillYieldsNoObservationWithTeamFallback() throws {
        XCTAssertNil(CursorUsageParser.observation(try decodeSummary("{}"), at: Date()))
    }

    func testSummaryObservesTeamPlanRunningTotal() throws {
        let json = """
        {
          "teamUsage": {
            "plan": { "used": 612, "limit": 1500 }
          }
        }
        """
        let observedAt = Date(timeIntervalSince1970: 1_780_000_000)

        let observation = try XCTUnwrap(CursorUsageParser.observation(try decodeSummary(json), at: observedAt))

        XCTAssertEqual(observation.runningTotal, 612)
        XCTAssertEqual(observation.unit, .requests)
        XCTAssertEqual(observation.observedAt, observedAt)
    }

    /// A published zero is a real reading, though — the start of a billing cycle
    /// — and still establishes the baseline the next poll differences against.
    func testExplicitZeroPlanCounterIsStillObserved() throws {
        let json = #"{ "individualUsage": { "plan": { "used": 0, "limit": 500 } } }"#

        let observation = try XCTUnwrap(CursorUsageParser.observation(try decodeSummary(json), at: Date()))

        XCTAssertEqual(observation.runningTotal, 0)
        XCTAssertEqual(observation.unit, .requests)
    }

    func testTwoPoolPercentPayloadYieldsNoRequestObservation() throws {
        let json = """
        {
          "individualUsage": {
            "plan": {
              "used": 495,
              "limit": 500,
              "autoPercentUsed": 4,
              "apiPercentUsed": 64
            }
          }
        }
        """

        XCTAssertNil(CursorUsageParser.observation(try decodeSummary(json), at: Date()))
    }
}
