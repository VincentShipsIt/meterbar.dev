import Foundation
import MeterBarShared

enum ProviderSnapshotBuilder {
    struct Input {
        var metrics: [ServiceType: UsageMetrics]
        /// Clock for cache-freshness. Injectable so stale-cache fixtures do not
        /// depend on wall time.
        var now = Date()
        /// Provider-level parse health. Applied only to a card whose own
        /// refresh failed, so one broken custom profile cannot mark siblings.
        var parseHealth: [ServiceType: ProviderParseHealthRecord] = [:]
        var codexAccounts: [CodexAccount] = [.defaultAccount]
        var codexAccountMetrics: [UUID: UsageMetrics] = [:]
        /// Last observed Codex auth result per account id. Empty means "nothing
        /// probed yet", which leaves the default sentinel on `codexCliHasAccess`.
        var codexAccountAccess: [UUID: Bool] = [:]
        var grokAccounts: [GrokAccount] = [.defaultAccount]
        var grokAccountMetrics: [UUID: UsageMetrics] = [:]
        /// Last observed Grok auth result per account id. Empty means unprobed.
        var grokAccountAccess: [UUID: Bool] = [:]
        var claudeAccounts: [ClaudeCodeAccount]
        var claudeAccountMetrics: [UUID: UsageMetrics]
        var enabledServices: Set<ServiceType>
        /// Per-account auth/staleness, keyed by account id. Defaulted so the
        /// non-Claude call sites (and every existing test) keep compiling; an
        /// absent entry simply means "nothing to overlay".
        var claudeAccountStates: [UUID: ClaudeCodeAuthState] = [:]
        var claudeCodeHasAccess: Bool = false
        var codexCliHasAccess: Bool = false
        /// Last Cursor probe. `nil` is unprobed; `false` is confirmed signed-out.
        var cursorHasAccess: Bool?
        /// The saved Cursor sign-in is past its own expiry.
        var cursorSignInExpired = false
        /// Per-key Keychain probes and refresh errors for the OpenRouter cards.
        var openRouterAccounts: [OpenRouterAccount] = []
        var openRouterAccountMetrics: [UUID: UsageMetrics] = [:]
        var openRouterAccountAccess: [UUID: Bool] = [:]
        var grokHasAccess: Bool = false
        /// Access probe per single-account provider (Kimi Code, …). A missing
        /// entry is "unprobed", the same as Cursor's `nil`.
        var simpleProviderAccess: [ServiceType: Bool] = [:]
        /// A precise, authored explanation to show on an empty single-account
        /// card instead of the generic setup prompt (Copilot's usage-only and
        /// unsupported account shapes).
        var simpleProviderNotes: [ServiceType: String] = [:]
        /// Header stamp for a retained simple-provider reading, such as Muse's
        /// idle window. Unused when the card has no bars.
        var simpleProviderFreshness: [ServiceType: String] = [:]
        var lastErrors: ProviderPresentationHealth.LastErrors = .init()
        /// Plan label per provider, from the live CLI/API credentials. Those
        /// credentials belong to the default account, so only that card (or the
        /// sole enabled card) shows it; a custom profile never inherits it.
        var planLabels: [ServiceType: String] = [:]
        /// Account type per account id, for providers where each profile has its
        /// own (OpenRouter keys). Wins over `planLabels` for that card.
        var accountPlanLabels: [UUID: String] = [:]

        /// Live stores the popover, dashboard, and settings cards share.
        /// Grouped so `live(stores:parseHealth:)` stays under the parameter cap.
        struct LiveStores {
            var dataManager: UsageDataManager
            var claudeAccounts: [ClaudeCodeAccount]
            var codexAccounts: [CodexAccount]
            var grokAccounts: [GrokAccount]
            var openRouterAccounts: [OpenRouterAccount]
            var enabledServices: Set<ServiceType>
            var claudeCodeService: ClaudeCodeLocalService
            var codexCliService: CodexCliLocalService
            var cursorService: CursorLocalService
            var openRouterService: OpenRouterService
            var grokService: GrokCLIUsageService
            /// Defaulted so the views that build stores need no edit per provider.
            var kimiCodeService: KimiCodeService = .shared
            var zaiCodingPlanService: ZaiCodingPlanService = .shared
            var githubCopilotService: GitHubCopilotService = .shared
            var museCodeService: MuseCodeService = .shared
            var museAppService: MuseAppService = .shared
            var claudePlatformService: ClaudePlatformService = .shared
            var antigravityService: AntigravityService = .shared
        }

