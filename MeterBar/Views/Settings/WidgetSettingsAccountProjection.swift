import MeterBarShared
import SwiftUI

// MARK: - Widget settings account projection

struct WidgetSettingsAccountOption: Equatable, Identifiable {
    let id: WidgetAccountIdentifier
    let service: ServiceType
    let name: String
}

enum WidgetSettingsAccountProjection {
    static func options(
        enabledServices: Set<ServiceType>,
        claudeAccounts: [ClaudeCodeAccount],
        codexAccounts: [CodexAccount],
        grokAccounts: [GrokAccount] = [],
        openRouterAccounts: [OpenRouterAccount] = []
    ) -> [WidgetSettingsAccountOption] {
        ServiceType.allCases.flatMap { service -> [WidgetSettingsAccountOption] in
            guard enabledServices.contains(service) else { return [] }

            switch service {
            case .claudeCode:
                return claudeAccounts.filter(\.isEnabled).map {
                    WidgetSettingsAccountOption(
                        id: .account(service: service, id: $0.id),
                        service: service,
                        name: $0.name
                    )
                }
            case .codexCli:
                return codexAccounts.filter(\.isEnabled).map {
                    WidgetSettingsAccountOption(
                        id: .account(service: service, id: $0.id),
                        service: service,
                        name: $0.name
                    )
                }
            case .xai:
                return grokAccounts.filter(\.isEnabled).map {
                    WidgetSettingsAccountOption(
                        id: .account(service: service, id: $0.id),
                        service: service,
                        name: $0.name
                    )
                }
            case .openRouter:
                // One widget row per managed key, like every other
                // account-aware provider.
                return openRouterAccounts.filter(\.isEnabled).map {
                    WidgetSettingsAccountOption(
                        id: .account(service: service, id: $0.id),
                        service: service,
                        name: $0.name
                    )
                }
            case .kimiCode,
                 .zaiCodingPlan,
                 .githubCopilot,
                 .museCode,
                 .museApp,
                 .claudePlatform,
                 .antigravity:
                return [
                    WidgetSettingsAccountOption(
                        id: .provider(service),
                        service: service,
                        name: service.displayName
                    )
                ]
            }
        }
    }
}

enum WidgetSettingsSelection {
    static func contains(
        _ identifier: WidgetAccountIdentifier,
        selection: WidgetAccountSelection
    ) -> Bool {
        switch selection.mode {
        case .all:
            return true
        case .explicit:
            return selection.explicitIdentifiers.contains(identifier)
        }
    }

    static func toggling(
        _ identifier: WidgetAccountIdentifier,
        isSelected: Bool,
        selection: WidgetAccountSelection,
        availableIdentifiers: Set<WidgetAccountIdentifier>
    ) -> WidgetAccountSelection {
        var selected = selection.mode == .all
            ? availableIdentifiers
            : selection.explicitIdentifiers.intersection(availableIdentifiers)

        if isSelected {
            selected.insert(identifier)
        } else {
            selected.remove(identifier)
        }

        return selected == availableIdentifiers && !availableIdentifiers.isEmpty
            ? .all
            : .explicit(selected)
    }
}
