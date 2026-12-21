import AppKit
import MeterBarShared
import SwiftUI

// MARK: - Claude Code and Codex connection sections

extension ProviderSettingsView {
    var claudeCodeSection: some View {
        SettingsPanelSection(title: "Claude Code (Pro/Max)", logoKind: .claude, color: MeterBarTheme.claudeAccent) {
            SettingsRowView(title: "CLI status") {
                HStack(spacing: 8) {
                    StatusPill(
                        presentation: .claude(
                            defaultClaudeAuthState,
                            isEnabled: claudeAccountStore.defaultAccountIsEnabled
                        )
                    )

                    Button {
                        // This is an explicit user action, so it is the one
                        // Settings path allowed to request Keychain access.
                        Task {
                            await dataManager.refreshForExplicitAction(.manualRefresh)
                        }
                    } label: {
                        Label(claudeCodeService.hasAccess ? "Refresh" : "Check again", systemImage: "arrow.clockwise")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.bordered)
                    .help(claudeCodeService.hasAccess ? "Refresh" : "Check again")
                }
            }

            if claudeCodeService.hasAccess {
                if let plan = PlanLabel.make(
                    service: .claudeCode,
                    token: claudeCodeService.subscriptionType,
                    rateLimitTier: claudeCodeService.rateLimitTier
                ) {
                    SettingsRowView(title: "Plan") {
                        Text(plan)
                            .font(.subheadline)
                            .fontWeight(.semibold)
                    }
                }
            } else {
                EmptyStateCard(
                    systemImage: "person.crop.circle.badge.exclamationmark",
                    title: "Not connected",
                    message: claudeCodeService.authState.guidanceText,
                    tone: .warning
                )
            }

            SettingsRowView(
                title: "Claude Code OAuth usage",
                detail: "Read usage from Claude Code's Keychain login (the primary source). "
                    + "Off = use only the CLI's `claude /usage` output, which no longer renders headlessly."
            ) {
                Toggle("", isOn: Binding(
                    get: { oauthFallbackEnabled },
                    set: { enabled in
                        oauthFallbackEnabled = enabled
                        // Keychain/file I/O — keep it off the main actor.
                        let service = claudeCodeService
                        Task.detached(priority: .userInitiated) { service.checkAccess() }
                    }
                ))
                .labelsHidden()
                .meterBarSwitch()
            }

            accountFailoverRows(
                provider: .claudeCode,
                accounts: claudeAccountStore.enabledAccounts.map { ($0.id, $0.name) }
            )

            SettingsDivider()

            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center) {
                    Text("Claude Accounts")
                        .font(.subheadline)
                        .fontWeight(.semibold)

                    Spacer()

                    Button {
                        isAddingClaudeAccount = true
                    } label: {
                        Label("Add Account", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                VStack(spacing: 0) {
                    ForEach(Array(claudeAccountStore.accounts.enumerated()), id: \.element.id) { index, account in
                        if index > 0 {
                            SettingsDivider()
                        }
                        ProviderAccountProfileRow(
                            accountName: account.name,
                            isDefault: account.isDefault,
                            isEnabled: account.isEnabled,
                            accent: MeterBarTheme.claudeAccent,
                            pathLabel: "Config directory",
                            pathPlaceholder: "Config directory",
                            resolvedPath: account.configDirectory
                                ?? ClaudeCodeAccount.defaultConfigDirectory(),
                            defaultPathHelp:
                                "Defaults to ~/.claude or $CLAUDE_CONFIG_DIR; clear the field to restore that default.",
                            statusPresentation: .claude(
                                claudeAuthState(for: account),
                                isEnabled: account.isEnabled
                            ),
                            canMoveUp: index > 0,
                            canMoveDown: index < claudeAccountStore.accounts.count - 1,
                            isRefreshing: refreshingClaudeAccountIDs.contains(account.id),
                            showsRefresh: true,
                            showsReconnect: true,
                            reconnectProviderName: ServiceType.claudeCode.shortName,
                            deleteMessage:
                                "MeterBar will stop tracking this CLAUDE_CONFIG_DIR. "
                                + "Files and Claude login data are not deleted.",
                            onEnabledChange: { isEnabled in
                                claudeAccountStore.setEnabled(isEnabled, for: account.id)
                                // Session Wake keeps Claude on its own reconcile
                                // path; the shared pass only owns the Codex one.
                                sessionWakeSettings.reconcileAccounts(
                                    available: claudeAccountStore.enabledAccounts.map(\.id)
                                )
                                reconcileProviderAccountSelections()
                                Task { await dataManager.refreshAll() }
                            },
                            onSave: { name, configDirectory in
                                updateClaudeAccount(
                                    id: account.id,
                                    name: name,
                                    configDirectory: configDirectory
                                )
                            },
                            onRemove: {
                                claudeAccountStore.removeAccount(id: account.id)
                                reconcileProviderAccountSelections()
                                Task { await dataManager.refreshAll() }
                            },
                            onRefresh: { refreshClaudeAccount(account) },
                            onReconnect: { reconnectClaudeAccount(account) },
                            onMoveUp: { moveClaudeAccount(at: index, down: false) },
                            onMoveDown: { moveClaudeAccount(at: index, down: true) }
                        )
                    }
                }
            }
        }
    }

    var codexCliSection: some View {
        SettingsPanelSection(
            title: ServiceType.codexCli.displayName,
            logoKind: .codex,
            color: MeterBarTheme.codexAccent
        ) {
            SettingsRowView(
                title: "Default connection",
                detail: "Reads the OAuth session from \(codexAuthFileDisplayPath)."
            ) {
                HStack(spacing: 8) {
                    MeterBarChip(
                        codexDefaultAuthenticationState.title,
                        tint: codexDefaultAuthenticationState == .authenticated
                            ? MeterBarTheme.success
                            : .secondary,
                        style: .glass
                    )
                    .accessibilityLabel("Default Codex authentication status")
                    .accessibilityValue(codexDefaultAuthenticationState.accessibilityValue)

                    Button {
                        // checkAccess does disk I/O — run it off the main actor
                        // (a plain Task would inherit MainActor and block the UI).
                        Task {
                            let service = codexCliService
                            let account = codexDefaultAccount
                            await Task.detached(priority: .userInitiated) {
                                service.checkAccess(account: account)
                            }.value
                            await dataManager.refresh(service: .codexCli)
                        }
                    } label: {
                        Label(codexCliService.hasAccess ? "Refresh" : "Check again", systemImage: "arrow.clockwise")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!codexDefaultAccount.isEnabled)
                    .accessibilityLabel("Check default Codex authentication")
                    .help(codexCliService.hasAccess ? "Refresh" : "Check again")
                }
            }

            if let subscriptionType = codexCliService.subscriptionType, codexCliService.hasAccess {
                SettingsRowView(title: "Plan") {
                    Text(subscriptionType.capitalized)
                        .font(.subheadline)
                        .fontWeight(.semibold)
                }
            } else if codexDefaultAccount.isEnabled, !codexCliService.hasAccess {
                EmptyStateCard(
                    systemImage: "person.crop.circle.badge.exclamationmark",
                    title: "Not connected",
                    message: "Run codex login, then Check Again.",
                    tone: .warning
                )
            }

            accountFailoverRows(
                provider: .codexCli,
                accounts: codexAccountStore.enabledAccounts.map { ($0.id, $0.name) }
            )

            SettingsDivider()

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Codex Accounts")
                        .font(.subheadline)
                        .fontWeight(.semibold)
                    Spacer()
                    Button {
                        isAddingCodexAccount = true
                    } label: {
                        Label("Add Account", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                VStack(spacing: 0) {
                    ForEach(Array(codexAccountStore.accounts.enumerated()), id: \.element.id) { index, account in
                        if index > 0 { SettingsDivider() }
                        CodexAccountSettingsRow(
                            account: account,
                            canDisable: codexAccountStore.canDisableAccount(id: account.id),
                            canRemove: codexAccountStore.canRemoveAccount(id: account.id),
                            canMoveUp: index > 0,
                            canMoveDown: index < codexAccountStore.accounts.count - 1,
                            onEnabledChange: { isEnabled in
                                guard codexAccountStore.setEnabled(isEnabled, for: account.id) == .updated else {
                                    return
                                }
                                reconcileProviderAccountSelections()
                                Task { await dataManager.refreshAll() }
                            },
                            onSave: { name, homeDirectory in
                                codexAccountStore.updateAccount(
                                    id: account.id,
                                    name: name,
                                    homeDirectory: homeDirectory
                                )
                                Task { await dataManager.refreshAll() }
                            },
                            onRemove: {
                                guard codexAccountStore.removeAccount(id: account.id) == .updated else { return }
                                reconcileProviderAccountSelections()
                                Task { await dataManager.refreshAll() }
                            },
                            onMoveUp: { moveCodexAccount(at: index, down: false) },
                            onMoveDown: { moveCodexAccount(at: index, down: true) }
                        )
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func accountFailoverRows(
        provider: AccountFailoverProvider,
        accounts: [(id: UUID, name: String)]
    ) -> some View {
        let eligibility = LiveAccountCredentialSwitcher.shared.eligibility(for: provider)
        SettingsRowView(
            title: "Automatic fallback",
            detail: "Use the account order below as the preferred → fallback chain. Off by default."
        ) {
            Toggle("Automatic fallback", isOn: Binding(
                get: {
                    accounts.count >= 2
                        && eligibility.isEligible
                        && failoverSettings.isEnabled(for: provider)
                },
                set: { enabled in
                    if enabled, let liveID = try? LiveAccountCredentialSwitcher.shared.liveAccountID(for: provider) {
                        failoverSettings.setActiveAccountID(liveID, for: provider)
                    }
                    failoverSettings.setEnabled(enabled, for: provider)
                }
            ))
            .labelsHidden()
            .meterBarSwitch()
            .disabled(accounts.count < 2 || !eligibility.isEligible)
        }

        if let reason = eligibility.reason {
            SettingsNotice(text: reason, color: MeterBarTheme.warning)
        } else if accounts.count < 2 {
            SettingsNotice(
                text: "Add and enable at least two accounts to configure automatic fallback.",
                color: .secondary
            )
        } else if failoverSettings.isEnabled(for: provider) {
            let liveID = try? LiveAccountCredentialSwitcher.shared.liveAccountID(for: provider)
            let liveName = accounts.first(where: { $0.id == liveID })?.name ?? "Unavailable"
            SettingsInfoRow(label: "Live CLI account", value: liveName)
            SettingsNotice(
                text: "MeterBar switches after an existing usage refresh finds the live account's primary "
                    + "window exhausted, and restores the preferred account after reset. A request already "
                    + "in flight may fail; the next CLI request uses the new credential.",
                color: .secondary
            )
        } else if let liveID = try? LiveAccountCredentialSwitcher.shared.liveAccountID(for: provider),
                  let liveName = accounts.first(where: { $0.id == liveID })?.name {
            SettingsInfoRow(label: "Live CLI account", value: liveName)
            SettingsNotice(
                text: "Automatic switching is off. The current CLI credential remains active.",
                color: .secondary
            )
        }
    }
}
