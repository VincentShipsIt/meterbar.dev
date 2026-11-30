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
        if service == .claudePlatform {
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

// MARK: - Preview gallery

enum WidgetSettingsPreviewAppearance: String, CaseIterable, Equatable, Identifiable {
    case light
    case dark
    case accented
    case grayscale

    var id: String { rawValue }

    var title: String {
        switch self {
        case .light: return "Light"
        case .dark: return "Dark"
        case .accented: return "Accented"
        case .grayscale: return "Grayscale"
        }
    }

    var colorScheme: ColorScheme {
        self == .dark ? .dark : .light
    }

    var background: Color {
        switch self {
        case .light:
            return Color(white: 0.96)
        case .dark:
            return Color(white: 0.10)
        case .accented:
            return MeterBarTheme.appAccent.opacity(0.18)
        case .grayscale:
            return Color(white: 0.88)
        }
    }
}

struct WidgetSettingsPreviewGallery: View {
    let data: WidgetSettingsPreviewData
    let preferences: WidgetPreferences
    let appearance: WidgetSettingsPreviewAppearance

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Usage")
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 12) {
                preview(for: .small)
                preview(for: .medium)
            }
            preview(for: .large)

            Text("Burn Down")
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 12) {
                burnDownPreview(for: .small)
                burnDownPreview(for: .medium)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func preview(for family: WidgetPresentationFamily) -> some View {
        let presentation = WidgetPresentationPlanner.makePresentation(
            metrics: data.metrics,
            accountMetrics: data.accountMetrics,
            preferences: preferences,
            family: family,
            now: Date()
        )
        return VStack(alignment: .leading, spacing: 5) {
            Text(family.settingsTitle)
                .font(.caption)
                .foregroundStyle(.secondary)
            WidgetSettingsPreviewSurface(
                family: family,
                presentation: presentation,
                appearance: appearance
            )
        }
    }

    private func burnDownPreview(for family: WidgetPresentationFamily) -> some View {
        let presentation = WidgetBurnDownPlanner.makePresentation(
            metrics: data.metrics,
            accountMetrics: data.accountMetrics,
            preferences: preferences,
            family: family,
            now: Date()
        )
        return VStack(alignment: .leading, spacing: 5) {
            Text(family.settingsTitle)
                .font(.caption)
                .foregroundStyle(.secondary)
            WidgetSettingsBurnDownPreviewSurface(
                family: family,
                presentation: presentation,
                appearance: appearance
            )
        }
    }
}

struct WidgetSettingsBurnDownPreviewSurface: View {
    let family: WidgetPresentationFamily
    let presentation: WidgetBurnDownPresentation
    let appearance: WidgetSettingsPreviewAppearance

    private var metrics: WidgetGlanceMetrics { WidgetGlance.metrics(for: family) }

    /// The placeholder copy the widget shows for this state, in the reader's
    /// language — not the shared model's English `title`/`detail`, which would
    /// leave this preview speaking English beside a translated widget.
    var emptyStateText: WidgetSettingsPreviewEmptyStateText? {
        presentation.emptyState.map(WidgetSettingsPreviewEmptyStateText.init)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.stackSpacing) {
            if let emptyState = presentation.emptyState, let emptyStateText {
                WidgetSettingsPreviewParts.emptyState(emptyState, text: emptyStateText)
            } else if family == .small {
                if let row = presentation.rows.first {
                    WidgetSettingsBurnDownPreviewRow(row: row, family: family)
                }
                overflow
            } else {
                HStack(alignment: .top, spacing: metrics.stackSpacing) {
                    ForEach(presentation.rows) { row in
                        WidgetSettingsBurnDownPreviewRow(row: row, family: family)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if row.id != presentation.rows.last?.id {
                            Divider()
                        }
                    }
                }
                overflow
            }
        }
        .widgetSettingsPreviewChrome(family: family, metrics: metrics, appearance: appearance)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(family.settingsTitle) burn down widget preview")
    }

    private var overflow: some View {
        WidgetSettingsPreviewParts.overflow(hiddenRowCount: presentation.hiddenRowCount, metrics: metrics)
    }
}

struct WidgetSettingsBurnDownPreviewRow: View {
    let row: WidgetBurnDownRow
    let family: WidgetPresentationFamily

