import Foundation
import SwiftUI
import MeterBarShared

/// One provider card's worth of display data, shared by the popover and the
/// dashboard. Replaces two near-identical private snapshot/limit type pairs
/// (`PopoverProviderSnapshot`/`PopoverLimit` and `DashboardProviderSnapshot`/
/// `DashboardLimit`) whose duplicated logic had already drifted — the two
/// copies disagreed on the third limit's label rule, and the dashboard's hero
/// icon was re-derived by string-matching rendered title copy.
struct ProviderSnapshot: Identifiable {
    let id: String
    let title: String
    let service: ServiceType
    let updatedAt: Date?
    let limits: [SnapshotLimit]
    let emptyDetail: String
    let extraUsage: ExtraUsageStatus?
    let resetCreditsAvailable: Int?
    let accountID: UUID?
    /// Auth/staleness overlay for this card, or `nil` when the account is
    /// healthy. Deliberately separate from `band`, which stays a pure function
    /// of the percentages even when those percentages came from a stale cache.
    /// Defaulted so direct memberwise construction (mostly tests and previews)
    /// keeps meaning "nothing to overlay" without restating it everywhere. It is
    /// a `var` only because a defaulted `let` is dropped from the memberwise
    /// initializer entirely, which would leave the builder unable to set it.
    var authNotice: ProviderAuthNotice?
    /// Account type ("Ultra", "Pro") when the provider reports one. A `var`
    /// for the same memberwise-initializer reason as `authNotice`.
    var planLabel: String?

    /// Replaces "Updated …" when a retained reading must say when it was taken.
    /// Defaulted so existing memberwise construction keeps the relative stamp.
    var freshnessNote: String?
    /// A successful answer without a quota reading, distinct from being offline.
    var emptyStatusLabel: String?
    /// Requests used when the provider reports no quota for them.
    var requestsUsed: Int?

    /// Readiness checks that are not passing for this card's provider or
    /// account. The popover reduces them to one status word; the hover card
    /// lists them in full. Defaulted for the same memberwise reason as above.
    var issues: [ReadinessCheck] = []

    /// The worst level across `issues`, or `nil` when there are none.
    var issueLevel: ReadinessLevel? {
        issues.map(\.level).max(by: { $0.severity < $1.severity })
    }

    /// Identity that survives an account rename. `id` embeds the display title,
    /// so anything persisted per provider (a floating tile) keys on this instead.
    var stableKey: String {
        "\(service.rawValue)|\(accountID?.uuidString ?? "default")"
    }

    var logoKind: ProviderLogoKind { .forService(service) }
    var accentColor: Color { MeterBarTheme.accent(for: service) }

    var displayedExtraUsage: ExtraUsageStatus? {
        ExtraUsageDisplayPolicy.visibleStatus(for: service, status: extraUsage)
    }

    /// Positive banked reset count eligible for display, suppressed when the
    /// snapshot is stale, signed out, missing metrics, or has a failing setup check.
    var displayedResetCreditsAvailable: Int? {
        let hasStatusOverride = ProviderCardPresentation.setupStatusText(for: self) != nil
            || authNotice != nil
            || !hasMetrics
        guard !hasStatusOverride, let count = resetCreditsAvailable, count > 0 else { return nil }
        return count
    }

    var updatedText: String {
        if let freshnessNote, !freshnessNote.isEmpty {
            return freshnessNote
        }
        guard let updatedAt else { return emptyStatusLabel == nil ? "No data" : emptyDetail }
        return "Updated \(UsageFormat.relative(updatedAt))"
    }

    /// Whether the provider has reported metrics at all (drives whether the
    /// dashboard renders a card for it).
    var hasMetrics: Bool { updatedAt != nil }

    /// The provider-wide limit closest to exhaustion — what the card's status
    /// reflects. Model-scoped Sonnet/Fable and code-review windows remain
    /// visible on their own rows but do not mean the provider is unavailable.
    var primaryLimit: SnapshotLimit? {
        // A credit balance replaces the exhausted subscription window as the
        // glance. Those spent windows are omitted from the list, and this
        // still wins if a cached snapshot kept both.
        if let credit = limits.first(where: { $0.usageLimit.reading != .measured }) {
            return credit
        }
        return limits.filter(\.isProviderBlocking).min { $0.percentLeft < $1.percentLeft }
    }