        /// Builds Input here so lastError / parse health / Grok access cannot
        /// drift apart across those surfaces.
        @MainActor
        static func live(
            stores: LiveStores,
            parseHealth: [ServiceType: ProviderParseHealthRecord],
            now: Date = Date()
        ) -> Input {
            let enabled = stores.enabledServices
            let grokAccountAccess: [UUID: Bool] = enabled.contains(.xai)
                ? Dictionary(uniqueKeysWithValues: stores.grokAccounts.map {
                    ($0.id, stores.grokService.cachedCanAccess(account: $0))
                })
                : [:]
            let openRouterAccountAccess: [UUID: Bool] = enabled.contains(.openRouter)
                ? Dictionary(uniqueKeysWithValues: stores.openRouterAccounts.map {
                    ($0.id, stores.openRouterService.cachedCanAccess(account: $0))
                })
                : [:]
            var simpleProviderAccess: [ServiceType: Bool] = [:]
            if enabled.contains(.kimiCode) {
                simpleProviderAccess[.kimiCode] = stores.kimiCodeService.cachedHasAccess
            }
            if enabled.contains(.zaiCodingPlan) {
                simpleProviderAccess[.zaiCodingPlan] = stores.zaiCodingPlanService.cachedHasAccess
            }
            if enabled.contains(.githubCopilot) {
                simpleProviderAccess[.githubCopilot] = stores.githubCopilotService.cachedHasAccess
            }
            if enabled.contains(.museCode) {
                simpleProviderAccess[.museCode] = stores.museCodeService.cachedHasAccess
            }
            if enabled.contains(.museApp) {
                simpleProviderAccess[.museApp] = stores.museAppService.cachedHasAccess
            }
            if enabled.contains(.claudePlatform) {
                simpleProviderAccess[.claudePlatform] = stores.claudePlatformService.cachedHasAccess
            }
            if enabled.contains(.antigravity) {
                simpleProviderAccess[.antigravity] = stores.antigravityService.cachedHasAccess
            }

            return Input(
                metrics: stores.dataManager.metrics,
                now: now,
                parseHealth: parseHealth,
                codexAccounts: stores.codexAccounts,
                codexAccountMetrics: stores.dataManager.codexAccountMetrics,
                codexAccountAccess: stores.codexCliService.accountAccess,
                grokAccounts: stores.grokAccounts,
                grokAccountMetrics: stores.dataManager.grokAccountMetrics,
                grokAccountAccess: grokAccountAccess,
                claudeAccounts: stores.claudeAccounts,
                claudeAccountMetrics: stores.dataManager.claudeCodeAccountMetrics,
                enabledServices: enabled,
                claudeAccountStates: stores.dataManager.claudeCodeAccountStates,
                claudeCodeHasAccess: stores.claudeCodeService.hasAccess,
                codexCliHasAccess: stores.codexCliService.hasAccess,
                cursorHasAccess: stores.cursorService.hasAccess,
                cursorSignInExpired: stores.cursorService.credentialProbe == .expiredToken,
                openRouterAccounts: stores.openRouterAccounts,
                openRouterAccountMetrics: stores.dataManager.openRouterAccountMetrics,
                openRouterAccountAccess: openRouterAccountAccess,
                grokHasAccess: stores.grokService.hasAccess,
                simpleProviderAccess: simpleProviderAccess,
                simpleProviderNotes: [
                    .githubCopilot: stores.githubCopilotService.supportNote,
                    .museCode: stores.museCodeService.statusNote,
                    .museApp: stores.museAppService.statusNote,
                    .claudePlatform: stores.claudePlatformService.statusNote,
                    .antigravity: stores.antigravityService.statusNote
                ].compactMapValues { $0 },
                simpleProviderFreshness: [
                    .museCode: stores.museCodeService.asOfNote,
                    .museApp: stores.museAppService.usageNote,
                    .claudePlatform: stores.claudePlatformService.balanceNote
                ].compactMapValues { $0 },
                lastErrors: ProviderPresentationHealth.LastErrors(
                    cursor: stores.cursorService.lastError,
                    codexAccounts: stores.dataManager.accountFailures(for: .codexCli),
                    grokAccounts: stores.dataManager.accountFailures(for: .xai),
                    openRouterAccounts: stores.dataManager.accountFailures(for: .openRouter),
                    simpleProviders: [
                        .kimiCode: stores.kimiCodeService.lastError,
                        .zaiCodingPlan: stores.zaiCodingPlanService.lastError,
                        .githubCopilot: stores.githubCopilotService.lastError,
                        .museCode: stores.museCodeService.lastError,
                        .museApp: stores.museAppService.lastError,
                        .claudePlatform: stores.claudePlatformService.lastError,
                        .antigravity: stores.antigravityService.lastError
                    ].compactMapValues { $0 }
                ),
                planLabels: [
                    .claudeCode: PlanLabel.make(
                        service: .claudeCode,
                        token: stores.claudeCodeService.subscriptionType,
                        rateLimitTier: stores.claudeCodeService.rateLimitTier
                    ),
                    .codexCli: PlanLabel.make(service: .codexCli, token: stores.codexCliService.subscriptionType),
                    .xai: PlanLabel.make(service: .xai, token: stores.grokService.subscriptionType)
                        ?? PlanLabel.make(service: .xai, token: stores.cursorService.subscriptionType),
                    .zaiCodingPlan: PlanLabel.make(
                        service: .zaiCodingPlan,
                        token: stores.zaiCodingPlanService.planName
                    ),
                    .museCode: PlanLabel.make(service: .museCode, token: stores.museCodeService.planName),
                    .museApp: PlanLabel.make(service: .museApp, token: stores.museAppService.planName)
                ].compactMapValues { $0 },
                accountPlanLabels: stores.openRouterService.accountIsFreeTier.compactMapValues {
                    PlanLabel.openRouterTier(isFreeTier: $0)
                }
            )
        }
    }

