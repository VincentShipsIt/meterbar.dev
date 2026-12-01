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
        let report = ProviderReadinessEvaluator.antigravity(
            AntigravityReadinessInput(probe: .installed, hasUsage: true)
        )
        XCTAssertTrue(report.checks.contains { $0.id == ReadinessCheckID.installed && $0.level == .pass })
        XCTAssertEqual(report.checks.first { $0.id == ReadinessCheckID.auth }?.level, .pass)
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

    func testInstallationAloneNeverClaimsASignIn() {
        let report = ProviderReadinessEvaluator.antigravity(AntigravityReadinessInput(probe: .installed))
        XCTAssertEqual(report.checks.first { $0.id == ReadinessCheckID.auth }?.level, .warn)
        XCTAssertEqual(report.checks.first { $0.id == ReadinessCheckID.data }?.level, .warn)
        XCTAssertFalse(report.needsSetup)
    }

    func testSignInRejectionFailsTheSetupCheckSoTheProviderJoinsTheChecklist() {
        let report = ProviderReadinessEvaluator.antigravity(
            AntigravityReadinessInput(probe: .installed, refreshError: "Not authenticated", hasUsage: true)
        )
        let auth = report.checks.first { $0.id == ReadinessCheckID.auth }
        XCTAssertEqual(auth?.level, .fail)
        XCTAssertNotNil(auth?.recovery)
        XCTAssertNotEqual(report.checks.first { $0.id == ReadinessCheckID.data }?.level, .pass)
        XCTAssertTrue(report.needsSetup)
    }

    func testOtherRefreshFailureNeverLeavesUsageReadable() {
        let report = ProviderReadinessEvaluator.antigravity(
            AntigravityReadinessInput(probe: .installed, refreshError: "Request failed", hasUsage: true)
        )
        XCTAssertEqual(report.checks.first { $0.id == ReadinessCheckID.data }?.level, .fail)
        XCTAssertNotEqual(report.checks.first { $0.id == ReadinessCheckID.auth }?.level, .pass)
        XCTAssertTrue(report.needsSetup)
    }

    func testATimedOutRefreshIsNotASetupProblem() {
        for hasUsage in [true, false] {
            let report = ProviderReadinessEvaluator.antigravity(
                AntigravityReadinessInput(probe: .installed, refreshError: "Request timed out", hasUsage: hasUsage)
            )
            let data = report.checks.first { $0.id == ReadinessCheckID.data }
            XCTAssertEqual(data?.level, .warn)
            XCTAssertEqual(data?.detail, "The last `agy` run timed out. MeterBar will retry on the next refresh.")
            XCTAssertEqual(report.checks.first { $0.id == ReadinessCheckID.auth }?.level, .warn)
            XCTAssertEqual(report.checks.first { $0.id == ReadinessCheckID.refresh }?.level, .fail)
            XCTAssertFalse(report.needsSetup)
        }
    }

    func testUnreadableOutputStillNeedsSetup() {
        let report = ProviderReadinessEvaluator.antigravity(
            AntigravityReadinessInput(probe: .installed, refreshError: "Could not parse the provider response")
        )
        XCTAssertEqual(report.checks.first { $0.id == ReadinessCheckID.data }?.level, .fail)
        XCTAssertTrue(report.needsSetup)
    }
}
