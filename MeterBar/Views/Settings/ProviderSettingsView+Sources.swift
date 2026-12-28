import AppKit
import MeterBarShared
import SwiftUI

// MARK: - OpenRouter and xAI connection sections

extension ProviderSettingsView {
    var openRouterSection: some View {
        let hasAccess = openRouterAccountStore.enabledAccounts.contains {
            openRouterService.canAccess(account: $0)
        }
        return SettingsPanelSection(
            title: ServiceType.openRouter.displayName,
            logoKind: .openRouter,
            color: MeterBarTheme.openRouterAccent
        ) {
            SettingsNotice(
                text: "Each key is stored in macOS Keychain and sent only to OpenRouter's credits and key APIs. "
                    + "Create keys at openrouter.ai/settings/keys.",
                color: .secondary
            )

            SettingsRowView(title: "Connection") {
                HStack(spacing: 8) {
                    StatusPill(
                        title: hasAccess ? "Connected" : "Not Connected",
                        isConnected: hasAccess
                    )

                    Button("Get Key") {
                        if let url = URL(string: "https://openrouter.ai/settings/keys") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.bordered)
                }
            }

            if let error = openRouterService.lastError {
                let detail = switch error {
                case .notAuthenticated:
                    "OpenRouter rejected a key. Remove it and add a valid API key."
                default:
                    error.localizedDescription
                }
                EmptyStateCard(
                    systemImage: "exclamationmark.triangle.fill",
                    title: "Not connected",
                    message: detail,
                    tone: .warning
                )
            }

            SettingsDivider()

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("API Keys")
                        .font(.subheadline)
                        .fontWeight(.semibold)
                    Spacer()
                    Button {
                        isAddingOpenRouterKey = true
                    } label: {
                        Label("Add Key", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                VStack(spacing: 0) {
                    ForEach(Array(openRouterAccountStore.accounts.enumerated()), id: \.element.id) { index, account in
                        if index > 0 { SettingsDivider() }
                        ProviderAccountProfileRow(
                            accountName: account.name,
                            isDefault: account.isDefault,
                            isEnabled: account.isEnabled,
                            accent: MeterBarTheme.openRouterAccent,
                            pathLabel: "API key",
                            pathPlaceholder: "sk-or-v1-...",
                            resolvedPath: "",
                            defaultPathHelp: nil,
                            statusPresentation: ProviderAccountConnectionState
                                .from(
                                    isEnabled: account.isEnabled,
                                    isConnected: openRouterService.canAccess(account: account)
                                )
                                .statusPresentation,
                            canMoveUp: index > 0,
                            canMoveDown: index < openRouterAccountStore.accounts.count - 1,
                            showsPathField: false,
                            deleteMessage:
                                "MeterBar will stop tracking this key and delete it from the Keychain. "
                                + "The key keeps working on OpenRouter until you revoke it there.",
                            onEnabledChange: { isEnabled in
                                openRouterAccountStore.setEnabled(isEnabled, for: account.id)
                                reconcileProviderAccountSelections()
                                Task { await dataManager.refreshAll() }
                            },
                            onSave: { name, _ in
                                openRouterAccountStore.updateAccount(id: account.id, name: name)
                                Task { await dataManager.refreshAll() }
                            },
                            onRemove: {
                                // Eligibility first: a rejected last-enabled
                                // removal must not have already deleted the
                                // credential.
                                guard openRouterAccountStore.canRemoveAccount(id: account.id) else { return }
                                openRouterService.removeAPIKey(for: account.id)
                                openRouterAccountStore.removeAccount(id: account.id)
                                reconcileProviderAccountSelections()
                                Task { await dataManager.refreshAll() }
                            },
                            onMoveUp: { moveOpenRouterKey(at: index, down: false) },
                            onMoveDown: { moveOpenRouterKey(at: index, down: true) }
                        )
                    }
                }
            }
        }
    }

    /// xAI is one subscription read through two sources, so Settings shows one
    /// connection status; the plan lives in the Overview row above.
    private var xaiSummary: XAISettingsSummary {
        XAISettingsSummary(
            grokConnected: grokAccountStore.enabledAccounts.contains(where: grokService.canAccess(account:)),
            cursorConnected: cursorService.hasAccess,
            grokPlan: grokService.subscriptionType,
            cursorPlan: cursorService.subscriptionType
        )
    }

    var xaiSourcesSection: some View {
        let summary = xaiSummary
        return SettingsPanelSection(title: "Connection", logoKind: .xai, color: MeterBarTheme.xaiAccent) {
            SettingsNotice(
                text: "MeterBar asks the official Grok CLI for billing data over ACP and reads the Cursor "
                    + "IDE login for the same subscription. Each app owns sign-in and refresh. Cursor's "
                    + "encrypted login is decrypted locally in memory; credentials are never cached in plaintext.",
                color: .secondary
            )

            SettingsRowView(title: "Connection", detail: summary.sourcesText) {
                HStack(spacing: 8) {
                    StatusPill(title: summary.statusTitle, isConnected: summary.isConnected)

                    Button {
                        refreshProvider(.xai)
                    } label: {
                        Label(summary.isConnected ? "Refresh" : "Check again", systemImage: "arrow.clockwise")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.bordered)
                    .help(summary.isConnected ? "Refresh" : "Check again")
                    .disabled(dataManager.isLoading)

                    Button("Install / Sign In") {
                        if let url = URL(string: "https://x.ai/cli") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.bordered)
                }
            }

            SettingsRowView(title: "Cursor", detail: "Allow local access to Cursor's saved sign-in") {
                Button("Connect Cursor") {
                    isConnectingCursor = true
                    Task {
                        defer { isConnectingCursor = false }
                        let cursor = cursorService
                        let connected = await Task.detached(priority: .userInitiated) {
                            cursor.checkAccess(forceRescan: true, mode: .interactive)
                        }.value
                        if connected { await dataManager.refresh(service: .xai) }
                    }
                }
                .buttonStyle(.bordered)
                .disabled(isConnectingCursor || dataManager.isLoading)
            }

            SettingsNotice(
                text: "Connect Cursor may ask for access to Cursor Safe Storage in Keychain. Choose Always Allow "
                    + "to keep future refreshes silent. Background refresh never prompts.",
                color: .secondary
            )
            if let probe = cursorService.credentialProbe, probe != .tokenPresent,
               probe != .notFound || !summary.isConnected {
                let report = ProviderReadinessEvaluator.cursor(CursorReadinessInput(
                    isInstalled: true, database: probe, now: Date()
                ))
                if let check = report.checks.first(where: { $0.id == ReadinessCheckID.auth }) {
                    SettingsNotice(
                        text: [check.detail, check.recovery].compactMap { $0 }.joined(separator: " "),
                        color: MeterBarTheme.warning
                    )
                }
            }

            if cursorService.credentialProbe == .tokenPresent, case .notAuthenticated = cursorService.lastError {
                SettingsNotice(
                    text: "Cursor rejected its saved sign-in. Open Cursor and sign in again, then refresh.",
                    color: MeterBarTheme.warning
                )
            }

            // The notice above already says what to do about an expired Cursor sign-in.
            let cursorExpired = cursorService.credentialProbe == .expiredToken
            if !summary.isConnected, !cursorExpired {
                SettingsNotice(
                    text: "Install the Grok CLI and run `grok login`, or sign in to Cursor IDE, then Check Again. "
                        + "No password or API key is entered in MeterBar.",
                    color: MeterBarTheme.warning
                )
            }

            let grokError = grokService.firstError(for: grokAccountStore.enabledAccounts)
            if !summary.isConnected, !cursorExpired, let grokError {
                SettingsNotice(text: grokError.localizedDescription, color: MeterBarTheme.warning)
            }

            SettingsDivider()

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Grok Accounts")
                        .font(.subheadline)
                        .fontWeight(.semibold)
                    Spacer()
                    Button {
                        isAddingGrokAccount = true
                    } label: {
                        Label("Add Account", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                VStack(spacing: 0) {
                    ForEach(Array(grokAccountStore.accounts.enumerated()), id: \.element.id) { index, account in
                        if index > 0 { SettingsDivider() }
                        ProviderAccountProfileRow(
                            accountName: account.name,
                            isDefault: account.isDefault,
                            isEnabled: account.isEnabled,
                            accent: MeterBarTheme.xaiAccent,
                            pathLabel: "GROK_HOME",
                            pathPlaceholder: "Grok home directory",
                            resolvedPath: GrokHomeDirectory.path(for: account),
                            defaultPathHelp:
                                "Defaults to ~/.grok or $GROK_HOME; clear the field to restore that default.",
                            statusPresentation: ProviderAccountConnectionState
                                .from(
                                    isEnabled: account.isEnabled,
                                    isCLIInstalled: grokService.isCLIInstalled,
                                    isConnected: grokService.canAccess(account: account)
                                )
                                .statusPresentation,
                            canMoveUp: index > 0,
                            canMoveDown: index < grokAccountStore.accounts.count - 1,
                            deleteMessage:
                                "MeterBar will stop tracking this GROK_HOME. "
                                + "Files and Grok login data are not deleted.",
                            onEnabledChange: { isEnabled in
                                grokAccountStore.setEnabled(isEnabled, for: account.id)
                                reconcileProviderAccountSelections()
                                Task { await dataManager.refreshAll() }
                            },
                            onSave: { name, homeDirectory in
                                grokAccountStore.updateAccount(
                                    id: account.id,
                                    name: name,
                                    homeDirectory: homeDirectory
                                )
                                Task { await dataManager.refreshAll() }
                            },
                            onRemove: {
                                grokAccountStore.removeAccount(id: account.id)
                                reconcileProviderAccountSelections()
                                Task { await dataManager.refreshAll() }
                            },
                            onMoveUp: { moveGrokAccount(at: index, down: false) },
                            onMoveDown: { moveGrokAccount(at: index, down: true) }
                        )
                    }
                }
            }
        }
    }
}