    /// The cards every live surface draws, read from the app's shared stores.
    ///
    /// A SwiftUI caller must still observe those stores (as `@StateObject`) so
    /// it redraws when one of them changes; this only reads them.
    @MainActor
    static func liveSnapshots(now: Date = Date()) -> [ProviderSnapshot] {
        snapshots(.live(
            stores: .init(
                dataManager: .shared,
                claudeAccounts: ClaudeCodeAccountStore.shared.accounts,
                codexAccounts: CodexAccountStore.shared.accounts,
                grokAccounts: GrokAccountStore.shared.accounts,
                openRouterAccounts: OpenRouterAccountStore.shared.accounts,
                enabledServices: ProviderVisibilityStore.shared.enabledServices,
                claudeCodeService: .shared,
                codexCliService: .shared,
                cursorService: .shared,
                openRouterService: .shared,
                grokService: .shared
            ),
            parseHealth: ProviderParseHealthStore.shared.records,
            now: now
        ))
    }

    /// Builds the provider cards. Emission order follows each store; the
    /// returned array is then sorted for display: same subscription stays
    /// together, groups sit at their earliest label, labels inside a group
    /// are alphabetical. Providers without metrics are included with an
    /// empty-state detail so the popover can render a "waiting / log in"
    /// card; the dashboard filters those out via `hasMetrics`.
    static func snapshots(_ input: Input) -> [ProviderSnapshot] {
        var result: [ProviderSnapshot] = []

        if input.enabledServices.contains(.codexCli) {
            let enabledAccounts = input.codexAccounts.filter(\.isEnabled)
            if !enabledAccounts.isEmpty {
                for account in enabledAccounts {
                    let title = account.isDefault
                        && account.name == CodexAccount.defaultName
                        && enabledAccounts.count == 1
                        ? ServiceType.codexCli.shortName
                        : account.name
                    // A signed-in custom `CODEX_HOME` profile is waiting for a
                    // refresh, not for a login — only ask for one when this
                    // account's own probe says it has no usable token.
                    let emptyDetail = CodexAccountAccessProjection.isAuthenticated(
                        account: account,
                        accountAccess: input.codexAccountAccess,
                        defaultHasAccess: input.codexCliHasAccess
                    )
                        ? "Waiting for refresh"
                        : "Run codex login"
                    let fallbackMetrics = account.isDefault
                        && enabledAccounts.count == 1
                        && input.codexAccountMetrics.isEmpty
                        ? input.metrics[.codexCli]
                        : nil
                    let metrics = input.codexAccountMetrics[account.id] ?? fallbackMetrics
                    result.append(snapshot(
                        title: title,
                        service: .codexCli,
                        metrics: metrics,
                        emptyDetail: emptyDetail,
                        accountID: account.id,
                        authNotice: notice(
                            for: .codexCli,
                            accountID: account.id,
                            metrics: metrics,
                            input: input
                        )
                    ))
                }
            }
        }

        if input.enabledServices.contains(.claudeCode) {
            let enabledAccounts = input.claudeAccounts.filter(\.isEnabled)
            let accountMetrics = input.claudeAccountMetrics
            if !enabledAccounts.isEmpty {
                for account in enabledAccounts {
                    let title = account.isDefault
                        && account.name == ClaudeCodeAccount.defaultName
                        && enabledAccounts.count == 1
                        ? ServiceType.claudeCode.shortName
                        : account.name
                    let emptyDetail = account.isDefault && input.claudeCodeHasAccess
                        ? "Waiting for refresh"
                        : "Run claude login"
                    let metrics = accountMetrics[account.id] ?? (account.isDefault ? input.metrics[.claudeCode] : nil)
                    result.append(snapshot(
                        title: title,
                        service: .claudeCode,
                        metrics: metrics,
                        emptyDetail: emptyDetail,
                        accountID: account.id,
                        authNotice: notice(
                            for: .claudeCode,
                            accountID: account.id,
                            metrics: metrics,
                            input: input
                        )
                    ))
                }
            }
        }

        if input.enabledServices.contains(.openRouter) {
            let enabledAccounts = input.openRouterAccounts.filter(\.isEnabled)
            for account in enabledAccounts {
                let title = account.isDefault
                    && account.name == OpenRouterAccount.defaultName
                    && enabledAccounts.count == 1
                    ? ServiceType.openRouter.shortName
                    : account.name
                let fallbackMetrics = account.isDefault
                    && enabledAccounts.count == 1
                    && input.openRouterAccountMetrics.isEmpty
                    ? input.metrics[.openRouter]
                    : nil
                let metrics = input.openRouterAccountMetrics[account.id] ?? fallbackMetrics
                let hasKey = input.openRouterAccountAccess[account.id] == true
                result.append(snapshot(
                    title: title,
                    service: .openRouter,
                    metrics: metrics,
                    emptyDetail: hasKey ? "Waiting for refresh" : "Add an OpenRouter API key",
                    accountID: account.id,
                    authNotice: notice(
                        for: .openRouter,
                        accountID: account.id,
                        metrics: metrics,
                        input: input
                    )
                ))
            }
        }

        if input.enabledServices.contains(.xai) {
            let enabledAccounts = input.grokAccounts.filter(\.isEnabled)
            // The default account's card also carries the Cursor dashboard,
            // folded into `metrics[.xai]` by `XAIUsageMerger`; every other
            // profile is Grok-only.
            for account in enabledAccounts {
                let title = account.isDefault
                    && account.name == GrokAccount.defaultName
                    && enabledAccounts.count == 1
                    ? ServiceType.xai.shortName
                    : account.name
                let metrics = account.isDefault
                    ? input.metrics[.xai] ?? input.grokAccountMetrics[account.id]
                    : input.grokAccountMetrics[account.id]
                result.append(snapshot(
                    title: title,
                    service: .xai,
                    metrics: metrics,
                    emptyDetail: xaiEmptyDetail(isDefault: account.isDefault, metrics: metrics, input: input),
                    accountID: account.id,
                    authNotice: notice(for: .xai, accountID: account.id, metrics: metrics, input: input)
                ))
            }
            // Cursor alone (no Grok profile enabled) still deserves its card.
            if enabledAccounts.contains(where: \.isDefault) == false, let metrics = input.metrics[.xai] {
                result.append(snapshot(
                    title: ServiceType.xai.shortName,
                    service: .xai,
                    metrics: metrics,
                    emptyDetail: xaiEmptyDetail(isDefault: true, metrics: metrics, input: input),
                    accountID: nil,
                    authNotice: notice(for: .xai, accountID: nil, metrics: metrics, input: input)
                ))
            }
        }

        for service in ServiceType.simpleProviderCases where input.enabledServices.contains(service) {
            // Metrics with no window at all (a Copilot account with no
            // documented allowance) have nothing to draw: the card stays a
            // status row and says why, rather than expanding to nothing.
            let metrics = input.metrics[service].flatMap { $0.hasData ? $0 : nil }
            var card = snapshot(
                title: service.shortName,
                service: service,
                metrics: metrics,
                emptyDetail: input.simpleProviderNotes[service]
                    ?? (input.simpleProviderAccess[service] == true
                        ? "Waiting for refresh"
                        : service.simpleProviderSetupPrompt),
                accountID: nil,
                authNotice: notice(for: service, accountID: nil, metrics: metrics, input: input),
                freshnessNote: metrics == nil ? nil : input.simpleProviderFreshness[service]
            )
            if metrics == nil { card.emptyStatusLabel = emptyStatusLabel(for: service, input: input) }
            result.append(card)
        }

        return orderedForDisplay(applyingPlanLabels(to: result, input: input))
    }