    /// Severity band of the primary limit; `nil` when no limits are reported.
    var band: QuotaBand? {
        primaryLimit.map { QuotaBand.forPercentLeft($0.percentLeft) }
    }

    /// Session/weekly windows that can block normal provider usage. Secondary
    /// model/code-review quotas remain visible but must not collapse the entire
    /// provider card or claim the provider is unavailable.
    var blockingLimits: [SnapshotLimit] {
        let candidates = limits.map {
            ProviderBlockingCandidate(
                id: $0.id,
                role: $0.blockingRole,
                limit: $0.usageLimit
            )
        }
        let evaluation = ProviderBlockingPolicy.evaluate(
            service: service,
            extraUsage: extraUsage,
            candidates: candidates
        )
        let blockerIDs = Set(evaluation.providerBlockers.map(\.id))
        return limits.filter { blockerIDs.contains($0.id) }
    }

    /// Reset windows used by blocking-state UI. Filtering here prevents a
    /// simultaneous secondary-quota reset from being presented as the time at
    /// which normal provider usage resumes.
    var resetWindows: [ResetCountdownWindow] {
        guard showsQuotaReset else { return [] }
        return blockingLimits.map {
            ResetCountdownWindow(
                id: "\(id)-\($0.title)",
                title: $0.localizedTitle,
                limit: $0.usageLimit
            )
        }
    }

    /// A quota reset cannot repair sign-in or local credential access.
    var showsQuotaReset: Bool {
        guard authNotice == nil else { return false }
        return !issues.contains {
            $0.level == .fail && ($0.id == ReadinessCheckID.auth || $0.id == ReadinessCheckID.data)
        }
    }

    var hasExhaustedLimit: Bool { !blockingLimits.isEmpty }

    /// Export and public-profile rows follow the same collapsed state as the
    /// app: only blocking windows explain when provider usage can resume.
    var presentationLimits: [SnapshotLimit] {
        hasExhaustedLimit ? blockingLimits : limits
    }

    func presentationPrimaryLimit(now: Date) -> SnapshotLimit? {
        guard hasExhaustedLimit else {
            return primaryLimit
        }
        let candidates = blockingLimits.map {
            ProviderBlockingCandidate(id: $0.id, role: $0.blockingRole, limit: $0.usageLimit)
        }
        guard let headline = ProviderBlockingPolicy.headline(from: candidates, now: now) else {
            return primaryLimit
        }
        return blockingLimits.first { $0.id == headline.blocker.id }
    }

    /// Weekly exhaustion blocks the whole subscription even when the shorter
    /// session window still has room. Compact overview cards should prioritize
    /// that reset instead of spending space on the session gauge.
    var hasExhaustedWeeklyLimit: Bool {
        blockingLimits.contains { $0.kind == .weekly }
    }

    /// Detail surfaces should focus on the limit that is actually blocking use.
    /// When the weekly subscription quota is exhausted, every shorter or
    /// model-specific window is non-actionable until that weekly reset.
    var detailLimits: [SnapshotLimit] {
        guard hasExhaustedWeeklyLimit else { return limits }
        return limits.filter { $0.kind == .weekly }
    }

    // MARK: - Accessibility

    /// VoiceOver label for a provider card: provider name, severity band, and
    /// freshness — the same three facts the card renders in its header. Kept as
    /// a pure computed property (like `DailyUsageDay.chartAccessibilityLabel`)
    /// so the popover and dashboard cards can't drift and the composition is
    /// unit-testable without the network or a rendered view.
    /// The notice leads when present: reading a stale cache's band aloud as
    /// "Healthy" is exactly the failure this overlay exists to prevent.
    var accessibilityLabel: String {
        let status = authNotice?.shortLabel ?? emptyStatusLabel ?? band?.shortLabel ?? "No data"
        return "\(title), \(status), \(updatedText)"
    }

    /// VoiceOver value for a provider card: each quota window's reading spoken
    /// in order, so a `children: .combine` card announces as one coherent
    /// summary instead of a fragmented subview tree. Falls back to the card's
    /// empty-state copy when no windows are reported.
    var accessibilityValue: String {
        guard !limits.isEmpty else { return emptyDetail }
        return limits
            .map { "\($0.accessibilityLabel), \($0.accessibilityValue)" }
            .joined(separator: ", ")
    }
}

