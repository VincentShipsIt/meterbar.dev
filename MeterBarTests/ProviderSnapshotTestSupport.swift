import XCTest
@testable import MeterBar
import MeterBarShared

/// Fixtures shared by the `ProviderSnapshot` test classes.
class ProviderSnapshotTestCase: XCTestCase {
    func makeMetrics(
        service: ServiceType,
        session: Double? = nil,
        weekly: Double? = nil,
        codeReview: Double? = nil,
        modelLimitLabel: String? = nil,
        extraUsage: ExtraUsageStatus? = nil
    ) -> UsageMetrics {
        UsageMetrics(
            service: service,
            sessionLimit: session.map { UsageLimit(used: $0, total: 100, resetTime: nil) },
            weeklyLimit: weekly.map { UsageLimit(used: $0, total: 100, resetTime: nil) },
            codeReviewLimit: codeReview.map { UsageLimit(used: $0, total: 100, resetTime: nil) },
            modelLimitLabel: modelLimitLabel,
            extraUsage: extraUsage
        )
    }

    func makeInput(
        metrics: [ServiceType: UsageMetrics] = [:],
        codexAccounts: [CodexAccount] = [.defaultAccount],
        codexAccountMetrics: [UUID: UsageMetrics] = [:],
        grokAccounts: [GrokAccount] = [.defaultAccount],
        grokAccountMetrics: [UUID: UsageMetrics] = [:],
        claudeAccounts: [ClaudeCodeAccount] = [.defaultAccount],
        claudeAccountMetrics: [UUID: UsageMetrics] = [:],
        openRouterAccounts: [OpenRouterAccount] = [.defaultAccount],
        openRouterAccountMetrics: [UUID: UsageMetrics] = [:],
        enabledServices: Set<ServiceType> = Set(ServiceType.allCases),
        codexAccountAccess: [UUID: Bool] = [:],
        codexCliHasAccess: Bool = false
    ) -> ProviderSnapshotBuilder.Input {
        ProviderSnapshotBuilder.Input(
            metrics: metrics,
            codexAccounts: codexAccounts,
            codexAccountMetrics: codexAccountMetrics,
            codexAccountAccess: codexAccountAccess,
            grokAccounts: grokAccounts,
            grokAccountMetrics: grokAccountMetrics,
            claudeAccounts: claudeAccounts,
            claudeAccountMetrics: claudeAccountMetrics,
            enabledServices: enabledServices,
            codexCliHasAccess: codexCliHasAccess,
            openRouterAccounts: openRouterAccounts,
            openRouterAccountMetrics: openRouterAccountMetrics,
            openRouterAccountAccess: openRouterAccounts.reduce(into: [:]) {
                $0[$1.id] = true
            }
        )
    }
}