    /// The provider answered, and the answer has no quota to draw. Nil while it
    /// is signed out or failing: those states speak for themselves.
    private static func emptyStatusLabel(for service: ServiceType, input: Input) -> String? {
        guard input.simpleProviderAccess[service] == true,
              input.lastErrors.simpleProviders[service] == nil,
              input.parseHealth[service]?.isSustainedOrParseFailure != true else { return nil }
        switch (service, input.simpleProviderNotes[service]) {
        case (.museCode, MuseCodeCopy.idle): return "Idle"
        case (.museApp, MuseAppAccountSupport.unlimited.message): return "No limit"
        case (.museApp, MuseAppAccountSupport.notReported.message): return "Not reported"
        default: return nil
        }
    }

    /// Stamps each provider's plan onto the card that owns the live credentials:
    /// the sole account card, or the default account when several exist.
    private static func applyingPlanLabels(to cards: [ProviderSnapshot], input: Input) -> [ProviderSnapshot] {
        guard !input.planLabels.isEmpty || !input.accountPlanLabels.isEmpty else { return cards }
        let defaultIDs: [ServiceType: UUID] = [
            .claudeCode: input.claudeAccounts.first(where: \.isDefault)?.id,
            .codexCli: input.codexAccounts.first(where: \.isDefault)?.id,
            .xai: input.grokAccounts.first(where: \.isDefault)?.id,
            .openRouter: input.openRouterAccounts.first(where: \.isDefault)?.id
        ].compactMapValues { $0 }
        let multiAccountServices: Set<ServiceType> = [.claudeCode, .codexCli, .xai, .openRouter]
        return cards.map { card in
            if let id = card.accountID, let label = input.accountPlanLabels[id] {
                var labelled = card
                labelled.planLabel = label
                return labelled
            }
            guard let label = input.planLabels[card.service] else { return card }
            let isDefaultAccount = card.accountID != nil && card.accountID == defaultIDs[card.service]
            // Multi-profile providers keep their live credentials on the
            // default profile only, so a lone custom profile never inherits it.
            // Single-account providers have one card that owns them.
            let ownsCredentials = multiAccountServices.contains(card.service) ? isDefaultAccount : true
            guard ownsCredentials else { return card }
            var labelled = card
            labelled.planLabel = label
            return labelled
        }
    }

