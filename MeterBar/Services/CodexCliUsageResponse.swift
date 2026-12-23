import Foundation
import MeterBarShared

// MARK: - Response Models

/// Response structure for Codex CLI usage API from https://chatgpt.com/backend-api/wham/usage
nonisolated struct CodexCliUsageResponse: Codable {
    let planType: String
    let rateLimit: RateLimit?  // Can be null for free accounts
    let codeReviewRateLimit: CodeReviewRateLimit?
    let credits: Credits?  // Can be null for free accounts
    let spendControl: SpendControl?
    let rateLimitResetCredits: RateLimitResetCredits?
    /// Separately metered pools that sit beside the plan's own rate limit.
    /// MeterBar surfaces the Luna reserve out of this array; the deprecated
    /// Codex Spark windows that share it are read past, not mapped.
    let additionalRateLimits: CodexAdditionalRateLimits?
    /// The banner OpenAI shows when a plan's quota is spent and requests are
    /// being served from a fallback pool instead.
    let rateLimitUpsell: CodexRateLimitUpsell?

    enum CodingKeys: String, CodingKey {
        case planType = "plan_type"
        case rateLimit = "rate_limit"
        case codeReviewRateLimit = "code_review_rate_limit"
        case credits
        case spendControl = "spend_control"
        case rateLimitResetCredits = "rate_limit_reset_credits"
        case additionalRateLimits = "additional_rate_limits"
        case rateLimitUpsell = "rate_limit_upsell"
    }

    /// Whether the account has currently hit a plan rate limit.
    ///
    /// Used both to gate the Luna reserve fallback and to choose between
    /// `applicable_available_count` and `available_count` on
    /// `rate_limit_reset_credits` (when unblocked, OpenAI reports
    /// `applicable_available_count: 0` even while `available_count` is positive).
    var isLimitReached: Bool {
        if rateLimit?.limitReached == true {
            return true
        }
        let windows = [rateLimit?.primaryWindow, rateLimit?.secondaryWindow].compactMap { $0 }
        return windows.contains { $0.usedPercent >= 100 }
    }

    /// Number of banked "rate-limit resets" available on the account.
    ///
    /// While unblocked, OpenAI reports `applicable_available_count: 0` alongside
    /// a positive `available_count` (verified live 2026-12-17), because no limit
    /// has been reached for a credit to apply to yet. Once a limit is reached,
    /// `applicable_available_count` is preferred so eligibility and the displayed
    /// count only promise credits that can actually clear that limit (#580).
    var resetCreditsAvailable: Int? {
        rateLimitResetCredits?.resolvedAvailableCount(isLimitReached: isLimitReached)
    }

    /// Whether requests are currently being served from the reserve pool rather
    /// than the plan's own quota.
    ///
    /// The upsell banner is OpenAI's own answer to that question, so it leads.
    /// `limit_reached` is the fallback: the banner is a marketing surface and
    /// can be withdrawn, while the exhausted window is the condition the
    /// reserve exists for. Either signal alone is enough — requiring both would
    /// hide the reserve exactly when the user needs it.
    var isServingFromReserve: Bool {
        if rateLimitUpsell?.bannerType == CodexRateLimitUpsell.lunaReserveBannerType {
            return true
        }
        return rateLimit?.limitReached == true
    }

    /// The reserve pool's window, or `nil` when no reserve is being served, the
    /// payload reports none, or it cannot be named.
    ///
    /// Deliberately gated on `isServingFromReserve`: the reserve is reported
    /// whether or not it is in use, and a full bar beside a healthy weekly one
    /// is noise. It earns its row only once the plan's own quota is gone.
    var reserveLimit: UsageLimit? {
        guard isServingFromReserve,
              let reserve = additionalRateLimits?.pools.first(where: { $0.isReserve }),
              let window = reserve.rateLimit?.primaryWindow,
              let label = CodexReserveLabel.make(
                  modelSlug: reserve.normalModelSlug,
                  limitName: reserve.limitName
              )
        else {
            return nil
        }
        return window.usageLimit(
            periodKind: window.isSessionWindow ? .session : .weekly,
            label: label
        )
    }

    /// Maps the Codex credits/spend payload onto the shared extra-usage status.
    ///
    /// Codex "extra usage" means pay-as-you-go credits/overage consumed once the plan's
    /// rate limit is hit. Because a false "Off" gives dangerous false confidence, this is
    /// safety-biased: we only report `.off` when the payload positively proves overage is
    /// disabled (the credits object is present and explicitly empty with no overage signal).
    /// Any positive signal is `.on`; an absent credits object is `.unknown`, never `.off`.
    var extraUsageStatus: ExtraUsageStatus {
        // Positive evidence that overage spending is possible / enabled.
        if let credits {
            if credits.unlimited == true {
                return ExtraUsageStatus(state: .on, detail: "Unlimited credits")
            }

            let balance = credits.balance ?? 0
            if credits.hasCredits == true || balance > 0 {
                return ExtraUsageStatus(state: .on, detail: onDetail(balance: balance))
            }

            if credits.overageLimitReached == true {
                return ExtraUsageStatus(state: .on, detail: "Overage in use")
            }
        }

        // A configured spend cap (or a reached cap) means overage billing is set up.
        if let limit = spendControl?.individualLimit, limit > 0 {
            return ExtraUsageStatus(state: .on, detail: "Overage cap \(ExtraUsageStatus.formatAmount(limit))")
        }
        if spendControl?.reached == true {
            return ExtraUsageStatus(state: .on, detail: "Overage in use")
        }

        // Authoritative evidence overage is disabled: all three flags decoded to an
        // explicit `false` (not merely absent or undecodable — see `Credits.decodeBool`)
        // and no balance.
        if let credits,
           credits.unlimited == false,
           credits.hasCredits == false,
           (credits.balance ?? 0) == 0,
           credits.overageLimitReached == false {
            return ExtraUsageStatus(state: .off, detail: nil)
        }

        // No credits object, or one whose flags could not be positively established
        // either way → we cannot determine the state. Never report a false "Off".
        return ExtraUsageStatus(state: .unknown, detail: nil)
    }

    private func onDetail(balance: Double) -> String {
        var detail = "\(CreditQuantityFormat.grouped(balance)) in credits"
        if let limit = spendControl?.individualLimit, limit > 0 {
            detail += " · cap \(ExtraUsageStatus.formatAmount(limit))"
        }
        return detail
    }
}

