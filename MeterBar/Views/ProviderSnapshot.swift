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
