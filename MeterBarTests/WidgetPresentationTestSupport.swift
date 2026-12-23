import Foundation
import MeterBarShared
import XCTest

/// Fixtures shared by the `WidgetPresentation` test classes.
class WidgetPresentationTestCase: XCTestCase {
    let now = Date(timeIntervalSinceReferenceDate: 1_000_000)

    func presentation(
        metrics: [ServiceType: UsageMetrics],
        accountMetrics: [AccountUsageSnapshot] = [],
        preferences: WidgetPreferences = .defaults,
        family: WidgetPresentationFamily = .large,
        stalenessThreshold: TimeInterval = WidgetPresentationPlanner.defaultStalenessThreshold
    ) -> WidgetPresentation {
        WidgetPresentationPlanner.makePresentation(
            metrics: metrics,
            accountMetrics: accountMetrics,
            preferences: preferences,
            family: family,
            now: now,
            stalenessThreshold: stalenessThreshold
        )
    }

    func makeMetrics(
        _ service: ServiceType,
        sessionUsed: Double? = nil,
        weeklyUsed: Double? = nil,
        codeReviewUsed: Double? = nil,
        total: Double = 100,
        modelLimitLabel: String? = nil,
        resetTime: Date? = nil,
        lastUpdated: Date? = nil,
        additionalLimits: [UsageLimit] = []
    ) -> UsageMetrics {
        UsageMetrics(
            service: service,
            sessionLimit: sessionUsed.map {
                UsageLimit(used: $0, total: total, resetTime: resetTime)
            },
            weeklyLimit: weeklyUsed.map {
                UsageLimit(used: $0, total: total, resetTime: resetTime)
            },
            codeReviewLimit: codeReviewUsed.map {
                UsageLimit(used: $0, total: total, resetTime: resetTime)
            },
            modelLimitLabel: modelLimitLabel,
            additionalLimits: additionalLimits,
            lastUpdated: lastUpdated ?? now
        )
    }
}