    /// Connection-health overlay for one card. Claude states still win for
    /// login/unavailable/error; lastUpdated and parse health then apply so a
    /// connected-but-aged cache is Stale, not Healthy. Non-Claude cards use
    /// lastError + access + parse health. Provider-level parse health only
    /// upgrades a card whose own refresh failed.
    private static func notice(
        for service: ServiceType,
        accountID: UUID?,
        metrics: UsageMetrics?,
        input: Input
    ) -> ProviderAuthNotice? {
        if service == .claudeCode,
           let state = accountID.flatMap({ input.claudeAccountStates[$0] }),
           let claudeNotice = ProviderAuthNotice.forState(state) {
            return claudeNotice
        }

        let lastError: ServiceError?
        let probed: Bool?
        let usesAPIKey: Bool
        switch service {
        case .codexCli:
            lastError = accountID.flatMap { input.lastErrors.codexAccounts[$0] }
            probed = accountID.flatMap { input.codexAccountAccess[$0] }
            usesAPIKey = false
        case .xai:
            (lastError, probed) = xaiHealth(accountID: accountID, input: input)
            usesAPIKey = false
        case .openRouter:
            // A key-scoped card speaks only about its own key: another key's
            // failure or missing credential must never dim this card.
            lastError = accountID.flatMap { input.lastErrors.openRouterAccounts[$0] }
            probed = accountID.flatMap { input.openRouterAccountAccess[$0] }
            usesAPIKey = true
        case .claudeCode:
            lastError = nil
            probed = input.claudeCodeHasAccess ? true : nil
            usesAPIKey = false
        case .kimiCode,
             .zaiCodingPlan,
             .githubCopilot,
             .museCode,
             .museApp,
             .claudePlatform,
             .antigravity:
            lastError = input.lastErrors.simpleProviders[service]
            probed = input.simpleProviderAccess[service]
            usesAPIKey = ![.kimiCode, .museCode, .museApp, .antigravity].contains(service)
        }

        let parseHealth = input.parseHealth[service]
        let refresh = ProviderPresentationHealth.refreshOutcome(
            lastError: lastError,
            parseHealth: parseHealth,
            lastUpdated: metrics?.lastUpdated
        )
        return ProviderPresentationHealth.notice(
            access: ProviderPresentationHealth.access(
                probed: probed,
                lastError: lastError,
                usesAPIKey: usesAPIKey
            ),
            refresh: refresh,
            lastUpdated: metrics?.lastUpdated,
            parseHealth: parseHealth,
            now: input.now
        )
    }