    private var metrics: WidgetGlanceMetrics { WidgetGlance.metrics(for: family) }

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.rowSpacing + 2) {
            HStack(spacing: metrics.rowSpacing * 2) {
                ProviderLogoView(
                    kind: .forService(row.service),
                    size: metrics.iconSize,
                    foregroundColor: .primary
                )
                Text(row.accountName)
                    .font(.system(size: metrics.titleSize, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: metrics.rowSpacing)
            }
            Text(LocalizedUsageFormat.burnDownCountdownTitle(row.countdownKind))
                .font(.system(size: metrics.captionSize, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(countdownText)
                .font(.system(size: metrics.headlineSize, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.55)
            Label(
                LocalizedUsageFormat.burnDownStageText(
                    stage: row.stage,
                    health: row.health,
                    fallback: row.stageText
                ),
                systemImage: row.stage.previewSymbolName
            )
                .font(.system(size: metrics.captionSize, weight: .semibold))
                .foregroundStyle(stageColor)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text("\(quotaTitleText) · \(quotaLeftText)")
                .font(.system(size: metrics.captionSize))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.accountName)
        .accessibilityValue(row.accessibilityValueText)
    }

    /// The same localized quota title the widget draws — not the shared
    /// model's English `quotaTitle`, which would leave this preview speaking
    /// English beside a translated widget.
    var quotaTitleText: String {
        LocalizedUsageFormat.quotaTitle(for: row.row.quotaTitleKey)
    }

    /// The same countdown value the widget draws, fallback and all — the
    /// `"Unavailable"` sentinel check lives in `LocalizedUsageFormat` rather
    /// than being spelled out again here.
    var countdownText: String {
        LocalizedUsageFormat.burnDownCountdownText(
            kind: row.countdownKind,
            fallback: row.countdownText
        )
    }

    private var quotaLeftText: String {
        row.row.limit.map { LocalizedUsageFormat.percentLeft($0) }
            ?? LocalizedUsageFormat.unavailable()
    }

    private var stageColor: Color {
        row.isExhausted ? MeterBarTheme.danger : row.stage.previewColor
    }
}

/// The localized placeholder copy both Settings preview surfaces draw.
///
/// The widget extension renders its empty state through
/// `WidgetLocalizedContent`, which resolves against the widget bundle; the app
/// cannot link that type, so both targets read the same keys through the shared
/// `LocalizedUsageFormat` helpers instead.
struct WidgetSettingsPreviewEmptyStateText: Equatable {
    let title: String
    let detail: String

    init(_ state: WidgetPresentationEmptyState) {
        title = LocalizedUsageFormat.widgetEmptyTitle(state)
        detail = LocalizedUsageFormat.widgetEmptyDetail(state)
    }
}

/// The pieces both widget previews draw identically, so the usage and burn-down
/// previews cannot drift apart.
enum WidgetSettingsPreviewParts {
    /// The placeholder the widget shows for `state`, in the reader's language.
    @ViewBuilder
    static func emptyState(
        _ state: WidgetPresentationEmptyState,
        text: WidgetSettingsPreviewEmptyStateText
    ) -> some View {
        Spacer()
        Image(systemName: state == .noSelection ? "slider.horizontal.3" : "exclamationmark.triangle")
        Text(text.title)
            .font(.caption)
            .fontWeight(.semibold)
        Text(text.detail)
            .font(.caption2)
            .foregroundStyle(.secondary)
        Spacer()
    }

    /// "+N more" when the family hides rows.
    @ViewBuilder
    static func overflow(hiddenRowCount: Int, metrics: WidgetGlanceMetrics) -> some View {
        if hiddenRowCount > 0 {
            Label(
                "+\(hiddenRowCount) more",
                systemImage: "ellipsis.circle"
            )
            .font(.system(size: metrics.captionSize))
            .foregroundStyle(.secondary)
        }
    }
}

extension View {
    /// The widget-shaped frame, plate and appearance both previews sit in.
    func widgetSettingsPreviewChrome(
        family: WidgetPresentationFamily,
        metrics: WidgetGlanceMetrics,
        appearance: WidgetSettingsPreviewAppearance
    ) -> some View {
        padding(metrics.contentPadding)
            .frame(
                width: family.previewSize.width,
                height: family.previewSize.height,
                alignment: .topLeading
            )
            .background(appearance.background)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(.primary.opacity(0.10), lineWidth: 1)
            }
            .environment(\.colorScheme, appearance.colorScheme)
            .saturation(appearance == .grayscale ? 0 : 1)
    }
}

/// A scale drawing of the widget, not a second design of it.
///
/// This preview used to be a third hand-rolled copy of the widget row, drawn at
/// its own 7/9pt sizes with an SF Symbol where the widget ships a logo — so it
/// showed the user a layout the widget did not draw. Every number and every
/// arrangement decision now comes from `WidgetGlance`, the same vocabulary the
/// extension reads.
struct WidgetSettingsPreviewSurface: View {
    let family: WidgetPresentationFamily
    let presentation: WidgetPresentation
    let appearance: WidgetSettingsPreviewAppearance

    /// The sizes the widget draws this family at.
    var metrics: WidgetGlanceMetrics { WidgetGlance.metrics(for: family) }

    /// The arrangement the widget picks for this family — hero on small, stacked
    /// rows everywhere else.
    var layout: WidgetGlanceLayout { WidgetGlance.layout(for: presentation, family: family) }

    /// See `WidgetSettingsBurnDownPreviewSurface.emptyStateText`.
    var emptyStateText: WidgetSettingsPreviewEmptyStateText? {
        presentation.emptyState.map(WidgetSettingsPreviewEmptyStateText.init)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.stackSpacing) {
            if let emptyState = presentation.emptyState, let emptyStateText {
                WidgetSettingsPreviewParts.emptyState(emptyState, text: emptyStateText)
            } else {
                switch layout {
                case let .hero(headline, supporting):
                    WidgetSettingsPreviewRow(row: headline, family: family)
                    ForEach(supporting) { row in
                        WidgetSettingsPreviewRailRow(row: row, metrics: metrics)
                    }
                case let .rows(rows):
                    ForEach(rows) { row in
                        WidgetSettingsPreviewRow(row: row, family: family)
                    }
                }
                WidgetSettingsPreviewParts.overflow(hiddenRowCount: presentation.hiddenRowCount, metrics: metrics)
                Spacer(minLength: 0)
            }
        }
        .widgetSettingsPreviewChrome(family: family, metrics: metrics, appearance: appearance)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(family.settingsTitle) widget preview")
    }
}

