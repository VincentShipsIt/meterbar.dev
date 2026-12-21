import MeterBarShared
import SwiftUI

// MARK: - WidgetSettingsView

struct WidgetSettingsView: View {
    @StateObject private var preferencesStore = WidgetPreferencesStore.shared
    @StateObject private var dataManager = UsageDataManager.shared
    @StateObject private var claudeAccountStore = ClaudeCodeAccountStore.shared
    @StateObject private var codexAccountStore = CodexAccountStore.shared
    @StateObject private var grokAccountStore = GrokAccountStore.shared
    @StateObject private var openRouterAccountStore = OpenRouterAccountStore.shared
    @StateObject private var providerVisibility = ProviderVisibilityStore.shared
    @State private var previewAppearance: WidgetSettingsPreviewAppearance = .light

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            accountsSection
            presentationSection
            previewsSection
            addWidgetSection
        }
        .onAppear(perform: reconcileExplicitSelection)
        .onChange(of: accountOptions) {
            reconcileExplicitSelection()
        }
    }

    private var accountOptions: [WidgetSettingsAccountOption] {
        WidgetSettingsAccountProjection.options(
            enabledServices: providerVisibility.enabledServices,
            claudeAccounts: claudeAccountStore.accounts,
            codexAccounts: codexAccountStore.accounts,
            grokAccounts: grokAccountStore.accounts,
            openRouterAccounts: openRouterAccountStore.accounts
        )
    }

    private var availableIdentifiers: Set<WidgetAccountIdentifier> {
        Set(accountOptions.map(\.id))
    }

    private var groupedAccountOptions: [(service: ServiceType, options: [WidgetSettingsAccountOption])] {
        ServiceType.allCases.compactMap { service in
            let options = accountOptions.filter { $0.service == service }
            return options.isEmpty ? nil : (service, options)
        }
    }

    private var accountsSection: some View {
        SettingsPanelSection(
            title: "Accounts",
            systemImage: "person.2",
            color: MeterBarTheme.appAccent
        ) {
            SettingsRowView(
                title: "Show all enabled",
                detail: "New enabled accounts are included automatically."
            ) {
                Toggle("Show all enabled", isOn: selectAllBinding)
                    .labelsHidden()
                    .meterBarSwitch()
                    .disabled(accountOptions.isEmpty)
            }

            if accountOptions.isEmpty {
                EmptyStateCard(
                    systemImage: "person.crop.circle.badge.exclamationmark",
                    title: "No enabled accounts",
                    message: "Enable a provider and account in General or Providers settings."
                )
            } else {
                ForEach(groupedAccountOptions, id: \.service) { group in
                    SettingsDivider()
                    Text(group.service.displayName)
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(.secondary)

                    ForEach(group.options) { option in
                        SettingsRowView(title: option.name) {
                            Toggle(
                                option.name,
                                isOn: accountSelectionBinding(for: option.id)
                            )
                            .labelsHidden()
                            .meterBarSwitch()
                        }
                    }
                }
            }
        }
    }

    private var presentationSection: some View {
        SettingsPanelSection(
            title: "Presentation",
            systemImage: "slider.horizontal.3",
            color: MeterBarTheme.appAccent
        ) {
            SettingsRowView(
                title: "Usage value",
                detail: "Show how much quota is used or remains."
            ) {
                Picker("Usage value", selection: displayModeBinding) {
                    ForEach(WidgetUsageDisplayMode.allCases, id: \.self) { mode in
                        Text(mode.settingsTitle).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }

            SettingsDivider()
            Text("Quota windows")
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundStyle(.secondary)

            ForEach(WidgetQuotaWindow.allCases, id: \.self) { window in
                SettingsRowView(title: window.settingsTitle) {
                    Toggle(
                        window.settingsTitle,
                        isOn: quotaWindowBinding(for: window)
                    )
                    .labelsHidden()
                    .meterBarSwitch()
                }
            }

            SettingsDivider()
            SettingsRowView(title: "Reset times") {
                Toggle("Reset times", isOn: showsResetTimeBinding)
                    .labelsHidden()
                    .meterBarSwitch()
            }

            SettingsRowView(title: "Data freshness") {
                Toggle("Data freshness", isOn: showsFreshnessBinding)
                    .labelsHidden()
                    .meterBarSwitch()
            }

            SettingsRowView(title: "Account order") {
                Picker("Account order", selection: accountOrderingBinding) {
                    ForEach(WidgetAccountOrdering.allCases, id: \.self) { ordering in
                        Text(ordering.settingsTitle).tag(ordering)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }
        }
    }

    private var previewsSection: some View {
        SettingsPanelSection(
            title: "Previews",
            systemImage: "rectangle.3.group",
            color: MeterBarTheme.appAccent
        ) {
            SettingsRowView(
                title: "Appearance",
                detail: "Check contrast across macOS widget rendering styles."
            ) {
                Picker("Appearance", selection: $previewAppearance) {
                    ForEach(WidgetSettingsPreviewAppearance.allCases) { appearance in
                        Text(appearance.title).tag(appearance)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }

            if previewData.usesPlaceholders {
                SettingsNotice(
                    text: "Previewing sample values until cached usage is available.",
                    color: .secondary
                )
            }

            WidgetSettingsPreviewGallery(
                data: previewData,
                preferences: preferencesStore.preferences,
                appearance: previewAppearance
            )
        }
    }

    private var addWidgetSection: some View {
        SettingsPanelSection(
            title: "Add MeterBar to macOS",
            systemImage: "plus.rectangle.on.rectangle",
            color: MeterBarTheme.appAccent
        ) {
            SettingsNotice(
                text: "1. Control-click the desktop and choose Edit Widgets.",
                color: .primary
            )
            SettingsNotice(
                text: "2. Search for MeterBar, choose Usage or Burn Down, then drag a supported size into place.",
                color: .primary
            )
            SettingsNotice(
                text: "Usage supports Small, Medium, and Large. Burn Down supports Small and Medium.",
                color: .secondary
            )
            SettingsNotice(
                text: "macOS owns widget placement; MeterBar cannot add or move widgets for you.",
                color: .secondary
            )
        }
    }

    private var previewData: WidgetSettingsPreviewData {
        WidgetSettingsPreviewData.make(
            options: accountOptions,
            metrics: dataManager.metrics,
            claudeAccountMetrics: dataManager.claudeCodeAccountMetrics,
            codexAccountMetrics: dataManager.codexAccountMetrics,
            grokAccountMetrics: dataManager.grokAccountMetrics
        )
    }

    private var selectAllBinding: Binding<Bool> {
        Binding(
            get: { preferencesStore.preferences.accountSelection.mode == .all },
            set: { selectsAll in
                if selectsAll {
                    preferencesStore.selectAllAccounts()
                } else {
                    preferencesStore.setSelectedAccounts([])
                }
            }
        )
    }

    private func accountSelectionBinding(
        for identifier: WidgetAccountIdentifier
    ) -> Binding<Bool> {
        Binding(
            get: {
                WidgetSettingsSelection.contains(
                    identifier,
                    selection: preferencesStore.preferences.accountSelection
                )
            },
            set: { isSelected in
                let selection = WidgetSettingsSelection.toggling(
                    identifier,
                    isSelected: isSelected,
                    selection: preferencesStore.preferences.accountSelection,
                    availableIdentifiers: availableIdentifiers
                )
                switch selection.mode {
                case .all:
                    preferencesStore.selectAllAccounts()
                case .explicit:
                    preferencesStore.setSelectedAccounts(selection.explicitIdentifiers)
                }
            }
        )
    }

    private var displayModeBinding: Binding<WidgetUsageDisplayMode> {
        Binding(
            get: { preferencesStore.preferences.displayMode },
            set: { preferencesStore.setDisplayMode($0) }
        )
    }

    private func quotaWindowBinding(for window: WidgetQuotaWindow) -> Binding<Bool> {
        Binding(
            get: { preferencesStore.preferences.visibleQuotaWindows.contains(window) },
            set: { isVisible in
                var windows = preferencesStore.preferences.visibleQuotaWindows
                if isVisible {
                    windows.insert(window)
                } else {
                    windows.remove(window)
                }
                preferencesStore.setVisibleQuotaWindows(windows)
            }
        )
    }

    private var showsResetTimeBinding: Binding<Bool> {
        Binding(
            get: { preferencesStore.preferences.showsResetTime },
            set: { preferencesStore.setShowsResetTime($0) }
        )
    }

    private var showsFreshnessBinding: Binding<Bool> {
        Binding(
            get: { preferencesStore.preferences.showsFreshness },
            set: { preferencesStore.setShowsFreshness($0) }
        )
    }

    private var accountOrderingBinding: Binding<WidgetAccountOrdering> {
        Binding(
            get: { preferencesStore.preferences.accountOrdering },
            set: { preferencesStore.setAccountOrdering($0) }
        )
    }

    private func reconcileExplicitSelection() {
        preferencesStore.reconcileAvailableAccounts(availableIdentifiers)
    }
}

private extension WidgetUsageDisplayMode {
    var settingsTitle: String {
        switch self {
        case .remaining: return "Remaining"
        case .used: return "Used"
        }
    }
}

private extension WidgetQuotaWindow {
    var settingsTitle: String {
        switch self {
        case .session: return "Session"
        case .weekly: return "Weekly"
        case .codeReview: return "Code Review"
        }
    }
}

private extension WidgetAccountOrdering {
    var settingsTitle: String {
        switch self {
        case .provider: return "Provider"
        case .urgency: return "Urgency"
        }
    }
}
