import MeterBarShared
import XCTest
@testable import MeterBar

final class MuseAppReadinessTests: XCTestCase {
    private func check(_ report: ProviderReadiness, _ id: String) -> ReadinessCheck? {
        report.checks.first { $0.id == id }
    }

    func testMissingCookieFailsAuthWithAPasteRecovery() {
        let report = ProviderReadinessEvaluator.museApp(MuseAppReadinessInput(hasCookie: false))
        XCTAssertEqual(report.provider, .museApp)
        XCTAssertEqual(check(report, ReadinessCheckID.auth)?.level, .fail)
        XCTAssertNotNil(check(report, ReadinessCheckID.auth)?.recovery)
        XCTAssertEqual(check(report, ReadinessCheckID.data)?.level, .warn)
    }

    func testCookieWithoutAReadingAsksForARefresh() {
        let report = ProviderReadinessEvaluator.museApp(MuseAppReadinessInput(hasCookie: true))
        XCTAssertEqual(check(report, ReadinessCheckID.auth)?.level, .pass)
        XCTAssertEqual(check(report, ReadinessCheckID.data)?.level, .warn)
        XCTAssertTrue(check(report, ReadinessCheckID.data)?.recovery?.contains("meterbar refresh") == true)
    }

    func testOnlyAReadablePlanPassesAndTheOthersSayWhy() {
        for support in [MuseAppAccountSupport.readable, .unlimited, .notReported] {
            let report = ProviderReadinessInspector.museAppReport(
                refreshError: nil,
                hasCookie: { true },
                support: { support },
                wasRejected: { false }
            )
            let data = check(report, ReadinessCheckID.data)
            XCTAssertEqual(data?.level, support == .readable ? .pass : .warn, support.rawValue)
            XCTAssertEqual(data?.detail, support.message)
        }
    }

    func testARejectedSessionIsNotCalledReadable() {
        let report = ProviderReadinessInspector.museAppReport(
            refreshError: .notAuthenticated,
            hasCookie: { true },
            support: { .readable },
            wasRejected: { false }
        )
        XCTAssertEqual(check(report, ReadinessCheckID.auth)?.level, .fail)
        XCTAssertEqual(check(report, ReadinessCheckID.auth)?.detail, "The muse.ai session has expired.")
        XCTAssertEqual(check(report, ReadinessCheckID.data)?.level, .warn)
    }

    /// `meterbar doctor` runs without the app's refresh errors.
    func testAnEarlierRejectionStillAsksForAFreshCookie() {
        let report = ProviderReadinessInspector.museAppReport(
            hasCookie: { true },
            support: { nil },
            wasRejected: { true }
        )
        XCTAssertEqual(check(report, ReadinessCheckID.auth)?.level, .fail)
        XCTAssertEqual(check(report, ReadinessCheckID.auth)?.detail, "The muse.ai session has expired.")
    }

    func testSupportTokensAreStable() {
        XCTAssertEqual(MuseAppAccountSupport.readable.rawValue, "readable")
        XCTAssertEqual(MuseAppAccountSupport.unlimited.rawValue, "unlimited")
        XCTAssertEqual(MuseAppAccountSupport.notReported.rawValue, "notReported")
    }
}
