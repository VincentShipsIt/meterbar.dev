import MeterBarShared
import SwiftUI

extension ProviderSettingsFacts {
    /// Builds a provider's facts from the live shared services.
    ///
    /// This is the only place that switches over `ServiceType` to read provider
    /// state. The Providers page and the settings sidebar's health dot both come
    /// through here, so the dot and the page's Status row cannot drift apart —
    /// and adding a provider means touching one switch, not two call sites.
    ///
    /// `snapshots` is the caller's already-built snapshot list (filtered or not);
    /// only this provider's entries are read from it.
    @MainActor
    static func live(for service: ServiceType, snapshots: [ProviderSnapshot]) -> ProviderSettingsFacts {
        let matching = snapshots.filter { $0.service == service }

        let live: (hasAccess: Bool, subscription: String?, tier: String?, error: String?) =
            switch service {
            case .claudeCode:
                (
                    ClaudeCodeLocalService.shared.hasAccess,
                    ClaudeCodeLocalService.shared.subscriptionType,
                    ClaudeCodeLocalService.shared.rateLimitTier,
                    ClaudeCodeLocalService.shared.lastError?.localizedDescription
                )
            case .codexCli:
                codexLiveState()
            case .openRouter:
                openRouterLiveState()
            case .xai:
                xaiLiveState()
            case .kimiCode:
                (
                    KimiCodeService.shared.cachedHasAccess,
                    nil,
                    nil,
                    KimiCodeService.shared.lastError?.localizedDescription
                )
            case .zaiCodingPlan:
                (
                    ZaiCodingPlanService.shared.cachedHasAccess,
                    ZaiCodingPlanService.shared.planName,
                    nil,
                    ZaiCodingPlanService.shared.lastError?.localizedDescription
                )
            case .githubCopilot:
                (
                    GitHubCopilotService.shared.cachedHasAccess,
                    nil,
                    nil,
                    GitHubCopilotService.shared.lastError?.localizedDescription
                )
            case .museCode:
                (
                    MuseCodeService.shared.cachedHasAccess,
                    MuseCodeService.shared.planName,
                    nil,
                    MuseCodeService.shared.lastError?.localizedDescription
                )
            case .museApp:
                (
                    MuseAppService.shared.cachedHasAccess,
                    MuseAppService.shared.planName,
                    nil,
                    MuseAppService.shared.lastError?.localizedDescription
                )
            case .claudePlatform:
                (
                    ClaudePlatformService.shared.cachedHasAccess,
                    nil,
                    nil,
                    ClaudePlatformService.shared.lastError?.localizedDescription
                )
            case .antigravity:
                (
                    AntigravityService.shared.cachedHasAccess,
                    nil,
                    nil,
                    AntigravityService.shared.lastError?.localizedDescription
                )
            }

        return ProviderSettingsFacts(
            service: service,
            isEnabled: ProviderVisibilityStore.shared.isEnabled(service),
            hasAccess: live.hasAccess,
            subscriptionType: live.subscription,
            rateLimitTier: live.tier,
            errorText: live.error,
            updatedText: matching.filter(\.hasMetrics).map(\.updatedText).first ?? "No data",
            worstBand: matching.compactMap(\.band).max(by: { $0.severity < $1.severity }),
            authNotice: sharedNotice(in: matching),
            emptyStatusLabel: matching.compactMap(\.emptyStatusLabel).first,
            codexAuthFileDisplayPath: CodexHomeDirectory.authFileDisplayPath(
                for: CodexAccountStore.shared.accounts.first(where: \.isDefault) ?? .defaultAccount
            )
        )
    }

    /// Codex is connected when *any* enabled profile has a usable login: each
    /// profile owns a `CODEX_HOME`, so a signed-in custom profile keeps the
    /// Status row and the sidebar health dot honest even with the default
    /// sentinel logged out or disabled.
    @MainActor
    private static func codexLiveState() -> (
        hasAccess: Bool,
        subscription: String?,
        tier: String?,
        error: String?
    ) {
        let service = CodexCliLocalService.shared
        let accounts = CodexAccountStore.shared.enabledAccounts
        return (
            service.hasAccess(in: accounts),
            service.subscriptionType,
            nil,
            service.firstError(for: accounts)?.localizedDescription
        )
    }

    @MainActor
    private static func xaiLiveState() -> (
        hasAccess: Bool,
        subscription: String?,
        tier: String?,
        error: String?
    ) {
        let grok = GrokCLIUsageService.shared
        let cursor = CursorLocalService.shared
        let accounts = GrokAccountStore.shared.enabledAccounts
        let summary = XAISettingsSummary(
            grokConnected: accounts.contains(where: grok.cachedCanAccess(account:)),
            cursorConnected: cursor.hasAccess,
            grokPlan: grok.subscriptionType,
            cursorPlan: cursor.subscriptionType
        )
        let hasAccess = summary.isConnected
        // One healthy source keeps the card quiet; a Grok-only user is never
        // flagged for a Cursor login they never had.
        let error = hasAccess
            ? nil
            : XAISettingsSummary.errorText(
                grokError: grok.firstError(for: accounts),
                cursorError: cursor.lastError,
                cursorProbe: cursor.credentialProbe
            )
        return (hasAccess, summary.planLabel, nil, error)
    }

    /// OpenRouter is connected when any enabled key has its Keychain item —
    /// same any-enabled-profile semantics as Codex and Grok.
    @MainActor
    private static func openRouterLiveState() -> (
        hasAccess: Bool,
        subscription: String?,
        tier: String?,
        error: String?
    ) {
        let service = OpenRouterService.shared
        let accounts = OpenRouterAccountStore.shared.enabledAccounts
        return (
            accounts.contains(where: service.cachedCanAccess(account:)),
            nil,
            nil,
            service.lastError?.localizedDescription
        )
    }
}