    /// Stable card order for the popover, Overview, and Limits.
    ///
    /// Group by subscription so two Claude (or Codex, or Grok) accounts stay
    /// adjacent. Place each group where its alphabetically-earliest label
    /// belongs, then sort labels inside the group. Focus/selection must not
    /// call this with a different ranking — clicking a card scrolls to it.
    static func orderedForDisplay(_ snapshots: [ProviderSnapshot]) -> [ProviderSnapshot] {
        let groupKeyByService: [ServiceType: String] = Dictionary(
            grouping: snapshots,
            by: \.service
        ).mapValues { group in
            group.map(\.title).min { lhs, rhs in
                lhs.localizedStandardCompare(rhs) == .orderedAscending
            } ?? ""
        }

        return snapshots.sorted { lhs, rhs in
            let lhsGroup = groupKeyByService[lhs.service] ?? lhs.title
            let rhsGroup = groupKeyByService[rhs.service] ?? rhs.title
            let groupOrder = lhsGroup.localizedStandardCompare(rhsGroup)
            if groupOrder != .orderedSame {
                return groupOrder == .orderedAscending
            }
            if lhs.service != rhs.service {
                let typeOrder = lhs.service.shortName.localizedStandardCompare(rhs.service.shortName)
                if typeOrder != .orderedSame {
                    return typeOrder == .orderedAscending
                }
            }
            let titleOrder = lhs.title.localizedStandardCompare(rhs.title)
            if titleOrder != .orderedSame {
                return titleOrder == .orderedAscending
            }
            return lhs.id < rhs.id
        }
    }

