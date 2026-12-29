import MeterBarShared
import SwiftUI

// MARK: - Widget preview data

struct WidgetSettingsPreviewData {
    let metrics: [ServiceType: UsageMetrics]
    let accountMetrics: [AccountUsageSnapshot]
    let usesPlaceholders: Bool

    static func make(
        options: [WidgetSettingsAccountOption],
        metrics: [ServiceType: UsageMetrics],
        claudeAccountMetrics: [UUID: UsageMetrics],
        codexAccountMetrics: [UUID: UsageMetrics],
        grokAccountMetrics: [UUID: UsageMetrics] = [:],
        now: Date = Date()
    ) -> Self {
        let optionIDs = Set(options.map(\.id))
        let providerServices = Set(options.compactMap { option -> ServiceType? in
            option.id == .provider(option.service) ? option.service : nil
        })
        let filteredMetrics = metrics.filter { providerServices.contains($0.key) && $0.value.hasData }
        let filteredAccountMetrics = options.compactMap { option -> AccountUsageSnapshot? in
            guard let accountID = accountUUID(from: option.id) else { return nil }
            let accountMetrics: UsageMetrics?
            switch option.service {
            case .claudeCode:
                accountMetrics = claudeAccountMetrics[accountID]
            case .codexCli:
                accountMetrics = codexAccountMetrics[accountID]
            case .xai:
                accountMetrics = grokAccountMetrics[accountID]
            case .openRouter,
                 .kimiCode,
                 .zaiCodingPlan,
                 .githubCopilot,
                 .museCode,
                 .museApp,
                 .claudePlatform,
                 .antigravity:
                accountMetrics = nil
            }
            guard optionIDs.contains(option.id), let accountMetrics, accountMetrics.hasData else {
                return nil
            }
            return AccountUsageSnapshot(id: accountID, name: option.name, metrics: accountMetrics)
        }

        if !filteredMetrics.isEmpty || !filteredAccountMetrics.isEmpty {
            return Self(
                metrics: filteredMetrics,
                accountMetrics: filteredAccountMetrics,
                usesPlaceholders: false
            )
        }

        var placeholderMetrics: [ServiceType: UsageMetrics] = [:]
        var placeholderAccountMetrics: [AccountUsageSnapshot] = []
        for (index, option) in options.enumerated() {
            let sample = sampleMetrics(
                service: option.service,
                index: index,
                now: now
            )
            if option.id == .provider(option.service) {
                placeholderMetrics[option.service] = sample
            } else if let id = accountUUID(from: option.id) {
                placeholderAccountMetrics.append(
                    AccountUsageSnapshot(id: id, name: option.name, metrics: sample)
                )
            }
        }
        return Self(
            metrics: placeholderMetrics,
            accountMetrics: placeholderAccountMetrics,
            usesPlaceholders: !options.isEmpty
        )
    }

    private static func accountUUID(from identifier: WidgetAccountIdentifier) -> UUID? {
        let components = identifier.rawValue.split(separator: ":", maxSplits: 2)
        guard components.count == 3, components[0] == "account" else { return nil }
        return UUID(uuidString: String(components[2]))
    }

    private static func sampleMetrics(
        service: ServiceType,
        index: Int,
        now: Date
    ) -> UsageMetrics {
        let used = [28.0, 54.0, 76.0, 41.0, 63.0][index % 5]
        if service == .claudePlatform || service == .museApp {
            return UsageMetrics(
                service: service,
                weeklyLimit: UsageLimit(used: used, total: 100, resetTime: nil),
                lastUpdated: now
            )
        }
        return UsageMetrics(
            service: service,
            sessionLimit: UsageLimit(
                used: max(10, used - 12),
                total: 100,
                resetTime: now.addingTimeInterval(90 * 60),
                windowSeconds: 5 * 60 * 60
            ),
            weeklyLimit: UsageLimit(
                used: used,
                total: 100,
                resetTime: now.addingTimeInterval(3 * 24 * 60 * 60),
                windowSeconds: 7 * 24 * 60 * 60
            ),
            codeReviewLimit: service == .claudeCode
                ? UsageLimit(
                    used: min(92, used + 8),
                    total: 100,
                    resetTime: now.addingTimeInterval(5 * 24 * 60 * 60),
                    windowSeconds: 7 * 24 * 60 * 60
                )
                : nil,
            lastUpdated: now
        )
    }
}
