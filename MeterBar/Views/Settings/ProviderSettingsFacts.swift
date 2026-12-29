import MeterBarShared
import SwiftUI

/// The per-provider facts the Providers settings tab renders.
///
/// Before this type, the settings view carried ~7 helpers
/// (`providerSourceText`, `providerStatusText`, `providerStatusColor`,
/// `providerPlanText`, `providerHasAccess`, `providerErrorText`, plan/tier
/// formatting) that each re-`switch`ed over `ServiceType`. That spread one
/// provider's display rules across a dozen call sites, so a change to, say, the
/// Claude plan string had to be made in several places.
///
/// `ProviderSettingsFacts` collapses those switches to a single point: the view
/// gathers each provider's *primitive* live state once (via one `switch`) and
/// this value type derives every displayed string/color from it. Because the
/// derivation takes plain values, it is unit-testable without live services.
struct ProviderSettingsFacts {
    let service: ServiceType
    /// Whether the provider is toggled on in Tracked Providers.
    let isEnabled: Bool
    /// Whether the provider's local credentials/CLI are reachable.
    let hasAccess: Bool
    /// Raw subscription/plan token from the provider service (unformatted).
    let subscriptionType: String?
    /// Claude-only rate-limit tier token (unformatted); `nil` for others.
    let rateLimitTier: String?
    /// Last refresh error, already localized; `nil` when the last refresh was clean.
    let errorText: String?
    /// Human "Updated …" string derived from the newest snapshot for this provider.
    let updatedText: String
    /// The single most-severe quota band across this provider's windows.
    let worstBand: QuotaBand?
    /// Card-level connection overlay when every visible card for this provider
    /// agrees. Kept separate from `worstBand` so a stale 70%-left cache is not
    /// labelled Healthy. `nil` when cards disagree (one failed custom must not
    /// paint a healthy sibling) or when nothing is overlayed.
    var authNotice: ProviderAuthNotice?
    /// A successful answer without quota, shared with the provider card.
    var emptyStatusLabel: String?

    /// Overlay shown on the Settings row only when every metered card carries
    /// the same notice. Distinct overlays (stale vs attention) must not collapse
    /// to whichever card happens to come first.
    static func sharedNotice(in snapshots: [ProviderSnapshot]) -> ProviderAuthNotice? {
        let metered = snapshots.filter(\.hasMetrics)
        let notices = metered.compactMap(\.authNotice)
        guard !metered.isEmpty, notices.count == metered.count else { return nil }
        let labels = Set(notices.map(\.shortLabel))
        guard labels.count == 1 else { return nil }
        return notices.first
    }

    /// Display path of the Codex auth file (only used by the Codex source line).
    let codexAuthFileDisplayPath: String

    /// Where MeterBar reads this provider's usage from — shown in the header
    /// subtitle and the Overview "Source" row.
    var sourceText: String {
        switch service {
        case .claudeCode:
            "Claude CLI /usage"
        case .codexCli:
            "\(codexAuthFileDisplayPath) + ChatGPT usage API"
        case .openRouter:
            "OpenRouter credits + key APIs"
        case .xai:
            "Grok CLI billing (ACP) + Cursor usage API"
        case .kimiCode:
            "Kimi Code sign-in or API key + managed usage API"
        case .zaiCodingPlan:
            "Z.ai monitor quota API (API key)"
        case .githubCopilot:
            "GitHub billing REST API (fine-grained token)"
        case .museCode:
            "muse usage (Muse CLI), then the api.meta.ai account endpoint"
        case .museApp:
            "muse.ai settings action (session cookie)"
        case .claudePlatform:
            "Claude Console billing endpoints (platform.claude.com session)"
        case .antigravity:
            "agy -p /usage --output-format json (Antigravity CLI)"
        }
    }

    /// Formatted plan/tier line for the Overview "Plan" row; `nil` when the
    /// provider reports nothing plan-shaped (e.g. OpenRouter).
    var planText: String? {
        switch service {
        case .claudeCode:
            // The renamed plan ("Ultra", "Max") already folds in the tier, so
            // the raw `default_claude_max_20x` token would only contradict it.
            return PlanLabel.make(
                service: .claudeCode,
                token: subscriptionType,
                rateLimitTier: rateLimitTier
            )
        case .codexCli:
            return subscriptionType?.capitalized.nilIfEmpty
        case .openRouter:
            return nil
        case .xai:
            // Grok's plan token is already human-facing (e.g. "SuperGrok"),
            // so it is shown verbatim; lowercase legacy Cursor tokens
            // (e.g. "pro") are title-cased.
            guard let plan = subscriptionType?.nilIfEmpty else { return nil }
            return plan == plan.lowercased() ? plan.capitalized : plan
        case .kimiCode:
            return nil
        case .zaiCodingPlan:
            return subscriptionType?.capitalized.nilIfEmpty
        case .githubCopilot:
            return nil
        case .museCode, .museApp:
            // The tier name is provider data and stays as given.
            return subscriptionType?.nilIfEmpty
        case .claudePlatform:
            return nil
        case .antigravity:
            return nil
        }
    }

    /// The Overview error notice. When the failure is one MeterBar authored, it
    /// also knows the step that clears it — and the notice is the only surface
    /// with room to say it, so the recovery rides along instead of leaving the
    /// user with a diagnosis and no action.
    var noticeText: String? {
        guard let errorText else { return nil }
        guard let failure = ClaudeCodeParseFailure(message: errorText) else { return errorText }
        return "\(failure.message). \(failure.recovery)"
    }

    /// One-word connection/health status shown in the Overview "Status" row.
    var statusText: String {
        guard isEnabled else {
            return "Disabled"
        }
        guard hasAccess else {
            return "Not connected"
        }
        if let authNotice {
            return authNotice.shortLabel
        }
        if errorText != nil {
            return "Refresh failed"
        }
        if let emptyStatusLabel { return emptyStatusLabel }
        if let worstBand {
            return worstBand.shortLabel
        }
        return "Waiting for refresh"
    }

    /// Color paired with `statusText`. Secondary until the provider is both
    /// enabled and connected; warning on error; otherwise the band color.
    var statusColor: Color {
        guard isEnabled, hasAccess else {
            return .secondary
        }
        if let authNotice {
            switch authNotice {
            case .loginRequired, .attention:
                return MeterBarTheme.warning
            case .stale, .notConnected:
                return .secondary
            }
        }
        if errorText != nil {
            return MeterBarTheme.warning
        }
        if let worstBand {
            return worstBand.color
        }
        return .secondary
    }
}

extension QuotaBand {
    /// Ordering used to pick the single most-severe band across a provider's
    /// windows. Higher = worse.
    var severity: Int {
        switch self {
        case .healthy:
            0
        case .tight:
            1
        case .critical:
            2
        case .exhausted:
            3
        }
    }
}

extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
