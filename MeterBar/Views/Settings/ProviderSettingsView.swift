import AppKit
import MeterBarShared
import SwiftUI

/// One provider's settings page: header, overview, usage bars, and that
/// provider's connection settings. The two account sheets and the
/// reconnect-failure alert live here because they're driven entirely by controls
/// on this page.
///
/// Which provider is showing is the *sidebar's* selection — this view used to
/// own a second, horizontal segmented picker over the same choice, which meant
/// two navigation layers for one hierarchy and a control that widened with every
/// provider MeterBar added.
///
/// The overview facts (source/status/plan/error) are derived once via
/// `ProviderSettingsFacts` rather than through the old per-helper `switch`
/// ladder.
struct ProviderSettingsView: View {
    // MARK: Internal

    let service: ServiceType

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            providerSettingsPane(for: service)
        }
        .alert(
            "Claude Reconnect Failed",
            isPresented: Binding(
                get: { claudeReconnectError != nil },
                set: { isPresented in
                    if !isPresented {
                        claudeReconnectError = nil
                    }
                }
            )
        ) {
            Button("OK") { claudeReconnectError = nil }
        } message: {
            Text(claudeReconnectError ?? "Could not open the Claude reconnect flow.")
        }
        .alert(
            "Account Setup Problem",
            isPresented: Binding(
                get: { accountSetupError != nil },
                set: { isPresented in
                    if !isPresented {
                        accountSetupError = nil
                    }
                }
            )
        ) {
            Button("OK") { accountSetupError = nil }
        } message: {
            Text(accountSetupError ?? "Could not set up the account.")
        }
        .sheet(isPresented: $isAddingClaudeAccount) {
            AddProviderAccountSheet(
                loginProvider: .claude,
                providerName: ServiceType.claudeCode.shortName,
                logoKind: .claude,
                accent: MeterBarTheme.claudeAccent,
                subtitle: "Name it. MeterBar creates the profile folder and starts the Claude login.",
                pathFieldLabel: "Config directory (CLAUDE_CONFIG_DIR)"
            ) { name, configDirectory, startsLogin in
                setUpAccount(.claude, name: name, path: configDirectory, startsLogin: startsLogin)
                isAddingClaudeAccount = false
            }
        }
        .sheet(isPresented: $isAddingCodexAccount) {
            AddProviderAccountSheet(
                loginProvider: .codex,
                providerName: ServiceType.codexCli.shortName,
                logoKind: .codex,
                accent: MeterBarTheme.codexAccent,
                subtitle: "Name it. MeterBar creates a separate CODEX_HOME and starts codex login.",
                pathFieldLabel: "CODEX_HOME"
            ) { name, homeDirectory, startsLogin in
                setUpAccount(.codex, name: name, path: homeDirectory, startsLogin: startsLogin)
                isAddingCodexAccount = false
            }
        }
        .sheet(isPresented: $isAddingGrokAccount) {
            AddProviderAccountSheet(
                loginProvider: .grok,
                providerName: ServiceType.xai.shortName,
                logoKind: .xai,
                accent: MeterBarTheme.xaiAccent,
                subtitle: "Name it. MeterBar creates a separate GROK_HOME and starts grok login.",
                pathFieldLabel: "GROK_HOME"
            ) { name, homeDirectory, startsLogin in
                setUpAccount(.grok, name: name, path: homeDirectory, startsLogin: startsLogin)
                isAddingGrokAccount = false
            }
        }
        .sheet(isPresented: $isAddingOpenRouterKey) {
            AddProviderAPIKeySheet(
                providerName: ServiceType.openRouter.shortName,
                logoKind: .openRouter,
                accent: MeterBarTheme.openRouterAccent,
                subtitle: "The key is stored in macOS Keychain and sent only to OpenRouter's credits and key APIs.",
                keyPlaceholder: "sk-or-v1-..."
            ) { name, apiKey in
                addOpenRouterKey(name: name, apiKey: apiKey)
                isAddingOpenRouterKey = false
            }
        }
        .task(id: codexDefaultAccount) {
            guard service == .codexCli, codexDefaultAccount.isEnabled else { return }
            let codexCliService = codexCliService
            let account = codexDefaultAccount
            await Task.detached(priority: .userInitiated) {
                codexCliService.checkAccess(account: account)
            }.value
        }
    }

    // MARK: Private

    @StateObject var dataManager = UsageDataManager.shared
    @StateObject var claudeCodeService = ClaudeCodeLocalService.shared
    @StateObject var codexCliService = CodexCliLocalService.shared
    @StateObject var codexAccountStore = CodexAccountStore.shared
    @StateObject var grokAccountStore = GrokAccountStore.shared
    @StateObject var openRouterAccountStore = OpenRouterAccountStore.shared
    @StateObject var claudeAccountStore = ClaudeCodeAccountStore.shared
    @StateObject var cursorService = CursorLocalService.shared
    @StateObject var openRouterService = OpenRouterService.shared
    @StateObject var grokService = GrokCLIUsageService.shared
    @StateObject private var providerVisibility = ProviderVisibilityStore.shared
    @StateObject private var menuBarAccountSelection = MenuBarAccountSelectionStore.shared
    @StateObject private var widgetPreferences = WidgetPreferencesStore.shared
    @StateObject var sessionWakeSettings = SessionWakeSettingsStore.shared
    @StateObject private var parseHealthStore = ProviderParseHealthStore.shared
    @StateObject var failoverSettings = AccountFailoverSettingsStore.shared

    @State var isAddingClaudeAccount = false
    @State var isAddingCodexAccount = false
    @State var isAddingGrokAccount = false
    @State var isAddingOpenRouterKey = false
    @State var refreshingClaudeAccountIDs: Set<UUID> = []
    @State private var claudeReconnectError: String?
    @State private var accountSetupError: String?
    @State var isConnectingCursor = false

    /// Same key ClaudeCodeLocalService reads. OAuth (`/api/oauth/usage`) is the
    /// primary Claude Code usage source and is on by default; turning this off
    /// forces the CLI-output fallback (which no longer renders headlessly).
    @AppStorage(StorageKeys.claudeCodeOAuthFallback)
    var oauthFallbackEnabled = true

    private var providerSnapshots: [ProviderSnapshot] {
        // Reads the shared stores this view observes through its @StateObjects.
        ProviderSnapshotBuilder.liveSnapshots()
    }

    private var claudeExtraUsageStatus: ExtraUsageStatus? {
        ExtraUsageDisplayPolicy.visibleStatus(
            for: .claudeCode,
            status: dataManager.metrics[.claudeCode]?.extraUsage
        )
    }

    var codexAuthFileDisplayPath: String {
        CodexHomeDirectory.authFileDisplayPath(for: codexDefaultAccount)
    }

    var codexDefaultAccount: CodexAccount {
        codexAccountStore.accounts.first(where: \.isDefault) ?? .defaultAccount
    }

    var codexDefaultAuthenticationState: CodexAccountAuthenticationState {
        guard codexDefaultAccount.isEnabled else { return .disabled }
        return codexCliService.hasAccess ? .authenticated : .loginRequired
    }

    // MARK: - Provider pane

    private func providerSettingsPane(for service: ServiceType) -> some View {
        let facts = facts(for: service)
        return VStack(alignment: .leading, spacing: 14) {
            providerHeader(for: service, facts: facts)
            providerInfoSection(facts: facts)
            providerUsageSection(for: service)
            providerSpecificSettings(for: service)
        }
    }

    private func providerHeader(for service: ServiceType, facts: ProviderSettingsFacts) -> some View {
        DashboardTile(padding: .popover) {
            HStack(alignment: .center, spacing: 12) {
                ProviderLogoView(
                    kind: .forService(service),
                    size: 26,
                    foregroundColor: MeterBarTheme.accent(for: service)
                )

                VStack(alignment: .leading, spacing: 3) {
                    Text(service.displayName)
                        .font(.headline)
                        .fontWeight(.semibold)
                    Text(facts.sourceText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 12)

                Button {
                    refreshProvider(service)
                } label: {
                    Label("Refresh \(service.displayName)", systemImage: "arrow.clockwise")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help("Refresh \(service.displayName)")
                .disabled(dataManager.isLoading)

                Toggle("", isOn: providerEnabledBinding(for: service))
                    .labelsHidden()
                    .meterBarSwitch()
            }
        }
    }

    private func providerInfoSection(facts: ProviderSettingsFacts) -> some View {
        SettingsPanelSection(
            title: "Overview",
            logoKind: .forService(facts.service),
            color: MeterBarTheme.accent(for: facts.service)
        ) {
            SettingsInfoRow(label: "Source", value: facts.sourceText)
            SettingsInfoRow(label: "Updated", value: facts.updatedText)
            SettingsInfoRow(label: "Status", value: facts.statusText)

            if let plan = facts.planText {
                SettingsInfoRow(label: "Plan", value: plan)
            }

            if let notice = facts.noticeText {
                SettingsNotice(text: notice, color: MeterBarTheme.warning)
            }
        }
    }

    private func providerUsageSection(for service: ServiceType) -> some View {
        SettingsPanelSection(
            title: "Usage",
            systemImage: "chart.bar.xaxis",
            color: MeterBarTheme.accent(for: service)
        ) {
            let snapshots = providerSnapshots(for: service).filter(\.hasMetrics)
            if snapshots.isEmpty {
                if providerVisibility.isEnabled(service) {
                    if let idle = providerSnapshots(for: service).first(where: { $0.emptyStatusLabel != nil }) {
                        EmptyStateCard(
                            systemImage: "clock",
                            title: idle.service == .museCode ? "Window idle" : idle.emptyStatusLabel ?? "No data",
                            message: idle.emptyDetail
                        )
                    } else {
                        EmptyStateCard(
                            systemImage: "chart.bar",
                            title: "No usage yet",
                            message: "Refresh after signing in to see \(service.displayName) usage."
                        )
                    }
                } else {
                    EmptyStateCard(
                        systemImage: "eye.slash",
                        title: "Provider disabled",
                        message: "Enable \(service.displayName) to track its usage."
                    )
                }
            } else {
                ForEach(snapshots) { snapshot in
                    VStack(alignment: .leading, spacing: 10) {
                        // Blocking exhaustion matches the popover card: status +
                        // reset countdown only. A full red bar that reads
                        // "100% / Out of quota" just repeats the same fact.
                        if snapshot.hasExhaustedLimit, snapshot.showsQuotaReset {
                            ProviderBlockedUsageSummary(
                                snapshot: snapshot,
                                density: .settings,
                                showsTitle: true,
                                resetTimeFormat: .countdown
                            )
                        } else if snapshots.count > 1 {
                            ProviderTitle(
                                title: snapshot.title,
                                logoKind: snapshot.logoKind,
                                color: snapshot.accentColor,
                                font: .subheadline
                            )
                        }

                        if !snapshot.hasExhaustedLimit || !snapshot.showsQuotaReset {
                            if snapshot.detailLimits.isEmpty {
                                EmptyStateCard(
                                    systemImage: "clock.badge.questionmark",
                                    title: "No quota windows",
                                    message: "This provider didn't report any limit windows."
                                )
                            } else {
                                ForEach(snapshot.detailLimits) { limit in
                                    LimitRow(
                                        limit: limit,
                                        accentColor: snapshot.accentColor,
                                        density: .regular,
                                        showsReset: snapshot.showsQuotaReset
                                    )
                                }
                            }
                        }

                        let badges = ProviderStatusBadges(snapshot: snapshot, style: .regular)
                        if badges.hasContent {
                            badges
                        }
                    }
                    .padding(.vertical, snapshots.count > 1 ? 4 : 0)
                }
            }
        }
    }

    @ViewBuilder
    private func providerSpecificSettings(for service: ServiceType) -> some View {
        switch service {
        case .claudeCode:
            claudeCodeSection
            providerExtraUsageSection(for: service)
        case .codexCli:
            codexCliSection
            providerExtraUsageSection(for: service)
        case .openRouter:
            openRouterSection
        case .xai:
            xaiSourcesSection
            providerExtraUsageSection(for: service)
        case .kimiCode:
            KimiCodeSettingsSection {
                Task { await dataManager.refresh(service: .kimiCode) }
            }
        case .zaiCodingPlan:
            ZaiCodingPlanSettingsSection {
                Task { await dataManager.refresh(service: .zaiCodingPlan) }
            }
        case .githubCopilot:
            GitHubCopilotSettingsSection {
                Task { await dataManager.refresh(service: .githubCopilot) }
            }
        case .museCode:
            MuseCodeSettingsSection {
                Task { await dataManager.refresh(service: .museCode) }
            }
        case .museApp:
            MuseAppSettingsSection {
                Task { await dataManager.sessionChanged(for: .museApp) }
            }
        case .claudePlatform:
            ClaudePlatformSettingsSection {
                Task { await dataManager.refresh(service: .claudePlatform) }
            }
        case .antigravity:
            AntigravitySettingsSection {
                Task { await dataManager.refresh(service: .antigravity) }
            }
        }
    }

    @ViewBuilder
    private func providerExtraUsageSection(for service: ServiceType) -> some View {
        switch service {
        case .claudeCode:
            if let claudeExtraUsageStatus {
                SettingsPanelSection(title: "Extra Usage", systemImage: "creditcard", color: MeterBarTheme.warning) {
                    ExtraUsageRow(
                        title: ServiceType.claudeCode.displayName,
                        status: claudeExtraUsageStatus,
                        manageURL: "https://claude.ai/settings"
                    )
                }
            }
        case .codexCli:
            SettingsPanelSection(title: "Credits", systemImage: "creditcard", color: MeterBarTheme.warning) {
                ExtraUsageRow(
                    title: ServiceType.codexCli.displayName,
                    status: dataManager.metrics[.codexCli]?.extraUsage,
                    manageURL: "https://chatgpt.com"
                )
            }
        case .openRouter:
            EmptyView()
        case .xai:
            SettingsPanelSection(title: "Extra Usage", systemImage: "creditcard", color: MeterBarTheme.warning) {
                ExtraUsageRow(
                    title: ServiceType.xai.displayName,
                    status: dataManager.metrics[.xai]?.extraUsage,
                    manageURL: "https://grok.com/?_s=usage"
                )
            }
        case .kimiCode,
             .zaiCodingPlan,
             .githubCopilot,
             .museCode,
             .museApp,
             .claudePlatform,
             .antigravity:
            // Kimi's booster wallet is shown inside its own panel; the Z.ai plan has none.
            EmptyView()
        }
    }

    // MARK: - Derivation

    /// Shared with the settings sidebar's health dot, so a provider's row and its
    /// page can never disagree about whether it's connected.
    private func facts(for service: ServiceType) -> ProviderSettingsFacts {
        ProviderSettingsFacts.live(for: service, snapshots: providerSnapshots)
    }

    private func providerSnapshots(for service: ServiceType) -> [ProviderSnapshot] {
        providerSnapshots.filter { $0.service == service }
    }

    private func providerEnabledBinding(for service: ServiceType) -> Binding<Bool> {
        Binding(
            get: { providerVisibility.isEnabled(service) },
            set: { isEnabled in
                providerVisibility.set(service, isEnabled: isEnabled)
                // Untracking any account-aware provider strands its selections
                // exactly the way disabling one of its accounts does, so this
                // runs for every provider rather than Codex alone.
                reconcileProviderAccountSelections()
                Task {
                    await dataManager.refreshAll()
                }
            }
        )
    }

    func refreshProvider(_ service: ServiceType) {
        Task {
            // Access checks do disk/keychain I/O; a plain Task inherits the
            // main actor here, so hop to a detached task for the check itself.
            let claudeCode = claudeCodeService
            let codexCli = codexCliService
            let codexDefaultAccount = codexDefaultAccount
            let cursor = cursorService
            let grok = grokService
            await Task.detached(priority: .userInitiated) {
                switch service {
                case .claudeCode:
                    claudeCode.checkAccess()
                case .codexCli:
                    codexCli.checkAccess(account: codexDefaultAccount)
                case .openRouter,
                     .kimiCode,
                     .zaiCodingPlan,
                     .githubCopilot,
                     .museCode,
                     .museApp,
                     .claudePlatform,
                     .antigravity:
                    break
                case .xai:
                    cursor.checkAccess(forceRescan: true)
                    grok.checkAccess()
                }
            }.value
            await dataManager.refresh(service: service)
        }
    }

    // MARK: - Account mutations

    /// Shared add path for Claude, Codex and Grok: create the folder, add the
    /// account, then start the provider's login scoped to that folder.
    ///
    /// The account is added before the login starts and stays if the login is
    /// cancelled or never launches; it then reads as needing sign-in and the
    /// row's reconnect / Check Again path finishes the job.
    private func setUpAccount(
        _ provider: AccountLoginProvider,
        name: String,
        path: String,
        startsLogin: Bool
    ) {
        do {
            let outcome = try AccountSetup.perform(
                path: path,
                startsLogin: startsLogin,
                addAccount: { directory in
                    switch provider {
                    case .claude:
                        claudeAccountStore.addAccount(name: name, configDirectory: directory)
                    case .codex:
                        codexAccountStore.addAccount(name: name, homeDirectory: directory)
                    case .grok:
                        grokAccountStore.addAccount(name: name, homeDirectory: directory)
                    }
                },
                launchLogin: { directory in
                    try startLogin(provider, name: name, directory: directory)
                }
            )
            if let failure = outcome.loginFailure {
                let retry = provider == .claude
                    ? "Use Reconnect on its row."
                    : "Run `\(provider.loginCommand)` with \(provider.environmentVariable) set to its folder."
                accountSetupError = "\(name) was added, but its sign-in could not start: \(failure)\n\n"
                    + "It shows as needing sign-in. \(retry)"
            }
        } catch {
            accountSetupError = "\(name) was not added. \(error.localizedDescription)"
        }
        Task { await dataManager.refreshAll() }
    }

    private func startLogin(_ provider: AccountLoginProvider, name: String, directory: String) throws {
        switch provider {
        case .claude:
            // The reconnect script without its logout: `claude auth login`
            // under CLAUDE_CONFIG_DIR, which must not sign out a folder that is
            // already signed in. A transient account carries the folder; the
            // stored one is identical apart from its id.
            try ClaudeCodeReconnectService.openReconnectTerminal(
                for: ClaudeCodeAccount(id: UUID(), name: name, configDirectory: directory),
                logsOutFirst: false
            )
        case .codex, .grok:
            try AccountSetup.openLoginTerminal(for: provider, profileName: name, directory: directory)
        }
    }

    func updateClaudeAccount(id: UUID, name: String, configDirectory: String?) {
        claudeAccountStore.updateAccount(id: id, name: name, configDirectory: configDirectory)
        Task { await dataManager.refreshAll() }
    }

    func moveClaudeAccount(at index: Int, down: Bool) {
        moveAccount(at: index, down: down, count: claudeAccountStore.accounts.count) {
            claudeAccountStore.moveAccounts(fromOffsets: $0, toOffset: $1)
        }
    }

    func moveCodexAccount(at index: Int, down: Bool) {
        moveAccount(at: index, down: down, count: codexAccountStore.accounts.count) {
            codexAccountStore.moveAccounts(fromOffsets: $0, toOffset: $1)
        }
    }

    func moveGrokAccount(at index: Int, down: Bool) {
        moveAccount(at: index, down: down, count: grokAccountStore.accounts.count) {
            grokAccountStore.moveAccounts(fromOffsets: $0, toOffset: $1)
        }
    }

    func moveOpenRouterKey(at index: Int, down: Bool) {
        moveAccount(at: index, down: down, count: openRouterAccountStore.accounts.count) {
            openRouterAccountStore.moveAccounts(fromOffsets: $0, toOffset: $1)
        }
    }

    /// Stores the key material first; only a successful Keychain write creates
    /// the account, so an account can never exist without its credential.
    private func addOpenRouterKey(name: String, apiKey: String) {
        guard let account = openRouterAccountStore.addAccount(name: name) else { return }
        guard openRouterService.saveAPIKey(apiKey, for: account.id) else {
            openRouterAccountStore.removeAccount(id: account.id)
            return
        }
        // First key ever: OpenRouter is opt-in, so adding one un-hides it.
        providerVisibility.set(.openRouter, isEnabled: true)
        reconcileProviderAccountSelections()
        Task { await dataManager.refreshAll() }
    }

    private func moveAccount(
        at index: Int,
        down: Bool,
        count: Int,
        perform: (IndexSet, Int) -> Void
    ) {
        let destination = down ? index + 2 : index - 1
        guard index >= 0, index < count, destination >= 0, destination <= count else { return }
        perform(IndexSet(integer: index), destination)
    }

    func reconnectClaudeAccount(_ account: ClaudeCodeAccount) {
        do {
            try ClaudeCodeReconnectService.openReconnectTerminal(for: account)
        } catch {
            claudeReconnectError = error.localizedDescription
        }
    }

    /// Keep every account-scoped consumer on the same enabled identity set after
    /// any provider disable, delete, or untrack. Session Wake clears and disarms
    /// rather than silently retargeting; menu-bar and widget preferences prune
    /// stale keys.
    ///
    /// The projection covers all three account-aware providers in one pass, so
    /// every call site gets the same result regardless of which provider was
    /// mutated — Claude and Grok call sites used to skip it, which left a
    /// disabled account holding one of the four status-item slots.
    func reconcileProviderAccountSelections() {
        ProviderAccountSelectionReconciler.apply(
            ProviderAccountSelectionAvailability(
                claudeAccounts: claudeAccountStore.accounts,
                codexAccounts: codexAccountStore.accounts,
                grokAccounts: grokAccountStore.accounts,
                openRouterAccounts: openRouterAccountStore.accounts,
                enabledServices: providerVisibility.enabledServices
            ),
            menuBarSelection: menuBarAccountSelection,
            widgetPreferences: widgetPreferences,
            sessionWakeSettings: sessionWakeSettings
        )
    }

    var defaultClaudeAuthState: ClaudeCodeAuthState? {
        dataManager.claudeCodeAccountStates[ClaudeCodeAccount.defaultID] ?? claudeCodeService.authState
    }

    func claudeAuthState(for account: ClaudeCodeAccount) -> ClaudeCodeAuthState? {
        dataManager.claudeCodeAccountStates[account.id]
            ?? (account.isDefault ? claudeCodeService.authState : nil)
    }

    func refreshClaudeAccount(_ account: ClaudeCodeAccount) {
        guard refreshingClaudeAccountIDs.insert(account.id).inserted else { return }
        Task { @MainActor in
            defer { refreshingClaudeAccountIDs.remove(account.id) }
            await dataManager.refreshClaudeCodeAccount(id: account.id)
        }
    }
}
