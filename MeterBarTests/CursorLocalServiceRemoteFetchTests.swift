import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// The remote fetch path stays off the main thread.
final class CursorLocalServiceRemoteFetchTests: CursorLocalServiceTestCase {
    // MARK: - Off-main fetch regression

    /// Regression for the 1.8.38 SIGSEGV entering `NSURLSession.data` during
    /// Cursor refresh: with `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` the
    /// usage-summary / sand legs ran as main-actor jobs through a *stored*
    /// fetch closure's reabstraction thunk (OpenRouter #480, Codex #328).
    /// Network + decode now run detached; probing that path from off the main
    /// actor through a stored `@Sendable` closure must still succeed.
    func testFetchRemotelyProbedThroughStoredClosureFromDetachedTask() async throws {
        let summaryJSON = """
        {
          "billingCycleStart": "2026-07-01T00:00:00Z",
          "billingCycleEnd": "2026-08-01T00:00:00Z",
          "membershipType": "pro",
          "individualUsage": {
            "plan": { "used": 10, "limit": 100 },
            "onDemand": { "used": 0, "limit": 20, "enabled": true }
          }
        }
        """
        let sandJSON = """
        {
          "currentPeriodStart": "2026-07-01T00:00:00Z",
          "nextResetTimestampUtc": "2026-07-08T00:00:00Z",
          "usagePercent": 12,
          "hasAvailableUsage": true,
          "hasNonZeroIncludedLimit": true
        }
        """

        let fetched = try await Task.detached(priority: .userInitiated) {
            let fetchData: @Sendable (URLRequest) async throws -> Data = { request in
                let path = request.url?.path ?? ""
                if path.contains("usage-summary") {
                    return Data(summaryJSON.utf8)
                }
                if path.contains("GetSandUsageStatus") {
                    return Data(sandJSON.utf8)
                }
                throw ServiceError.invalidURL
            }
            return try await CursorLocalService.fetchRemotely(
                userId: "user-test",
                token: "tok-test",
                fetchData: fetchData
            )
        }.value

        XCTAssertEqual(fetched.metrics.service, .xai)
        XCTAssertEqual(fetched.membershipType, "pro")
        XCTAssertEqual(fetched.metrics.weeklyLimit?.used, 12)
        XCTAssertEqual(fetched.metrics.additionalLimits.first?.used, 10)
        XCTAssertEqual(fetched.metrics.additionalLimits.first?.total, 100)
        XCTAssertEqual(fetched.observation?.runningTotal, 10)
    }

    /// A merged account's plan name and weekly pool come from the DashboardService
    /// reads. usage-summary still supplies on-demand and the request observation.
    func testFetchRemotelyUsesPlanNameAndUnifiedWeeklyPool() async throws {
        let summaryJSON = """
        {
          "billingCycleStart": "2026-10-01T00:00:00Z",
          "billingCycleEnd": "2026-11-01T00:00:00Z",
          "membershipType": "unified_ultra",
          "individualUsage": {
            "plan": { "autoPercentUsed": 0, "apiPercentUsed": 0 }
          }
        }
        """
        let sandJSON = """
        {
          "currentPeriodStart": "2026-10-16T10:47:06.910Z",
          "nextResetTimestampUtc": "2026-10-23T10:47:06.910Z",
          "usagePercent": 15.5,
          "hasNonZeroIncludedLimit": true,
          "isUnified": true
        }
        """
        let planJSON = """
        {
          "planInfo": {
            "planName": "Ultra",
            "includedUsagePeriod": "INCLUDED_USAGE_PERIOD_WEEKLY",
            "includedUsageResetsAt": "1792752426910"
          }
        }
        """

        let fetched = try await CursorLocalService.fetchRemotely(
            userId: "user-test",
            token: "tok-test",
            fetchData: { request in
                let path = request.url?.absoluteString ?? ""
                if path.contains("usage-summary") {
                    return Data(summaryJSON.utf8)
                }
                if path.contains("GetSandUsageStatus") {
                    return Data(sandJSON.utf8)
                }
                if path.contains("GetPlanInfo") {
                    return Data(planJSON.utf8)
                }
                throw ServiceError.invalidURL
            }
        )

        XCTAssertEqual(fetched.membershipType, "Ultra")
        XCTAssertNil(fetched.metrics.sessionLimit)
        XCTAssertEqual(fetched.metrics.weeklyLimit?.used, 15.5)
        XCTAssertEqual(fetched.metrics.weeklyLimit?.periodKind, .weekly)
        XCTAssertTrue(fetched.metrics.additionalLimits.isEmpty)
        XCTAssertNil(fetched.observation)
    }

    /// The stronger pin for the same 1.8.38 crash: even when the poll is
    /// awaited from the main actor, the stored fetch closure itself must run
    /// detached — it executing as a main-actor job is the exact hazard.
    @MainActor
    func testFetchRemotelyRunsStoredFetchClosureOffMainThread() async throws {
        nonisolated final class ThreadRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var sawMainThread = false
            private var callCount = 0
            func record() {
                lock.lock()
                defer { lock.unlock() }
                if Thread.isMainThread { sawMainThread = true }
                callCount += 1
            }
            var wasCalledOnMainThread: Bool {
                lock.lock()
                defer { lock.unlock() }
                return sawMainThread
            }
            var wasCalled: Bool {
                lock.lock()
                defer { lock.unlock() }
                return callCount > 0
            }
        }

        let summaryJSON = """
        {
          "billingCycleStart": "2026-07-01T00:00:00Z",
          "billingCycleEnd": "2026-08-01T00:00:00Z",
          "membershipType": "pro",
          "individualUsage": {
            "plan": { "used": 10, "limit": 100 },
            "onDemand": { "used": 0, "limit": 20, "enabled": true }
          }
        }
        """
        let recorder = ThreadRecorder()
        let fetchData: @Sendable (URLRequest) async throws -> Data = { request in
            recorder.record()
            let path = request.url?.path ?? ""
            if path.contains("usage-summary") {
                return Data(summaryJSON.utf8)
            }
            throw ServiceError.invalidURL
        }

        let fetched = try await CursorLocalService.fetchRemotely(
            userId: "user-test",
            token: "tok-test",
            fetchData: fetchData
        )

        XCTAssertEqual(fetched.metrics.service, .xai)
        XCTAssertTrue(recorder.wasCalled)
        XCTAssertFalse(
            recorder.wasCalledOnMainThread,
            "the stored fetch closure must never run as a main-actor job"
        )
    }
}