/// One provider row. Small stacks the number under the identity line so it can
/// take the tile; the wider families keep it on the same line as the name.
struct WidgetSettingsPreviewRow: View {
    let row: WidgetPresentationRow
    let family: WidgetPresentationFamily

    var metrics: WidgetGlanceMetrics { WidgetGlance.metrics(for: family) }

    /// The same localized quota title the widget draws — not the shared
    /// model's English `quotaTitle`, which would leave this preview speaking
    /// English beside a translated widget.
    var quotaTitleText: String {
        LocalizedUsageFormat.quotaTitle(for: row.quotaTitleKey)
    }

    private var isHero: Bool { family == .small }

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.rowSpacing) {
            HStack(spacing: metrics.rowSpacing * 2) {
                ProviderLogoView(
                    kind: .forService(row.service),
                    size: metrics.iconSize,
                    foregroundColor: .primary
                )
                Text(row.accountName)
                    .font(.system(size: metrics.titleSize, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: metrics.rowSpacing)
                healthIndicator
                if !isHero {
                    summary
                }
            }

            if isHero {
                summary
            }

            if row.drawsDepletingBar {
                usageBar
            }
            caption
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(row.accountName)
        .accessibilityValue("\(quotaTitleText), \(accessibilitySummaryText)")
    }

    private var summary: some View {
        Text(summaryText)
            .font(.system(size: metrics.headlineSize, weight: .semibold, design: .rounded))
            .foregroundStyle(row.isBlocked ? MeterBarTheme.danger : Color.primary)
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(isHero ? 0.6 : 0.7)
    }

    private var summaryText: String {
        row.isBlocked ? LocalizedUsageFormat.widgetBlockedBadge() : row.summaryText
    }

    private var accessibilitySummaryText: String {
        row.isBlocked ? LocalizedUsageFormat.widgetBlockedAccessibility() : row.summaryText
    }

    /// Only what the bar's tint cannot say. A healthy row draws nothing here.
    @ViewBuilder private var healthIndicator: some View {
        switch row.health {
        case .healthy:
            EmptyView()
        case .stale:
            Image(systemName: "clock.badge.exclamationmark")
                .font(.system(size: metrics.captionSize))
                .foregroundStyle(MeterBarTheme.warning)
        case .unavailable:
            Image(systemName: "xmark.circle")
                .font(.system(size: metrics.captionSize))
                .foregroundStyle(.secondary)
        }
    }

    /// A capsule with weight, tinted by status — the widget's bar, not the
    /// card's hairline `ProgressView`.
    private var usageBar: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(.quaternary)
                let filled = proxy.size.width * fraction
                if filled > 0 {
                    Capsule(style: .continuous)
                        .fill(row.usageStatus?.color ?? Color.secondary)
                        .frame(width: max(metrics.barHeight, filled))
                }
            }
        }
        .frame(height: metrics.barHeight)
        .accessibilityHidden(true)
    }

    private var fraction: Double {
        guard let value = row.progressValue, let total = row.progressTotal, total > 0 else { return 0 }
        return min(max(value / total, 0), 1)
    }

    private var caption: some View {
        HStack(spacing: metrics.captionSize / 2) {
            Text(quotaTitleText)
            if let resetTime = row.resetTime {
                Label {
                    Text(resetTime, style: .relative)
                } icon: {
                    Image(systemName: "arrow.clockwise")
                }
            }
            if let freshnessDate = row.freshnessDate {
                Label {
                    Text(freshnessDate, style: .relative)
                } icon: {
                    Image(systemName: "clock")
                }
            }
        }
        .font(.system(size: metrics.captionSize))
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
}