enum ExtraUsageDisplayPolicy {
    static func visibleStatus(for service: ServiceType, status: ExtraUsageStatus?) -> ExtraUsageStatus? {
        guard let status else { return nil }
        guard service == .claudeCode, status.state == .unknown else {
            return status
        }
        return ClaudeCodeLocalService.isOAuthUsageEnabled() ? status : nil
    }
}

struct SnapshotLimit: Identifiable {
    enum Kind {
        case session
        case weekly
        case codeReview
        case additional
    }

    let id: String
    let kind: Kind
    let title: String
    /// Which quota-window title the builder routed this limit to, or `nil` when
    /// the copy was handed in directly (previews, layout fixtures). Localization
    /// switches over this instead of over `title`, so renaming the English words
    /// cannot silently drop a locale back to English.
    let quotaTitleKey: ServiceType.QuotaTitleKey?
    let usageLimit: UsageLimit
    let valueStyle: ValueStyle
    /// A short explanation drawn under the gauge on the wider surfaces.
    var footnote: Footnote?

    enum ValueStyle: Equatable {
        case quota
        case currency
    }

    enum Footnote: Equatable {
        /// Cursor spends the included pool first; credits only start once it is gone.
        case includedBeforeCredits
    }

    var localizedFootnote: String? {
        switch footnote {
        case .includedBeforeCredits:
            return String(
                localized: "quota.footnote.included_before_credits",
                defaultValue: "Included usage is spent before credits."
            )
        case nil:
            return nil
        }
    }

    /// Routed construction: the shared key decides both the English words and
    /// the translated ones, so the two cannot disagree.
    init(
        id: String,
        kind: Kind,
        quotaTitleKey: ServiceType.QuotaTitleKey,
        usageLimit: UsageLimit,
        valueStyle: ValueStyle = .quota,
        footnote: Footnote? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = quotaTitleKey.englishTitle
        self.quotaTitleKey = quotaTitleKey
        self.usageLimit = usageLimit
        self.valueStyle = valueStyle
        self.footnote = footnote
    }

    /// Verbatim construction for copy that is not a routed quota window.
    init(id: String, kind: Kind, title: String, usageLimit: UsageLimit, valueStyle: ValueStyle = .quota) {
        self.id = id
        self.kind = kind
        self.title = title
        self.quotaTitleKey = nil
        self.usageLimit = usageLimit
        self.valueStyle = valueStyle
    }

    var usedPercent: Double {
        usageLimit.rawPercentage
    }

    /// Leftover amount for a remainder or allowance reading, in this limit's
    /// unit: `$0.00` for a currency-styled balance, `61,586.14` for credits.
    var formattedRemainder: String {
        usageLimit.formattedRemainder(asCurrency: valueStyle == .currency)
    }

    var percentLeft: Int {
        QuotaMath.percentLeft(for: usageLimit)
    }

    var isProviderBlocking: Bool {
        kind == .session || kind == .weekly
    }

    var blockingRole: ProviderBlockingCandidate.Role {
        switch kind {
        case .session:
            return .session
        case .weekly:
            return .weekly
        case .codeReview, .additional:
            return .secondary
        }
    }

    /// Pace copy differs for rolling session windows vs weekly/billing windows.
    /// Derived from the limit's kind, not by string-matching the display title.
    var paceContext: PaceLabelContext {
        switch kind {
        case .weekly:
            return .weekly
        case .additional:
            switch usageLimit.periodKind {
            case .weekly, .monthly, .billing:
                return .weekly
            case .session, .daily, .unknown, nil:
                return .session
            }
        case .session, .codeReview:
            return .session
        }
    }

    // MARK: - Accessibility

    private var isOut: Bool { percentLeft <= 0 }

    /// VoiceOver label naming this quota window, appending "estimated" when the
    /// total was derived rather than provider-reported (the visual "Estimated"
    /// tag). Shared by all three limit-row renderers so they read identically.
    var accessibilityLabel: String {
        usageLimit.isEstimated ? "\(title), estimated" : title
    }

