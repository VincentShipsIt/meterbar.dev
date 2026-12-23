import Foundation
import MeterBarShared
import SwiftUI

// Non-private so the shared card shell can be rendered in both usage states by
// `LiquidGlassP1RegressionTests`.
struct ProviderStatusCard: View {
    let snapshot: ProviderSnapshot
    var onSelect: (() -> Void)?
    var onHoverChange: ((Bool) -> Void)?
    var limitDensity: LimitRow.Density = .compact
    var badgeStyle: ProviderStatusBadges.Style = .compact
    var tilePadding: MeterBarTheme.CardPadding = .popover

    @ObservedObject private var menuBarDisplayPreferences = MenuBarDisplayPreferencesStore.shared
    @Environment(\.accessibilityReduceMotion)
    private var reduceMotion
    @StateObject private var codexService = CodexCliLocalService.shared
    @StateObject private var codexAccounts = CodexAccountStore.shared
    @StateObject private var grokService = GrokCLIUsageService.shared
    @StateObject private var grokAccounts = GrokAccountStore.shared
    @StateObject private var dataManager = UsageDataManager.shared
    @StateObject private var failoverSettings = AccountFailoverSettingsStore.shared
    // Session-scoped rather than per-card `@State`: this card's identity is not
    // stable across dashboard re-deals, and losing the record re-offers a credit
    // that was already spent.
    @StateObject private var resetCreditConsumptions = CodexResetCreditConsumptionStore.shared
    @State private var isResetCreditAuthenticated = false
    @State private var showingResetCreditConfirmation = false

    // `onSelect` stays last so trailing-closure call sites keep binding to it.
    init(
        snapshot: ProviderSnapshot,
        onHoverChange: ((Bool) -> Void)? = nil,
        limitDensity: LimitRow.Density = .compact,
        badgeStyle: ProviderStatusBadges.Style = .compact,
        tilePadding: MeterBarTheme.CardPadding = .popover,
        onSelect: (() -> Void)? = nil
    ) {
        self.snapshot = snapshot
        self.onHoverChange = onHoverChange
        self.limitDensity = limitDensity
        self.badgeStyle = badgeStyle
        self.tilePadding = tilePadding
        self.onSelect = onSelect
    }

    private var isLiveAccount: Bool {
        ProviderCardPresentation.showsLiveAccount(for: snapshot, failoverSettings: failoverSettings)
    }

    /// Cards without usage data and exhausted cards are terminal summaries. A
    /// login/waiting card has no quota detail to reveal, while an exhausted card
    /// already shows its only actionable reset information inline.
    var allowsDetailNavigation: Bool {
        ProviderCardPresentation.allowsDetailNavigation(hasSelectionHandler: onSelect != nil, snapshot: snapshot)
    }