    static func snapshot(
        title: String,
        service: ServiceType,
        metrics: UsageMetrics?,
        emptyDetail: String,
        accountID: UUID? = nil,
        authNotice: ProviderAuthNotice? = nil,
        freshnessNote: String? = nil
    ) -> ProviderSnapshot {
        ProviderSnapshot(
            // Disambiguate by account id so two accounts that share a display
            // name (e.g. both "Work") don't collide on a single Identifiable
            // id, which would corrupt the ForEach rendering the cards.
            id: "\(service.rawValue)-\(title)-\(accountID?.uuidString ?? "default")",
            title: title,
            service: service,
            updatedAt: metrics?.lastUpdated,
            limits: limits(for: metrics, account: ProviderAccount(
                service: service, scope: accountID.map { .account(AccountID($0)) } ?? .providerWide
            )),
            emptyDetail: emptyDetail,
            extraUsage: metrics?.extraUsage,
            resetCreditsAvailable: metrics?.resetCreditsAvailable,
            accountID: accountID,
            authNotice: authNotice,
            freshnessNote: freshnessNote,
            requestsUsed: metrics?.requestsUsed
        )
    }

    /// Empty-card copy for xAI: ready once either source is connected,
    /// otherwise point at the Grok CLI login (Cursor is the secondary path).
    /// A reading without any limit is an answer, so that card says so.
    private static func xaiEmptyDetail(isDefault: Bool, metrics: UsageMetrics?, input: Input) -> String {
        if let requestsUsed = metrics?.requestsUsed {
            return ProviderCardPresentation.requestsUsedText(requestsUsed)
        }
        if metrics != nil { return "No quota limit reported" }
        if isDefault, input.grokHasAccess || input.cursorHasAccess == true {
            return "Waiting for refresh"
        }
        if isDefault, input.cursorSignInExpired { return "Sign in to Cursor again" }
        return "Run grok login"
    }

    /// Connection health for an xAI card. The default card speaks for both
    /// sources (Grok CLI and the Cursor dashboard): one healthy source is
    /// enough to stay quiet, so a Grok-only user is never flagged for a Cursor
    /// login they never had. Custom Grok profiles are Grok-only.
    private static func xaiHealth(accountID: UUID?, input: Input) -> (ServiceError?, Bool?) {
        let grokError = accountID.flatMap { input.lastErrors.grokAccounts[$0] }
        let grokProbed = accountID.flatMap { input.grokAccountAccess[$0] }
        let isDefaultCard = accountID == nil
            || accountID == input.grokAccounts.first(where: \.isDefault)?.id
        guard isDefaultCard else { return (grokError, grokProbed) }

        let cursorError = input.lastErrors.cursor
        let cursorProbed = input.cursorHasAccess
        let grokHealthy = grokProbed == true && grokError == nil
        let cursorHealthy = cursorProbed == true && cursorError == nil
        if grokHealthy || cursorHealthy { return (nil, true) }
        let probed = [grokProbed, cursorProbed].contains(true) ? true : (grokProbed ?? cursorProbed)
        return (grokError ?? cursorError, probed)
    }