    /// App-target projection for standard quota-window copy. Parsed model
    /// labels are provider data and remain verbatim.
    ///
    /// Which title applies — the OpenRouter exceptions, Cursor's included-pool
    /// split, Claude Code's model window — is decided once in `ServiceType`.
    /// This switch only supplies the app bundle's words for that decision, the
    /// same way `WidgetLocalizedContent.quotaTitle(for:)` supplies the widget
    /// bundle's. Matching on the English `title` instead would mean a rename in
    /// `ServiceType` quietly shipped English to every locale.
    var localizedTitle: String {
        guard let quotaTitleKey else { return title }
        switch quotaTitleKey {
        case .keyLimit:
            return String(localized: "quota.title.key_limit", defaultValue: "Key limit")
        case let .model(label):
            return label
                ?? String(localized: "quota.title.model", defaultValue: "Model")
        case .onDemand:
            return String(localized: "quota.title.on_demand", defaultValue: "On-demand")
        case .codeReview:
            return String(localized: "quota.title.code_review", defaultValue: "Code Review")
        case .cursorModels:
            return String(localized: "quota.title.cursor_models", defaultValue: "Cursor Models")
        case .session:
            return String(localized: "quota.title.session", defaultValue: "Session")
        case .accountCredits:
            return String(localized: "quota.title.account_credits", defaultValue: "Account credits")
        case .otherModels:
            return String(localized: "quota.title.other_models", defaultValue: "Other Models")
        case .monthly:
            return String(localized: "quota.title.monthly", defaultValue: "Monthly")
        case .weekly:
            return String(localized: "quota.title.weekly", defaultValue: "Weekly")
        case .daily:
            return String(localized: "quota.title.daily", defaultValue: "Daily")
        case .billingCycle:
            return String(localized: "quota.title.billing_cycle", defaultValue: "Billing cycle")
        case .quota:
            return String(localized: "quota.title.quota", defaultValue: "Quota")
        }
    }

    /// Localized equivalent used by UI surfaces. The English property above is
    /// retained for existing non-UI callers and compatibility tests.
    var localizedAccessibilityLabel: String {
        usageLimit.isEstimated ? LocalizedUsageFormat.estimatedLabel(localizedTitle) : localizedTitle
    }

    /// VoiceOver value for a quota window: how much is left and how much is
    /// used/spent, mirroring the trailing value + used-value copy the rows
    /// render. Currency-style limits (OpenRouter key/credit balances) speak
    /// dollars; quota-style limits speak percentages.
    var accessibilityValue: String {
        switch usageLimit.reading {
        case .unlimited:
            return "Unlimited credits"
        case .remainder, .allowance:
            return "\(formattedRemainder) left"
        case .measured:
            break
        }
        if valueStyle == .currency {
            let left = UsageFormat.cost(max(0, usageLimit.total - usageLimit.used))
            return "\(left) left, \(UsageFormat.cost(usageLimit.used)) spent"
        }
        let trailing = (isOut && !usageLimit.isEstimated) ? "Out" : usageLimit.percentLeftText
        return "\(trailing), \(usageLimit.usedPercentageText)"
    }

    /// Localized equivalent used by app views and VoiceOver.
    var localizedAccessibilityValue: String {
        switch usageLimit.reading {
        case .unlimited:
            return "Unlimited credits"
        case .remainder, .allowance:
            return LocalizedUsageFormat.amountLeft(formattedRemainder)
        case .measured:
            break
        }
        if valueStyle == .currency {
            let left = LocalizedUsageFormat.amountLeft(
                UsageFormat.cost(max(0, usageLimit.total - usageLimit.used))
            )
            let spent = LocalizedUsageFormat.amountSpent(UsageFormat.cost(usageLimit.used))
            return LocalizedUsageFormat.pairedValue(left, spent)
        }
        let trailing = (isOut && !usageLimit.isEstimated)
            ? LocalizedUsageFormat.out()
            : LocalizedUsageFormat.percentLeft(usageLimit)
        return LocalizedUsageFormat.pairedValue(trailing, LocalizedUsageFormat.percentUsed(usageLimit))
    }
}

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
                openRouterAccounts: stores.openRouterAccounts,
                openRouterAccountMetrics: stores.dataManager.openRouterAccountMetrics,
                openRouterAccountAccess: openRouterAccountAccess,
                grokHasAccess: stores.grokService.hasAccess,
                simpleProviderAccess: simpleProviderAccess,
                simpleProviderNotes: [
                    .githubCopilot: stores.githubCopilotService.supportNote,
                    .museCode: stores.museCodeService.statusNote,
                    .claudePlatform: stores.claudePlatformService.statusNote,
                    .antigravity: stores.antigravityService.statusNote
                ].compactMapValues { $0 },
                simpleProviderFreshness: [
                    .museCode: stores.museCodeService.asOfNote,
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
                    .museCode: PlanLabel.make(service: .museCode, token: stores.museCodeService.planName)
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
            if service == .museCode, metrics == nil,
               input.simpleProviderAccess[service] == true,
               input.simpleProviderNotes[service] == MuseCodeCopy.idle,
               input.lastErrors.simpleProviders[service] == nil,
               input.parseHealth[service]?.isSustainedOrParseFailure != true {
                card.emptyStatusLabel = "Idle"
            }
            result.append(card)
        }

        return orderedForDisplay(applyingPlanLabels(to: result, input: input))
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
             .claudePlatform,
             .antigravity:
            lastError = input.lastErrors.simpleProviders[service]
            probed = input.simpleProviderAccess[service]
            usesAPIKey = service != .kimiCode && service != .museCode && service != .antigravity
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