// MARK: - Response → UsageMetrics mapping

extension CodexCliUsageResponse {
    /// Pure mapping from the decoded Codex usage payload to the shared
    /// `UsageMetrics`. Extracted from `fetchUsageMetrics()` so the window/limit
    /// derivation is unit-testable with fixture JSON, no network.
    ///
    /// Windows map by reported duration rather than response position: a
    /// sub-day window is the session limit and a day-or-longer window is the
    /// weekly limit. This matters when OpenAI temporarily disables the 5-hour
    /// limit and moves the only remaining weekly window into `primary_window`.
    /// Free accounts (null `rate_limit`) carry no windows, only the
    /// extra-usage/reset-credit signals.
    nonisolated func toUsageMetrics() -> UsageMetrics {
        guard let rateLimit else {
            // Free accounts have a null rate_limit — no quota windows to report.
            return UsageMetrics(
                service: .codexCli,
                sessionLimit: nil,
                weeklyLimit: nil,
                codeReviewLimit: nil,
                extraUsage: extraUsageStatus,
                resetCreditsAvailable: resetCreditsAvailable,
                additionalLimits: additionalLimits
            )
        }

        let quotaWindows = [rateLimit.primaryWindow, rateLimit.secondaryWindow].compactMap { $0 }
        // Credits replace the included windows only once every one of them is
        // spent. Code review is a separate pool and stays either way.
        let creditMeterReplacesSubscription = creditUsageLimit != nil
        let sessionLimit = creditMeterReplacesSubscription
            ? nil
            : quotaWindows.first(where: { $0.isSessionWindow })?.usageLimit
        let weeklyLimit = creditMeterReplacesSubscription
            ? nil
            : quotaWindows.first(where: { $0.isWeeklyWindow })?.usageLimit

        // Code review rate limit (7 days window) = code review limit
        let codeReviewLimit = codeReviewRateLimit?.primaryWindow.usageLimit

        return UsageMetrics(
            service: .codexCli,
            sessionLimit: sessionLimit,
            weeklyLimit: weeklyLimit,
            codeReviewLimit: codeReviewLimit,
            extraUsage: extraUsageStatus,
            resetCreditsAvailable: resetCreditsAvailable,
            additionalLimits: additionalLimits
        )
    }

    /// Extra windows beyond the named slots. The reserve maps only while it is
    /// the pool being served. Prepaid credits map only once the included
    /// subscription window is exhausted and they are the pool being spent.
    /// The other pool this array carries today is the deprecated Codex Spark,
    /// and giving a retired model two bars on the card would be worse than silence.
    nonisolated private var additionalLimits: [UsageLimit] {
        [reserveLimit, creditUsageLimit].compactMap { $0 }
    }

    /// Leftover prepaid credits, once they replace an exhausted subscription
    /// window. Absent while any included window still has quota, and absent
    /// while the Luna reserve is the pool actually serving requests.
    ///
    /// `credits.balance` is a credit count. A scalar `individual_limit` is a
    /// dollar spend cap and is not the bar. A nested allowance object is the
    /// bar only when it is the same pool as the balance, or the balance is absent.
    nonisolated private var creditUsageLimit: UsageLimit? {
        guard reserveLimit == nil,
              includedSubscriptionIsExhausted,
              let credits,
              let limit = creditLimit(from: credits)
        else {
            return nil
        }
        return limit
    }

    nonisolated private var includedSubscriptionIsExhausted: Bool {
        guard let rateLimit else { return false }
        let windows = [rateLimit.primaryWindow, rateLimit.secondaryWindow].compactMap { $0 }
        guard !windows.isEmpty else { return true }
        return windows.allSatisfy { $0.usedPercent >= 100 }
    }

    nonisolated private func creditLimit(from credits: Credits) -> UsageLimit? {
        if credits.unlimited == true {
            return UsageLimit(
                used: 0,
                total: 0,
                resetTime: nil,
                label: Self.creditLimitLabel,
                reading: .unlimited
            )
        }
        if let allowance = spendControl?.creditAllowance {
            let remaining = max(0, allowance.limit - allowance.used)
            let balance = credits.balance
            let balanceAgrees = balance == nil
                || abs((balance ?? 0) - remaining) <= 0.05
            if balanceAgrees {
                return UsageLimit(
                    used: allowance.used,
                    total: allowance.limit,
                    resetTime: allowance.resetAt,
                    label: Self.creditLimitLabel,
                    reading: .allowance
                )
            }
        }
        guard let balance = credits.balance else { return nil }
        let remaining = max(0, balance)
        guard remaining > 0 else { return nil }
        return UsageLimit(
            used: 0,
            total: remaining,
            resetTime: nil,
            label: Self.creditLimitLabel,
            reading: .remainder
        )
    }

    nonisolated private static let creditLimitLabel = "Credits"
}
