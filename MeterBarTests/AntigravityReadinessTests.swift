import MeterBarShared
import XCTest

final class AntigravityReadinessTests: XCTestCase {
    func testMissingCLIUsesTheAuthoredSentenceAndAnInstallRecovery() {
        let report = ProviderReadinessEvaluator.antigravity(AntigravityReadinessInput(probe: .notInstalled))
        XCTAssertEqual(report.provider, .antigravity)
        let installed = report.checks.first { $0.id == ReadinessCheckID.installed }
        XCTAssertEqual(installed?.level, .fail)
        XCTAssertEqual(installed?.detail, AntigravityCopy.notInstalled)
        XCTAssertNotNil(installed?.recovery)
    }

    func testDisabledProviderDoesNotClaimAnInstalledCLI() {
        let report = ProviderReadinessEvaluator.antigravity(AntigravityReadinessInput(probe: .disabled))
        XCTAssertTrue(report.checks.contains { $0.detail == "Antigravity is off." })
        XCTAssertFalse(report.checks.contains { $0.level == .pass && $0.id == ReadinessCheckID.installed })
    }

    func testInstalledCLICanReadUsageAndNamesTheMinimumVersion() {
        let report = ProviderReadinessEvaluator.antigravity(AntigravityReadinessInput(probe: .installed))
        XCTAssertTrue(report.checks.contains { $0.id == ReadinessCheckID.installed && $0.level == .pass })
        let data = report.checks.first { $0.id == ReadinessCheckID.data }
        XCTAssertEqual(data?.level, .pass)
        XCTAssertTrue(data?.detail.contains(AntigravityCopy.minimumVersion) == true)
    }

    func testReadinessNeverMentionsACredentialPathOrAccount() {
        for probe in [AntigravityCLIProbe.disabled, .notInstalled, .installed] {
            let report = ProviderReadinessEvaluator.antigravity(AntigravityReadinessInput(probe: probe))
            let details = report.checks.map(\.detail).joined(separator: "\n")
            XCTAssertFalse(details.contains("@"))
            XCTAssertFalse(details.contains("oauth"))
            XCTAssertFalse(details.contains("Credential Manager"))
        }
    }

    func testRefreshFailureIsCarriedOnTheRefreshCheck() {
        let report = ProviderReadinessEvaluator.antigravity(
            AntigravityReadinessInput(probe: .installed, refreshError: "Request failed")
        )
        let refresh = report.checks.first { $0.id == ReadinessCheckID.refresh }
        XCTAssertEqual(refresh?.level, .fail)
        XCTAssertEqual(refresh?.detail, "Last refresh failed: Request failed")
    }
}