extension Array where Element == ProviderSnapshot {
    var statusItemPinOptions: [StatusItemPinOption] {
        flatMap { snapshot in
            snapshot.limits.map { limit in
                StatusItemPinOption(
                    id: StatusItemPinKey.make(
                        service: snapshot.service,
                        accountID: snapshot.accountID,
                        windowID: limit.id
                    ),
                    title: "\(snapshot.title) · \(limit.title)"
                )
            }
        }
    }
}

extension Array where Element == ProviderSnapshot {
    /// How many account cards this list draws for one provider. A shared-
    /// branding sub-pool card (Cursor's Grok Bot) must never inflate this:
    /// going from one to two here is supposed to mean the user genuinely has
    /// two accounts on that provider, which the popover's account-count badge
    /// states outright to the user.
    func accountCardCount(for service: ServiceType) -> Int {
        filter { $0.service == service }.count
    }

    /// The card that speaks for one provider account. Prefers an exhausted
    /// card so callers like the dashboard's Costs panel can surface that
    /// provider's next reset, but a sub-pool card can never win this
    /// selection — it is not the account, however exhausted it looks.
    func accountSnapshot(for service: ServiceType) -> ProviderSnapshot? {
        let matches = filter { $0.service == service }
        return matches.first(where: \.hasExhaustedLimit) ?? matches.first
    }
}

extension Array where Element == ProviderSnapshot {
    /// The single tightest provider-wide quota window across every provider —
    /// what the overview hero reports. Model-specific exhaustion is scoped to
    /// its own row and must not collapse the global provider summary.
    var tightestLimit: SnapshotLimit? {
        compactMap(\.primaryLimit).min { $0.percentLeft < $1.percentLeft }
    }

    /// Ranks these providers by remaining headroom — the "what should I use
    /// next?" answer. Pass the *unfiltered* snapshot list: the planner needs the
    /// providers with no cached usage in order to list them under its no-data
    /// state instead of silently dropping them. Hidden providers never appear
    /// here because `ProviderSnapshotBuilder` only emits enabled services, so
    /// they are omitted from every recommendation surface for free.
    func headroomRecommendation(now: Date = Date()) -> ProviderRecommendation {
        var displayOrderByService: [ServiceType: Int] = [:]
        let candidates = map { snapshot -> ProviderRecommendationCandidate in
            let displayOrder = displayOrderByService[snapshot.service, default: 0]
            displayOrderByService[snapshot.service] = displayOrder + 1
            return ProviderRecommendationCandidate(
                id: snapshot.id,
                name: snapshot.title,
                service: snapshot.service,
                displayOrder: displayOrder,
                sessionLimit: snapshot.limits.first { $0.kind == .session }?.usageLimit,
                weeklyLimit: snapshot.limits.first { $0.kind == .weekly }?.usageLimit,
                lastUpdated: snapshot.updatedAt,
                // A signed-out or unreachable account can still hold a fresh,
                // healthy-looking cache. Recommending it would send the user to
                // a tool they cannot actually run.
                unavailableReason: snapshot.authNotice.map { .blocked($0.shortLabel) }
            )
        }
        return ProviderRecommendationPlanner.rank(candidates: candidates, now: now)
    }
}
