import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// `--provider` is a substring filter shared by `meterbar usage` and
/// `meterbar doctor`. A filter that matches nothing selects nothing, and both
/// commands say so — an empty report otherwise reads like "no quota data".
final class CLIProviderFilterTests: XCTestCase {
    func testNoFilterSelectsEveryProvider() {
        XCTAssertEqual(CLIProviderFilter.select(nil), Set(ServiceType.allCases))
        XCTAssertEqual(CLIProviderFilter.select(""), Set(ServiceType.allCases))
        XCTAssertEqual(CLIProviderFilter.select("   "), Set(ServiceType.allCases))
    }

    func testFilterMatchesRawValueOrDisplayNameCaseInsensitively() {
        XCTAssertEqual(CLIProviderFilter.select("claude"), [.claudeCode])
        XCTAssertEqual(CLIProviderFilter.select("CLAUDE"), [.claudeCode])
        XCTAssertEqual(CLIProviderFilter.select(" Cursor "), [.xai])
        XCTAssertEqual(CLIProviderFilter.select("router"), [.openRouter])
        XCTAssertEqual(CLIProviderFilter.select("kimi"), [.kimiCode])
        XCTAssertEqual(CLIProviderFilter.select("Kimi Code"), [.kimiCode])
        XCTAssertEqual(ServiceType.kimiCode.cliIdentifier, "kimi")
        XCTAssertEqual(CLIProviderFilter.select("z.ai"), [.zaiCodingPlan])
        XCTAssertEqual(CLIProviderFilter.select("glm"), [.zaiCodingPlan])
        XCTAssertEqual(ServiceType.zaiCodingPlan.cliIdentifier, "zai")
        XCTAssertEqual(CLIProviderFilter.select("copilot"), [.githubCopilot])
        XCTAssertEqual(CLIProviderFilter.select("github"), [.githubCopilot])
        XCTAssertEqual(ServiceType.githubCopilot.cliIdentifier, "copilot")
        XCTAssertEqual(CLIProviderFilter.select("muse-code"), [.museCode])
        XCTAssertEqual(CLIProviderFilter.select("muse"), [.museCode, .museApp])
        XCTAssertEqual(CLIProviderFilter.select("muse-app"), [.museApp])
        XCTAssertEqual(ServiceType.museApp.cliIdentifier, "muse-app")
        XCTAssertEqual(ServiceType.museCode.cliIdentifier, "muse-code")
        XCTAssertEqual(CLIProviderFilter.select("claude-platform"), [.claudePlatform])
        XCTAssertEqual(CLIProviderFilter.select("platform"), [.claudePlatform])
        XCTAssertEqual(ServiceType.claudePlatform.cliIdentifier, "claude-platform")
        XCTAssertEqual(CLIProviderFilter.select("antigravity"), [.antigravity])
        XCTAssertEqual(CLIProviderFilter.select("gravity"), [.antigravity])
        XCTAssertEqual(ServiceType.antigravity.cliIdentifier, "antigravity")
    }

    func testXAIAnswersToItsTokenAndBothRetiredTokens() {
        for token in ["xai", "XAI", "grok", "Grok", "cursor", " Cursor "] {
            XCTAssertEqual(CLIProviderFilter.select(token), [.xai], token)
        }
        XCTAssertEqual(ServiceType.xai.cliIdentifier, "xai")
        let metrics: [ServiceType: UsageMetrics] = [.claudeCode: metric(.claudeCode), .xai: metric(.xai)]
        XCTAssertEqual(Set(CLIProviderFilter.apply("grok", to: metrics).keys), [.xai])
    }

    func testTheClaudeTokenStaysClaudeCodeOnly() {
        XCTAssertEqual(CLIProviderFilter.select("claude"), [.claudeCode])
        XCTAssertEqual(CLIProviderFilter.select("Claude"), [.claudeCode])
        let metrics: [ServiceType: UsageMetrics] = [
            .claudeCode: MetricsFixtures.claudeCode(),
            .claudePlatform: MetricsFixtures.claudePlatform()
        ]
        XCTAssertEqual(Set(CLIProviderFilter.apply("claude", to: metrics).keys), [.claudeCode])
        XCTAssertEqual(Set(CLIProviderFilter.apply("claude-platform", to: metrics).keys), [.claudePlatform])
    }

    func testAnUnmatchedFilterSelectsNothingRatherThanEverything() {
        XCTAssertTrue(CLIProviderFilter.select("clod").isEmpty)
        XCTAssertTrue(CLIProviderFilter.select("gpt-4").isEmpty)
    }

    func testTheEmptySelectionMessageIsSharedSoBothCommandsAgree() {
        XCTAssertFalse(CLIProviderFilter.noMatchesMessage.isEmpty)
    }

    func testAnEmptyReportBlamesTheTypoOnlyWhenTheFilterNamesNoProvider() {
        XCTAssertEqual(CLIProviderFilter.emptyReportMessage(for: "clod"), CLIProviderFilter.noMatchesMessage)
        XCTAssertEqual(CLIProviderFilter.emptyReportMessage(for: "gpt-4"), CLIProviderFilter.noMatchesMessage)
    }

    func testAKnownProviderWithNoCachedDataSaysSoInsteadOfDenyingItExists() {
        let message = CLIProviderFilter.emptyReportMessage(for: "cursor")

        XCTAssertNotEqual(message, CLIProviderFilter.noMatchesMessage)
        XCTAssertTrue(message.contains(ServiceType.xai.displayName), message)
        XCTAssertTrue(message.contains("meterbar refresh"), message)
    }

    func testTheEmptyReportMessageNamesEveryProviderTheFilterSelected() {
        // "code" matches more than one provider, so the advice has to cover
        // all of them rather than pick one arbitrarily.
        let selected = CLIProviderFilter.select("code")
        XCTAssertGreaterThan(selected.count, 1)

        let message = CLIProviderFilter.emptyReportMessage(for: "code")
        for service in selected {
            XCTAssertTrue(message.contains(service.displayName), "\(service) missing from: \(message)")
        }
    }

    /// Labels lost the company name, but scripts that filter on the old ones keep working.
    func testRetiredDisplayNamesStillSelectTheirProvider() {
        XCTAssertEqual(CLIProviderFilter.select("OpenAI Codex"), [.codexCli])
        XCTAssertEqual(CLIProviderFilter.select("Z.ai GLM Coding Plan"), [.zaiCodingPlan])
        XCTAssertEqual(CLIProviderFilter.select("Google Antigravity"), [.antigravity])
    }

    func testSelectionFiltersACachedMetricsSnapshot() {
        let metrics: [ServiceType: UsageMetrics] = [
            .claudeCode: metric(.claudeCode),
            .xai: metric(.xai)
        ]

        XCTAssertEqual(Set(CLIProviderFilter.apply("cursor", to: metrics).keys), [.xai])
        XCTAssertEqual(Set(CLIProviderFilter.apply(nil, to: metrics).keys), [.claudeCode, .xai])
        XCTAssertTrue(CLIProviderFilter.apply("clod", to: metrics).isEmpty)
    }

    private func metric(_ service: ServiceType) -> UsageMetrics {
        UsageMetrics(
            service: service,
            weeklyLimit: UsageLimit(used: 1, total: 100, resetTime: nil),
            lastUpdated: Date()
        )
    }
}