    static func limits(for metrics: UsageMetrics?, account: ProviderAccount) -> [SnapshotLimit] {
        guard let metrics, metrics.service == account.service else { return [] }
        let service = account.service

        var result: [SnapshotLimit] = []
        let creditMeterIsActive = metrics.additionalLimits.contains { $0.reading != .measured }
        if let session = metrics.quotaReading(for: .session, account: account).window?.limit,
           !Self.hidesExhaustedSubscription(session, creditMeterIsActive: creditMeterIsActive) {
            result.append(SnapshotLimit(
                id: "session",
                kind: .session,
                quotaTitleKey: service.sessionQuotaTitleKey(
                    limitTotal: session.total,
                    periodKind: session.periodKind
                ),
                usageLimit: session,
                valueStyle: service.usesCurrencyValueStyle ? .currency : .quota
            ))
        }
        if let weekly = metrics.quotaReading(for: .weekly, account: account).window?.limit,
           !Self.hidesExhaustedSubscription(weekly, creditMeterIsActive: creditMeterIsActive) {
            result.append(SnapshotLimit(
                id: "weekly",
                kind: .weekly,
                quotaTitleKey: service.weeklyQuotaTitleKey(
                    limitTotal: weekly.total,
                    periodKind: weekly.periodKind
                ),
                usageLimit: weekly,
                valueStyle: service.usesCurrencyValueStyle ? .currency : .quota,
                footnote: service == .xai && metrics.codeReviewLimit != nil ? .includedBeforeCredits : nil
            ))
        }
        if let codeReview = metrics.quotaReading(for: .codeReview, account: account).window?.limit {
            // Claude's third window is model-scoped and has changed names
            // across CLI releases. Preserve the parsed label instead of
            // relabeling Fable as Sonnet; legacy caches use a neutral fallback.
            result.append(SnapshotLimit(
                id: "codeReview",
                kind: .codeReview,
                quotaTitleKey: service.codeReviewQuotaTitleKey(modelLimitLabel: metrics.modelLimitLabel),
                usageLimit: codeReview
            ))
        }
        for index in metrics.additionalQuotaReadings.indices {
            guard let additional = metrics.quotaReading(
                for: .additional(UInt(index)), account: account
            ).window?.limit else { continue }
            let quotaTitleKey = service.additionalQuotaTitleKey(for: additional)
            result.append(SnapshotLimit(
                id: additionalLimitID(for: additional, index: index),
                kind: .additional,
                quotaTitleKey: quotaTitleKey,
                usageLimit: additional,
                valueStyle: service == .claudePlatform && additional.reading == .measured ? .currency : .quota
            ))
        }
        return result
    }

    /// An exhausted included window is not the pool being spent once a credit
    /// meter is present. Code review and other additional pools stay.
    private static func hidesExhaustedSubscription(
        _ limit: UsageLimit,
        creditMeterIsActive: Bool
    ) -> Bool {
        creditMeterIsActive && limit.reading == .measured && limit.isAtLimit
    }

    /// Identity for an extra window, preferring its provider-supplied name over
    /// its position in `additionalLimits`.
    ///
    /// Position is only stable while the list is. Codex's reserve row appears
    /// and disappears with the plan's weekly quota, and `StatusItemPinKey`
    /// persists whatever id was current when the user pinned it — so a
    /// positional id would hand a returning row a key that no longer matches
    /// its pin. Unnamed windows keep the positional id they already ship with.
    private static func additionalLimitID(for limit: UsageLimit, index: Int) -> String {
        guard let slug = limit.label.map(slugified), !slug.isEmpty else {
            return "additional-\(index)"
        }
        return slug
    }

    /// Lowercased, hyphen-joined runs of alphanumerics — "Luna Reserve" becomes
    /// `luna-reserve`. Pin keys are compared by exact string equality and are
    /// written to user defaults, so the id must not carry spaces or casing that
    /// a later rename would perturb.
    private static func slugified(_ label: String) -> String {
        label
            .lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .joined(separator: "-")
    }
}