    var body: some View {
        selectableCard
            .onHover { onHoverChange?($0) }
            .providerCardContextMenu(ProviderCardCommands.standard(snapshot: snapshot))
            .task(id: snapshot.updatedAt) {
                await refreshResetCreditAuthenticationState()
            }
            .confirmationDialog(
                CodexResetCreditConfirmation.title(accountName: resetCreditAccountName),
                isPresented: $showingResetCreditConfirmation,
                titleVisibility: .visible
            ) {
                Button("Use Reset Credit") { consumeResetCredit() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(
                    CodexResetCreditConfirmation.message(
                        accountName: resetCreditAccountName,
                        availableCredits: snapshot.resetCreditsAvailable
                    )
                )
            }
    }

    @ViewBuilder private var selectableCard: some View {
        if let onSelect, allowsDetailNavigation {
            Button(action: onSelect) {
                cardContent
            }
            .buttonStyle(ProviderCardButtonStyle())
            .accessibilityHint("Open \(snapshot.title) provider details")
        } else {
            cardContent
        }
    }

    private var cardContent: some View {
        DashboardTile(padding: tilePadding) {
            cardBody
        }
        .contentShape(RoundedRectangle(cornerRadius: MeterBarTheme.Radius.card, style: .continuous))
    }

    @ViewBuilder private var cardBody: some View {
        if !snapshot.hasMetrics, snapshot.emptyStatusLabel != nil {
            ProviderCardHeader(snapshot: snapshot, showsLiveAccount: isLiveAccount)
        } else if !snapshot.hasMetrics {
            offlineRow
        } else if ProviderCardPresentation.collapsesToLoginRow(snapshot: snapshot) {
            staleLoginRow
        } else if snapshot.hasExhaustedWeeklyLimit, snapshot.showsQuotaReset {
            weeklyExhaustedRow
        } else {
            expandedCardBody
        }
    }

    /// Logged-out/no-data providers are terminal status rows. Recovery belongs in
    /// Settings; the popover only needs to say that this profile is offline.
    private var offlineRow: some View {
        HStack(spacing: 7) {
            ProviderLogoView(kind: snapshot.logoKind, size: 17, foregroundColor: snapshot.accentColor)
            Text(snapshot.title)
                .font(.subheadline)
                .fontWeight(.semibold)
                .lineLimit(1)
            Spacer(minLength: 8)
            if isLiveAccount {
                MeterBarChip("Live", tint: snapshot.accentColor, style: .glass)
            }
            ProviderCardStatusLabel(snapshot: snapshot)
        }
    }

    /// A logged-out card whose cache has aged past the collapse threshold —
    /// see `ProviderCardPresentation.collapsesToLoginRow`. One line: the gauges
    /// below described a session that ended hours ago, so the only thing worth
    /// stating is the provider and the way back in.
    private var staleLoginRow: some View {
        HStack(spacing: 7) {
            ProviderLogoView(kind: snapshot.logoKind, size: 17, foregroundColor: snapshot.accentColor)
            Text(snapshot.title)
                .font(.subheadline)
                .fontWeight(.semibold)
                .lineLimit(1)
            Spacer(minLength: 8)
            if isLiveAccount {
                MeterBarChip("Live", tint: snapshot.accentColor, style: .glass)
            }
            ProviderCardStatusLabel(snapshot: snapshot)
        }
        .help("\(snapshot.updatedText) — log in to resume tracking")
    }

    /// A weekly block makes every shorter/model-specific gauge non-actionable.
    /// Keep the shared card surface, but collapse its content to the provider and
    /// the one reset that can restore service.
    private var weeklyExhaustedRow: some View {
        VStack(alignment: .leading, spacing: 9) {
            ProviderBlockedUsageSummary(
                snapshot: snapshot,
                density: .popoverCard,
                showsTitle: true,
                showsLiveAccount: isLiveAccount,
                resetTimeFormat: menuBarDisplayPreferences.resetTimeFormat
            )

            // Blocked is exactly when a banked reset is worth spending, so the
            // collapsed row states how many are left instead of hiding the count
            // behind an icon-only button. The count stands on its own when the
            // action isn't usable — a visible control that would fail is worse.
            if let resetCount = snapshot.displayedResetCreditsAvailable, resetCount > 0 {
                Divider()
                HStack(spacing: 7) {
                    resetCreditsCountLabel(resetCount)
                    Spacer(minLength: 8)
                    if showsResetCreditAction {
                        resetCreditButton(isCompact: true)
                    }
                }
            }
        }
    }

    private func resetCreditsCountLabel(_ resetCount: Int) -> some View {
        Label(
            ProviderStatusBadges.resetCreditsLabel(resetCount),
            systemImage: "arrow.clockwise.circle.fill"
        )
        .font(.caption2)
        .fontWeight(.semibold)
        .foregroundColor(snapshot.accentColor)
        .lineLimit(1)
    }

    private var expandedCardBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Active providers keep status beside their identity. Terminal
            // summaries (Out, Offline, login required) use the compact card
            // branches above, where centering against the whole row is useful.
            ProviderCardHeader(
                snapshot: snapshot,
                showsLiveAccount: isLiveAccount
            )

            if snapshot.hasExhaustedLimit, snapshot.showsQuotaReset {
                BlockingLimitResetCounter(
                    windows: snapshot.resetWindows,
                    accentColor: snapshot.accentColor,
                    format: menuBarDisplayPreferences.resetTimeFormat
                )
            } else {
                // Each window resets on its own schedule, so every row shows
                // its own countdown. The popover card draws quota windows
                // as donuts; the bars, runway charts and seven-day sparkline
                // live in the hover detail panel.
                if let text = ProviderCardPresentation.noLimitText(for: snapshot) {
                    Text(text)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    limitRows
                }
                if let note = ProviderCardPresentation.requestsUsedNote(for: snapshot) {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            let badges = ProviderStatusBadges(snapshot: snapshot, style: badgeStyle)
            if badges.hasContent {
                badges
            }

            if showsResetCreditAction {
                Divider()
                resetCreditButton(isCompact: false)
            }
        }
    }

    /// The popover (`.compact`) shows every measured quota window as a donut and
    /// any other window as a bar under them. The dashboard keeps a bar for every window.
    @ViewBuilder private var limitRows: some View {
        let donuts = limitDensity == .compact ? ProviderCardPresentation.donutLimits(for: snapshot) : []
        let bars = limitDensity == .compact ? ProviderCardPresentation.barLimits(for: snapshot) : snapshot.limits
        VStack(alignment: .leading, spacing: 9) {
            if !donuts.isEmpty {
                QuotaDonutRow(
                    limits: donuts,
                    accentColor: snapshot.accentColor
                )
            }
            ForEach(bars) { limit in
                LimitRow(
                    limit: limit,
                    accentColor: snapshot.accentColor,
                    density: limitDensity,
                    resetTimeFormat: menuBarDisplayPreferences.resetTimeFormat,
                    showsReset: snapshot.showsQuotaReset
                )
            }
        }
    }

    /// `isCompact` keeps the collapsed blocked row on one line; the expanded card
    /// stretches the same control to full width. One implementation either way so
    /// the two states cannot drift in copy or behavior.
    private func resetCreditButton(isCompact: Bool) -> some View {
        Button {
            showingResetCreditConfirmation = true
        } label: {
            HStack(spacing: 6) {
                if isConsumingResetCredit {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise.circle.fill")
                }
                Text(isConsumingResetCredit ? "Using reset credit…" : "Use reset credit")
                    .lineLimit(1)
            }
            .frame(maxWidth: isCompact ? nil : .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        .disabled(isConsumingResetCredit)
        .help(
            CodexResetCreditConfirmation.message(
                accountName: resetCreditAccountName,
                availableCredits: snapshot.resetCreditsAvailable
            )
        )
    }

    private var showsResetCreditAction: Bool {
        ProviderCardPresentation.showsResetCreditAction(
            snapshot: snapshot,
            hasPendingConsumption: resetCreditConsumptions.hasPendingConsumption(
                profile: resetCreditProfile,
                snapshotUpdatedAt: snapshot.updatedAt
            ),
            isAuthenticated: isResetCreditAuthenticated,
            hasResolvedAccount: resetCreditProfile != nil
        )
    }

    private var codexAccount: CodexAccount? {
        guard snapshot.service == .codexCli, let accountID = snapshot.accountID else { return nil }
        return codexAccounts.accounts.first { $0.id == accountID }
    }

    private var grokAccount: GrokAccount? {
        guard snapshot.service == .xai, let accountID = snapshot.accountID else { return nil }
        return grokAccounts.accounts.first { $0.id == accountID }
    }

    private var resetCreditProfile: CodexResetCreditConsumptionStore.Profile? {
        .resolve(service: snapshot.service, id: snapshot.accountID, codex: codexAccounts, grok: grokAccounts)
    }

    /// The profile name the redemption will hit — the same label Settings shows,
    /// so a multi-account popover confirms which home directory is being spent.
    private var resetCreditAccountName: String {
        if snapshot.service == .codexCli { return codexAccount?.name ?? snapshot.title }
        if snapshot.service == .xai { return grokAccount?.name ?? snapshot.title }
        return snapshot.title
    }

    private func refreshResetCreditAuthenticationState() async {
        if let codexAccount {
            isResetCreditAuthenticated = await codexService.canAccess(account: codexAccount)
            return
        }
        if let grokAccount {
            isResetCreditAuthenticated = grokService.canAccess(account: grokAccount)
            return
        }
        isResetCreditAuthenticated = false
    }

    private var isConsumingResetCredit: Bool {
        guard let profile = resetCreditProfile else { return false }
        return resetCreditConsumptions.inFlight.contains(profile)
    }

    private func consumeResetCredit() {
        let store = resetCreditConsumptions
        let codex = codexAccount
        let grok = grokAccount
        guard let profile = resetCreditProfile, showsResetCreditAction,
              store.begin(profile: profile, snapshotUpdatedAt: snapshot.updatedAt) else { return }

        Task {
            var notice: ProviderCardResetCreditOutcome.Alert?
            defer { store.finish(profile: profile, notice: notice) }
            do {
                let accepted: Bool
                let refreshError: String?
                if let codex {
                    let result = try await codexService.consumeResetCredit(account: codex)
                    refreshError = result.usageRefreshErrorDescription
                    accepted = resetCreditProfile == profile
                        && codexAccount?.homeDirectory == codex.homeDirectory
                        && result.refreshedMetrics.map {
                            dataManager.applyCodexResetCreditRefresh($0, accountID: profile.id)
                        } == true
                } else if let grok {
                    let result = try await grokService.consumeResetCredit(account: grok)
                    refreshError = result.usageRefreshErrorDescription
                    accepted = resetCreditProfile == profile
                        && grokAccount?.homeDirectory == grok.homeDirectory
                        && result.refreshedMetrics.map {
                            dataManager.applyGrokResetCreditRefresh($0, accountID: profile.id)
                        } == true
                } else {
                    return
                }
                notice = ProviderCardResetCreditOutcome.recordRedemption(
                    profile: profile, accepted: accepted, refreshError: refreshError, store: store
                )
            } catch {
                notice = ProviderCardResetCreditOutcome.alert(for: error)
            }
        }
    }
}