/// What the hero displaced on the small family: one line per account, enough to
/// know they are fine without competing with the number above.
struct WidgetSettingsPreviewRailRow: View {
    let row: WidgetPresentationRow
    let metrics: WidgetGlanceMetrics

    /// Shared with the widget extension: compact rows have room for one
    /// identity, so an independently blocked sub-pool names the quota rather
    /// than making its healthy parent account sound exhausted.
    var compactIdentityText: String {
        LocalizedUsageFormat.widgetCompactIdentity(for: row)
    }

    var body: some View {
        HStack(spacing: metrics.rowSpacing) {
            ProviderLogoView(
                kind: .forService(row.service),
                size: metrics.captionSize,
                foregroundColor: .secondary
            )
            Text(compactIdentityText)
                .font(.system(size: metrics.captionSize))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: metrics.rowSpacing)
            Text(summaryText)
                .font(.system(size: metrics.captionSize, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(row.usageStatus?.color ?? .secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(compactIdentityText)
        .accessibilityValue(accessibilitySummaryText)
    }

    private var summaryText: String {
        row.isBlocked ? LocalizedUsageFormat.widgetBlockedBadge() : row.compactSummaryText
    }

    private var accessibilitySummaryText: String {
        row.isBlocked ? LocalizedUsageFormat.widgetBlockedAccessibility() : row.compactSummaryText
    }
}

private extension WidgetPresentationFamily {
    var settingsTitle: String {
        switch self {
        case .small: return "Small"
        case .medium: return "Medium"
        case .large: return "Large"
        }
    }

    var previewSize: CGSize {
        switch self {
        case .small: return CGSize(width: 150, height: 150)
        case .medium: return CGSize(width: 310, height: 150)
        case .large: return CGSize(width: 310, height: 300)
        }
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

private extension WidgetBurnDownStage {
    var previewColor: Color {
        switch self {
        case .onPace, .unavailable:
            return .secondary
        case .reserve:
            return MeterBarTheme.success
        case .deficit:
            return MeterBarTheme.warning
        }
    }

    var previewSymbolName: String {
        switch self {
        case .onPace:
            return "equal.circle.fill"
        case .reserve:
            return "arrow.down.right.circle.fill"
        case .deficit:
            return "arrow.up.right.circle.fill"
        case .unavailable:
            return "questionmark.circle"
        }
    }
}
