import Foundation
import MeterBarShared
import AppKit
import Combine
import os

/// Service for fetching Codex CLI usage data from https://chatgpt.com/backend-api/wham/usage
/// Reads the authentication token from `CODEX_HOME/auth.json` (stored by Codex
/// CLI; `CODEX_HOME` defaults to `~/.codex`).
/// Similar to ClaudeCodeLocalService, but for Codex CLI usage tracking.
///
/// The API endpoint returns usage data with:
/// - Short window: normally a 5-hour limit (18000 seconds)
/// - Long window: normally a 7-day limit (604800 seconds)
/// - Code review rate limit: 7-day limit for code review features
///
/// The short/long windows have historically occupied `primary_window` and
/// `secondary_window`, respectively. Their positions are not stable when OpenAI
/// disables one window, so mapping uses each window's reported duration.
class CodexCliLocalService: ObservableObject {
    static let shared = CodexCliLocalService()

    // ChatGPT Codex endpoints used by the installed Codex CLI/app-server.
    private let usageEndpoint = "https://chatgpt.com/backend-api/wham/usage"
    private let resetCreditsEndpoint = "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits"
    private let consumeResetCreditEndpoint =
        "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits/consume"

    // Shared URLSession with the standard usage-request timeouts
    private let urlSession: URLSession

    /// Raw bytes of `CODEX_HOME/auth.json`, behind a closure so tests can supply a
    /// fixture without a real credential file on disk (the auth file never
    /// exists on CI). Defaults to reading the real path. `@Sendable` because the
    /// read is disk I/O and must be callable off the main actor.
    nonisolated private let authFileDataProvider: @Sendable (CodexAccount) -> Data?

    /// Auth state of the *default* profile only. Kept for the default sentinel's
    /// own presentation and for callers that predate multi-account Codex; every
    /// per-account question goes through `accountAccess` instead.
    @Published private(set) var hasAccess: Bool = false
    @Published private(set) var subscriptionType: String?

    /// Last observed auth result per Codex profile, keyed by account id.
    ///
    /// Each profile points at its own `CODEX_HOME`, so a signed-in custom
    /// profile is connected even when the default sentinel is logged out or
    /// disabled. Probing is a file read plus a JSON/JWT decode, so results are
    /// cached here rather than recomputed on every render.
    @Published private(set) var accountAccess: [UUID: Bool] = [:]

    /// Last fetch failure per Codex profile, keyed by account id.
    ///
    /// `UsageDataManager` fans usage fetches out across every enabled profile
    /// concurrently, so a single shared error would end up describing whichever
    /// profile happened to finish last — a signed-out secondary profile's
    /// "Not authenticated" shown beside a healthy default, or a real default
    /// failure blanked by a later success. Keying by account keeps each fetch
    /// speaking only for itself.
    @Published private(set) var accountErrors: [UUID: ServiceError] = [:]

    /// Defaults reproduce the production singleton; tests inject a fixture
    /// auth-file provider.
    init(
        authFileDataProvider: (@Sendable () -> Data?)? = nil,
        accountAuthFileDataProvider: (@Sendable (CodexAccount) -> Data?)? = nil,
        urlSession: URLSession = ServiceSupport.session
    ) {
        self.urlSession = urlSession
        if let accountAuthFileDataProvider {
            self.authFileDataProvider = accountAuthFileDataProvider
        } else if let authFileDataProvider {
            self.authFileDataProvider = { _ in authFileDataProvider() }
        } else {
            self.authFileDataProvider = { account in
                Self.defaultAuthFileDataProvider(account: account)
            }
        }
        Task.detached(priority: .utility) { [weak self] in self?.checkAccess() }
    }

    /// Reads `CODEX_HOME/auth.json` using the same resolver as readiness,
    /// activity, and cost scans.
    nonisolated private static func defaultAuthFileDataProvider(account: CodexAccount) -> Data? {
        let path = CodexHomeDirectory.authFilePath(for: account)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return FileManager.default.contents(atPath: path)
    }

    // MARK: - Auth File Access

    /// Read OAuth access token from `CODEX_HOME/auth.json`.
    /// This file is created and maintained by the Codex CLI when user logs in.
    /// `nonisolated`: disk I/O — never call this synchronously from the main actor.
    nonisolated func getAuthToken(account: CodexAccount = .defaultAccount) -> String? {
        guard let token = readAuthFile(account: account)?.tokens?.accessToken else {
            return nil
        }

        guard !OAuthTokenExpiry.isExpired(jwt: token) else {
            return nil
        }

        return token
    }

    /// Read account ID from `CODEX_HOME/auth.json`.
    /// Required for the ChatGPT-Account-Id header to get team/workspace data
    nonisolated func getAccountId(account: CodexAccount = .defaultAccount) -> String? {
        readAuthFile(account: account)?.tokens?.accountId
    }

    nonisolated private func readAuthFile(account: CodexAccount) -> CodexAuthFile? {
        guard let data = authFileDataProvider(account) else { return nil }
        return try? JSONDecoder().decode(CodexAuthFile.self, from: data)
    }

    nonisolated func hasAccess(account: CodexAccount) -> Bool {
        getAuthToken(account: account) != nil
    }

    /// `nonisolated` is load-bearing — see the lifetime note below. Do not
    /// re-isolate this to the main actor.
    nonisolated func canAccess(account: CodexAccount) async -> Bool {
        // Callers must not reach this through a stored `(CodexAccount) async ->
        // Bool` closure. Such a closure is an abstract function type, so the
        // account is passed indirectly (`@in_guaranteed`) through a
        // reabstraction thunk and this frame receives an address it does not
        // own; the copy below then retained a dead `String` and faulted in
        // `swift_retain` at `0x8`. That was the 1.8.3/1.8.31/1.8.32 crash, and
        // the fix lives at the call site — `CodexAccountSettingsRow` now binds
        // the account into a `() async -> Bool` closure so no thunk exists.
        //
        // What this function still owes its callers:
        //   1. `nonisolated` — under `SWIFT_APPROACHABLE_CONCURRENCY` that means
        //      `nonisolated(nonsending)`, so the body starts on the caller's
        //      executor with no entry hop.
        //   2. Copy into frame-owned storage first, then never read `account`
        //      again — every later use goes through `snapshot`.
        //
        // Do *not* re-verify a change here by checking instruction ordering
        // inside this function: that criterion passed on 1.8.32 and the app
        // still crashed, because the incoming address was already dead. The
        // criterion that matters is at the call site (see the note in
        // `CodexAccountSettingsRow.init`).
        let snapshot = account
        let accountID = snapshot.id
        let isDefault = snapshot.isDefault

        let isAuthenticated = await Task.detached(priority: .userInitiated) { [self] in
            hasAccess(account: snapshot)
        }.value

        await MainActor.run {
            record(isAuthenticated, accountID: accountID, isDefault: isDefault)
        }
        return isAuthenticated
    }

    /// Check and update access status
    nonisolated func checkAccess(account: CodexAccount = .defaultAccount) {
        let hasToken = getAuthToken(account: account) != nil
        ServiceSupport.applyOnMain { [weak self] in
            self?.record(hasToken, for: account)
        }
    }

    /// Single writer for auth state. The shared `hasAccess`/`subscriptionType`
    /// pair still describes the default sentinel, so a custom profile records
    /// only its own entry and never publishes over the default's.
    private func record(_ isAuthenticated: Bool, for account: CodexAccount) {
        record(isAuthenticated, accountID: account.id, isDefault: account.isDefault)
    }

    private func record(_ isAuthenticated: Bool, accountID: UUID, isDefault: Bool) {
        accountAccess[accountID] = isAuthenticated
        guard isDefault else { return }
        hasAccess = isAuthenticated
        if !isAuthenticated { subscriptionType = nil }
    }

    /// Cached auth state for one profile, falling back to the shared flag for
    /// the default sentinel until its first per-account probe lands.
    func isAuthenticated(account: CodexAccount) -> Bool {
        CodexAccountAccessProjection.isAuthenticated(
            account: account,
            accountAccess: accountAccess,
            defaultHasAccess: hasAccess
        )
    }

    /// Provider-level connection state across the supplied profiles — normally
    /// `CodexAccountStore.shared.enabledAccounts`.
    func hasAccess(in accounts: [CodexAccount]) -> Bool {
        CodexAccountAccessProjection.hasAnyAccess(
            accounts: accounts,
            accountAccess: accountAccess,
            defaultHasAccess: hasAccess
        )
    }

    /// Provider-level error across the supplied profiles, in the order given —
    /// normally `CodexAccountStore.shared.enabledAccounts`, so the default
    /// profile's failure is the one the UI reports.
    func firstError(for accounts: [CodexAccount]) -> ServiceError? {
        accounts.lazy.compactMap { self.accountErrors[$0.id] }.first
    }

    // MARK: - Usage Fetching

    func fetchUsageMetrics(account: CodexAccount = .defaultAccount) async throws -> UsageMetrics {
        // Auth-file read is disk I/O; the app target runs async bodies on the
        // main actor (default MainActor isolation), so hop off explicitly.
        let auth = await Task.detached(priority: .userInitiated) { [self] in
            (token: getAuthToken(account: account), accountId: getAccountId(account: account))
        }.value

        guard let token = auth.token else {
            let error = ServiceError.notAuthenticated
            await MainActor.run {
                self.accountErrors[account.id] = error
                self.record(false, for: account)
            }
            throw error
        }

        // The usage endpoint is the one Codex call that wants `*/*` rather than
        // JSON; everything else about the request is the shared shape.
        let request = try makeCodexRequest(
            endpoint: usageEndpoint,
            method: "GET",
            token: token,
            accountID: auth.accountId,
            accept: "*/*"
        )

        do {
            // Network + decode off the main actor — see `ServiceSupport.detached`
            // for the SIGSEGV rationale.
            let session = urlSession
            let (metrics, planType) = try await ServiceSupport.detached {
                let data = try await ServiceSupport.fetchValidatedData(request, session: session)
                // Codex CLI API uses Unix timestamps (Int64), not ISO8601 dates.
                let usageResponse = try JSONDecoder().decode(CodexCliUsageResponse.self, from: data)
                return (usageResponse.toUsageMetrics(), usageResponse.planType)
            }

            await MainActor.run {
                self.accountErrors.removeValue(forKey: account.id)
                self.record(true, for: account)
                if account.isDefault {
                    self.subscriptionType = planType
                }
            }

            // Pure response→UsageMetrics mapping (window math, code-review limit,
            // extra-usage + reset-credit derivation) lives on the response type
            // so it's unit-testable with fixture JSON, no network.
            return metrics
        } catch {
            let serviceError = ServiceSupport.serviceError(from: error)
            AppLog.usage.error("Codex usage fetch failed: \(serviceError.localizedDescription)")
            await MainActor.run {
                self.accountErrors[account.id] = serviceError
                if case .notAuthenticated = serviceError {
                    self.record(false, for: account)
                }
            }
            throw serviceError
        }
    }

    // MARK: - Reset-credit action

    /// Consumes one banked Codex rate-limit reset for `account`, then immediately
    /// re-fetches usage. The POST is sent once with a fresh idempotency key; the
    /// provider owns replay protection for that key.
    func consumeResetCredit(account: CodexAccount = .defaultAccount) async throws -> CodexResetCreditConsumption {
        let auth = await Task.detached(priority: .userInitiated) { [self] in
            (token: getAuthToken(account: account), accountId: getAccountId(account: account))
        }.value

        guard let token = auth.token else {
            throw ServiceError.notAuthenticated
        }

        let credits = try await fetchResetCredits(token: token, accountID: auth.accountId)
        guard let credit = credits.credits.first(where: { $0.isAvailableCodexReset }) else {
            throw CodexResetCreditError.noAvailableCredit
        }

        let payload = ConsumeResetCreditRequest(
            creditID: credit.id,
            redeemRequestID: UUID().uuidString.lowercased()
        )
        let payloadData: Data
        do {
            payloadData = try JSONEncoder().encode(payload)
        } catch {
            throw CodexResetCreditError.unexpectedResponse
        }

        var request = try makeCodexRequest(
            endpoint: consumeResetCreditEndpoint,
            method: "POST",
            token: token,
            accountID: auth.accountId
        )
        request.httpBody = payloadData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let response: ConsumeResetCreditResponse
        do {
            let session = urlSession
            let preparedRequest = request
            response = try await ServiceSupport.detached {
                let data = try await ServiceSupport.fetchValidatedData(preparedRequest, session: session)
                return try JSONDecoder().decode(ConsumeResetCreditResponse.self, from: data)
            }
        } catch {
            throw ServiceSupport.serviceError(from: error)
        }

        switch response.code {
        case .reset:
            break
        case .nothingToReset:
            throw CodexResetCreditError.nothingToReset
        case .noCredit:
            throw CodexResetCreditError.noAvailableCredit
        case .alreadyRedeemed:
            throw CodexResetCreditError.alreadyRedeemed
        }

        do {
            let refreshedMetrics = try await fetchUsageMetrics(account: account)
            return CodexResetCreditConsumption(
                windowsReset: response.windowsReset,
                refreshedMetrics: refreshedMetrics,
                usageRefreshErrorDescription: nil
            )
        } catch {
            // The credit was already consumed. Return success with a clear warning
            // so callers never invite a second, accidental redemption.
            return CodexResetCreditConsumption(
                windowsReset: response.windowsReset,
                refreshedMetrics: nil,
                usageRefreshErrorDescription: ServiceSupport.safeErrorMessage(for: error)
            )
        }
    }

    private func fetchResetCredits(token: String, accountID: String?) async throws -> ResetCreditsResponse {
        let request = try makeCodexRequest(
            endpoint: resetCreditsEndpoint,
            method: "GET",
            token: token,
            accountID: accountID
        )

        do {
            let session = urlSession
            return try await ServiceSupport.detached {
                let data = try await ServiceSupport.fetchValidatedData(request, session: session)
                return try JSONDecoder().decode(ResetCreditsResponse.self, from: data)
            }
        } catch {
            throw ServiceSupport.serviceError(from: error)
        }
    }

    /// Builds every ChatGPT-backed request: bearer auth, the workspace account
    /// header, and the browser identity the endpoint requires.
    ///
    /// The `ChatGPT-Account-Id` header is what makes the API return team data —
    /// without it a team account is reported as free.
    private func makeCodexRequest(
        endpoint: String,
        method: String,
        token: String,
        accountID: String?,
        accept: String = "application/json"
    ) throws -> URLRequest {
        guard let url = URL(string: endpoint) else {
            throw ServiceError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let accountID {
            request.setValue(accountID, forHTTPHeaderField: "ChatGPT-Account-Id")
        }
        ServiceSupport.applyBrowserHeaders(to: &request, for: .chatGPT, accept: accept)
        return request
    }

    // MARK: - Response Mapping

    /// Maps a decoded Codex usage response onto the shared `UsageMetrics` shape.
    /// Thin alias over `CodexCliUsageResponse.toUsageMetrics()` — the single
    /// implementation of the window/limit derivation — kept so both fixture
    /// test suites exercise the same code path.
    nonisolated static func mapUsageResponse(_ usageResponse: CodexCliUsageResponse) -> UsageMetrics {
        usageResponse.toUsageMetrics()
    }
}

// MARK: - Reset-credit models and public CLI facade

nonisolated enum CodexResetCreditEligibility {
    /// `hasResolvedAccount` guards the multi-account case: a snapshot whose
    /// `accountID` no longer matches a stored Codex profile has no `CODEX_HOME`
    /// to redeem against, so the control is hidden rather than offered with a
    /// handler that would silently no-op.
    static func isEligible(
        isBlocked: Bool,
        availableCredits: Int?,
        isAuthenticated: Bool,
        hasResolvedAccount: Bool
    ) -> Bool {
        isBlocked && (availableCredits ?? 0) > 0 && isAuthenticated && hasResolvedAccount
    }
}

/// Confirmation copy for the irreversible redemption, kept next to the service
/// so the UI dialog and the CLI's `--yes` gate describe the same spend. Both
/// strings name the account because a Codex profile is selected per
/// `CODEX_HOME` and the popover can show several cards at once.
nonisolated enum CodexResetCreditConfirmation {
    static func title(accountName: String) -> String {
        "Use a reset credit for \(accountName)?"
    }

    static func message(accountName: String, availableCredits: Int?) -> String {
        let remaining = max(availableCredits ?? 0, 0)
        let spend: String
        switch remaining {
        case 0:
            // Unknown or stale count: never render a remainder we cannot trust.
            spend = "This spends one reset credit on \(accountName)"
        case 1:
            spend = "This spends your last reset credit on \(accountName)"
        default:
            spend = "This spends 1 of \(remaining) reset credits on \(accountName)"
        }
        return "\(spend) and resets its blocked usage window. This cannot be undone."
    }
}

public struct CodexResetCreditConsumption {
    public let windowsReset: Int
    public let refreshedMetrics: UsageMetrics?
    public let usageRefreshErrorDescription: String?
}

public enum CodexResetCreditError: LocalizedError, Sendable {
    case noAvailableCredit
    case nothingToReset
    case alreadyRedeemed
    case unexpectedResponse

    public var errorDescription: String? {
        switch self {
        case .noAvailableCredit:
            return "No Codex reset credit is available. Refresh usage and try again."
        case .nothingToReset:
            return "Codex no longer has a blocked usage window, so no reset credit was used."
        case .alreadyRedeemed:
            return "That Codex reset credit was already used. Refresh usage before trying again."
        case .unexpectedResponse:
            return "Codex returned an unexpected reset-credit response."
        }
    }
}

/// Public seam used by the bundled `meterbar reset-credit` command without
/// exposing the app's internal account-store model to the CLI target.
public enum CodexResetCreditAPI {
    public static func consume(codexHome: String? = nil) async throws -> CodexResetCreditConsumption {
        let trimmedHome = codexHome?.trimmingCharacters(in: .whitespacesAndNewlines)
        let account: CodexAccount
        if let trimmedHome, !trimmedHome.isEmpty {
            account = CodexAccount(
                id: UUID(),
                name: "CLI reset-credit account",
                homeDirectory: (trimmedHome as NSString).standardizingPath
            )
        } else {
            account = .defaultAccount
        }
        return try await CodexCliLocalService.shared.consumeResetCredit(account: account)
    }
}

nonisolated private struct ResetCreditsResponse: Decodable {
    let credits: [ResetCredit]
}

nonisolated private struct ResetCredit: Decodable {
    let id: String
    let resetType: String
    let status: String

    enum CodingKeys: String, CodingKey {
        case id
        case resetType = "reset_type"
        case status
    }

    var isAvailableCodexReset: Bool {
        status == "available" && resetType == "codex_rate_limits"
    }
}

nonisolated private struct ConsumeResetCreditRequest: Encodable {
    let creditID: String
    let redeemRequestID: String

    enum CodingKeys: String, CodingKey {
        case creditID = "credit_id"
        case redeemRequestID = "redeem_request_id"
    }
}

nonisolated private struct ConsumeResetCreditResponse: Decodable {
    enum Code: String, Decodable {
        case reset
        case nothingToReset = "nothing_to_reset"
        case noCredit = "no_credit"
        case alreadyRedeemed = "already_redeemed"
    }

    let code: Code
    let windowsReset: Int

    enum CodingKeys: String, CodingKey {
        case code
        case windowsReset = "windows_reset"
    }
}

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

/// Optional per-account spending cap returned by the Codex usage API.
///
/// `individual_limit` is either a scalar dollar cap or a nested workspace
/// allowance. The scalar stays on `individualLimit` for the extra-usage
/// tooltip. The object stays on `creditAllowance` and is never copied into
/// the dollar cap.
nonisolated struct SpendControl: Codable {
    let reached: Bool
    let individualLimit: Double?
    let creditAllowance: CreditAllowance?

    enum CodingKeys: String, CodingKey {
        case reached
        case individualLimit = "individual_limit"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        reached = (try? container.decode(Bool.self, forKey: .reached)) ?? false

        if let doubleLimit = try? container.decode(Double.self, forKey: .individualLimit) {
            individualLimit = doubleLimit
            creditAllowance = nil
        } else if let stringLimit = try? container.decode(String.self, forKey: .individualLimit) {
            individualLimit = Double(stringLimit)
            creditAllowance = nil
        } else if let allowance = try? container.decode(CreditAllowance.self, forKey: .individualLimit) {
            individualLimit = nil
            creditAllowance = allowance
        } else {
            individualLimit = nil
            creditAllowance = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(reached, forKey: .reached)
        try container.encodeIfPresent(individualLimit, forKey: .individualLimit)
    }
}

/// Nested `spend_control.individual_limit` from a workspace spend pool.
/// A malformed object fails this decode alone; `SpendControl` then drops it.
nonisolated struct CreditAllowance: Codable, Equatable {
    let limit: Double
    let used: Double
    let resetAt: Date?

    enum CodingKeys: String, CodingKey {
        case limit
        case used
        case remaining
        case usedPercent = "used_percent"
        case resetAt = "reset_at"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let limit = Self.flexibleDouble(container, .limit), limit > 0, limit.isFinite else {
            throw DecodingError.dataCorruptedError(
                forKey: .limit,
                in: container,
                debugDescription: "Credit allowance needs a finite limit."
            )
        }
        let remaining = Self.flexibleDouble(container, .remaining)
        let reportedUsed = Self.flexibleDouble(container, .used)
        let usedPercent = Self.flexibleDouble(container, .usedPercent)
        let used: Double
        if let reportedUsed, reportedUsed.isFinite {
            used = min(limit, max(0, reportedUsed))
        } else if let remaining, remaining.isFinite {
            used = min(limit, max(0, limit - remaining))
        } else if let usedPercent, usedPercent.isFinite {
            used = min(limit, max(0, usedPercent * limit / 100))
        } else {
            throw DecodingError.dataCorruptedError(
                forKey: .used,
                in: container,
                debugDescription: "Credit allowance needs used, remaining, or used_percent."
            )
        }
        if let resetAt = Self.flexibleDouble(container, .resetAt), resetAt.isFinite {
            self.resetAt = Date(timeIntervalSince1970: resetAt)
        } else {
            self.resetAt = nil
        }
        self.limit = limit
        self.used = used
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(limit, forKey: .limit)
        try container.encode(used, forKey: .used)
        if let resetAt {
            try container.encode(resetAt.timeIntervalSince1970, forKey: .resetAt)
        }
    }

    private static func flexibleDouble<Key: CodingKey>(
        _ container: KeyedDecodingContainer<Key>,
        _ key: Key
    ) -> Double? {
        if let value = try? container.decode(Double.self, forKey: key), value.isFinite {
            return value
        }
        if let text = try? container.decode(String.self, forKey: key) {
            return Double(text)
        }
        return nil
    }
}

/// The Codex usage API's `additional_rate_limits`, decoded pool by pool.
///
/// The array is undocumented and MeterBar reads exactly one entry out of it. A
/// renamed key on a pool it ignores — the deprecated Codex Spark today — would
/// otherwise fail the whole usage decode and blank the Codex card, which is
/// strictly worse than the behaviour before the field was read at all. An
/// unreadable pool costs its own entry and nothing else.
nonisolated struct CodexAdditionalRateLimits: Codable {
    let pools: [CodexAdditionalRateLimit]

    init(pools: [CodexAdditionalRateLimit]) {
        self.pools = pools
    }

    /// Never throws. A value that is not an array at all — the shape change
    /// this guard exists for — decodes as no pools.
    init(from decoder: Decoder) throws {
        let elements = try? [LossyDecoded<CodexAdditionalRateLimit>](from: decoder)
        pools = elements?.compactMap(\.value) ?? []
    }

    func encode(to encoder: Encoder) throws {
        try pools.encode(to: encoder)
    }
}

/// One array element that decodes to `nil` instead of failing its whole array.
///
/// The initializer itself never throws, so the unkeyed container always
/// advances — the reason this wraps each element rather than catching a throw
/// mid-array, where a failed `decode` leaves the index where it was.
nonisolated private struct LossyDecoded<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}

/// One separately metered pool from the Codex usage API's `additional_rate_limits`.
///
/// Every field is optional and decoded with `try?`: the entries change as
/// OpenAI ships models, and a retyped key MeterBar does not read must not cost
/// the pool it appears on. Same "give up, don't guess" shape as
/// `Credits.decodeBool`.
nonisolated struct CodexAdditionalRateLimit: Codable {
    /// OpenAI's internal name for the pool, e.g. `gpt-reserve`.
    let limitName: String?
    /// What the pool meters. `base_model_inference` is the reserve that serves
    /// requests once a plan's own quota is spent — the stable identity, unlike
    /// `limitName` or array position.
    let meteredFeature: String?
    let rateLimit: RateLimit?
    /// The model served from this pool, e.g. `gpt-5.6-luna`. Names the reserve
    /// so a model rename follows the provider instead of shipping stale copy.
    let normalModelSlug: String?

    enum CodingKeys: String, CodingKey {
        case limitName = "limit_name"
        case meteredFeature = "metered_feature"
        case rateLimit = "rate_limit"
        case normalModelSlug = "normal_model_slug"
    }

    init(
        limitName: String?,
        meteredFeature: String?,
        rateLimit: RateLimit?,
        normalModelSlug: String?
    ) {
        self.limitName = limitName
        self.meteredFeature = meteredFeature
        self.rateLimit = rateLimit
        self.normalModelSlug = normalModelSlug
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        limitName = try? container.decodeIfPresent(String.self, forKey: .limitName)
        meteredFeature = try? container.decodeIfPresent(String.self, forKey: .meteredFeature)
        rateLimit = try? container.decodeIfPresent(RateLimit.self, forKey: .rateLimit)
        normalModelSlug = try? container.decodeIfPresent(String.self, forKey: .normalModelSlug)
    }

    /// Metered feature of the pool that serves requests after a plan's quota is
    /// exhausted.
    static let reserveMeteredFeature = "base_model_inference"

    var isReserve: Bool {
        meteredFeature == Self.reserveMeteredFeature
    }
}

/// The upsell banner OpenAI attaches once a plan's quota is spent.
///
/// MeterBar reads only the discriminator. The banner's own copy is marketing
/// ("Add credits to continue…") and its `reset_at` repeats the plan window's,
/// which the weekly row already shows.
nonisolated struct CodexRateLimitUpsell: Codable {
    let bannerType: String?

    enum CodingKeys: String, CodingKey {
        case bannerType = "banner_type"
    }

    init(bannerType: String?) {
        self.bannerType = bannerType
    }

    /// A retyped discriminator costs the gate its leading signal, not the whole
    /// usage decode — `limit_reached` still answers the same question. That
    /// holds for the banner arriving as something other than an object at all,
    /// not just for a retyped `banner_type`: this is a marketing surface, so
    /// the keyed container is itself only one shape it may show up as.
    init(from decoder: Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        bannerType = try? container?.decodeIfPresent(String.self, forKey: .bannerType)
    }

    /// Banner shown while requests are being served from the Luna reserve.
    static let lunaReserveBannerType = "luna_reserve"
}

/// Banked rate-limit resets the account can trigger on demand, from the Codex usage API.
nonisolated struct RateLimitResetCredits: Codable {
    /// Total resets currently banked, regardless of which limit type they
    /// apply to. `nil` if absent, null, or undecodable — never `0`, matching
    /// the "give up, don't guess" shape `Credits.decodeBool` established for
    /// this file after #536/#553.
    let availableCount: Int?

    /// Of those banked resets, how many apply to the limit type the account
    /// actually reached. Added by OpenAI alongside `availableCount` (#580):
    /// `consumeResetCredit` filters to `status == "available" && reset_type
    /// == "codex_rate_limits"` before POSTing, so this — not the raw total —
    /// is what predicts whether a redemption will succeed. `nil` if absent,
    /// null, or undecodable.
    let applicableAvailableCount: Int?

    enum CodingKeys: String, CodingKey {
        case availableCount = "available_count"
        case applicableAvailableCount = "applicable_available_count"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        availableCount = Self.decodeCount(container, forKey: .availableCount)
        applicableAvailableCount = Self.decodeCount(container, forKey: .applicableAvailableCount)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(availableCount, forKey: .availableCount)
        try container.encodeIfPresent(applicableAvailableCount, forKey: .applicableAvailableCount)
    }

    /// The count eligibility and the displayed badge should use.
    ///
    /// - When a limit is currently reached (`isLimitReached == true`), prefers
    ///   `applicable_available_count` — the number that predicts whether
    ///   redemption will actually clear that limit (#580) — falling back to
    ///   `available_count` on older payloads that omit the newer field.
    /// - When unblocked (`isLimitReached == false`), OpenAI reports
    ///   `applicable_available_count: 0` even while resets are banked (verified
    ///   live 2026-12-17), so `available_count` leads.
    /// - If neither field decodes, resolves to `nil` (never `0`).
    func resolvedAvailableCount(isLimitReached: Bool) -> Int? {
        if isLimitReached {
            return applicableAvailableCount ?? availableCount
        }
        return availableCount ?? applicableAvailableCount
    }

    var resolvedAvailableCount: Int? {
        resolvedAvailableCount(isLimitReached: false)
    }

    private static func decodeCount(
        _ container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) -> Int? {
        if let value = try? container.decode(Int.self, forKey: key) {
            return value
        }
        if let value = try? container.decode(String.self, forKey: key) {
            return Int(value)
        }
        return nil
    }
}

nonisolated struct RateLimit: Codable {
    let allowed: Bool
    let limitReached: Bool
    let primaryWindow: LimitWindow
    let secondaryWindow: LimitWindow?

    enum CodingKeys: String, CodingKey {
        case allowed
        case limitReached = "limit_reached"
        case primaryWindow = "primary_window"
        case secondaryWindow = "secondary_window"
    }
}

typealias CodeReviewRateLimit = RateLimit

nonisolated struct LimitWindow: Codable {
    private static let longWindowThresholdSeconds = 24 * 60 * 60

    let usedPercent: Double
    let limitWindowSeconds: Int
    let resetAfterSeconds: Int
    let resetAt: Int64

    var isSessionWindow: Bool {
        limitWindowSeconds < Self.longWindowThresholdSeconds
    }

    var isWeeklyWindow: Bool {
        !isSessionWindow
    }

    var usageLimit: UsageLimit {
        UsageLimit(
            used: usedPercent,
            total: 100.0,
            resetTime: Date(timeIntervalSince1970: Double(resetAt)),
            windowSeconds: TimeInterval(limitWindowSeconds)
        )
    }

    /// The same window, carrying the cadence and name an extra pool needs.
    ///
    /// Separate from `usageLimit` so the plan's own session and weekly slots
    /// keep the shape they have always cached: those two are identified by the
    /// slot they occupy, and back-filling `periodKind` on them would change
    /// what `cliWindowKind` and the quota-guard filters report for windows this
    /// change is not about.
    func usageLimit(periodKind: UsageLimit.PeriodKind, label: String?) -> UsageLimit {
        UsageLimit(
            used: usedPercent,
            total: 100.0,
            resetTime: Date(timeIntervalSince1970: Double(resetAt)),
            windowSeconds: TimeInterval(limitWindowSeconds),
            periodKind: periodKind,
            label: label
        )
    }

    enum CodingKeys: String, CodingKey {
        case usedPercent = "used_percent"
        case limitWindowSeconds = "limit_window_seconds"
        case resetAfterSeconds = "reset_after_seconds"
        case resetAt = "reset_at"
    }
}

nonisolated struct Credits: Codable {
    /// `nil` when the key is absent from the payload *or* its value cannot be
    /// decoded as `Bool` (renamed field, retyped to a string/number). Neither
    /// case is evidence of `false` — collapsing them to `false` is exactly what
    /// made a decode failure read as "Extra usage: Off" (issue #536). Only an
    /// explicitly decoded `true`/`false` may answer these three questions.
    let hasCredits: Bool?
    let unlimited: Bool?
    let overageLimitReached: Bool?
    let balance: Double?
    let approxLocalMessages: Int?
    let approxCloudMessages: Int?

    enum CodingKeys: String, CodingKey {
        case hasCredits = "has_credits"
        case unlimited
        case overageLimitReached = "overage_limit_reached"
        case balance
        case approxLocalMessages = "approx_local_messages"
        case approxCloudMessages = "approx_cloud_messages"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        hasCredits = Self.decodeBool(container, forKey: .hasCredits)
        unlimited = Self.decodeBool(container, forKey: .unlimited)
        overageLimitReached = Self.decodeBool(container, forKey: .overageLimitReached)

        if let doubleBalance = try? container.decode(Double.self, forKey: .balance) {
            balance = doubleBalance
        } else if let stringBalance = try? container.decode(String.self, forKey: .balance) {
            balance = Double(stringBalance)
        } else {
            balance = nil
        }

        approxLocalMessages = Self.decodeMessageEstimate(container, forKey: .approxLocalMessages)
        approxCloudMessages = Self.decodeMessageEstimate(container, forKey: .approxCloudMessages)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(hasCredits, forKey: .hasCredits)
        try container.encodeIfPresent(unlimited, forKey: .unlimited)
        try container.encodeIfPresent(overageLimitReached, forKey: .overageLimitReached)
        try container.encodeIfPresent(balance, forKey: .balance)
        try container.encodeIfPresent(approxLocalMessages, forKey: .approxLocalMessages)
        try container.encodeIfPresent(approxCloudMessages, forKey: .approxCloudMessages)
    }

    /// Decodes a boolean flag, returning `nil` — never `false` — when the key
    /// is absent or its value isn't a `Bool`. Mirrors `decodeMessageEstimate`'s
    /// "give up, don't guess" shape below.
    private static func decodeBool(
        _ container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) -> Bool? {
        try? container.decodeIfPresent(Bool.self, forKey: key)
    }

    private static func decodeMessageEstimate(
        _ container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) -> Int? {
        if let value = try? container.decode(Int.self, forKey: key) {
            return value
        }
        if let values = try? container.decode([Int].self, forKey: key) {
            return values.last ?? values.first
        }
        return nil
    }
}

// MARK: - Auth File Models

/// Structure of `CODEX_HOME/auth.json`.
nonisolated struct CodexAuthFile: Codable {
    let openaiApiKey: String?
    let tokens: CodexTokens?
    let lastRefresh: String?

    enum CodingKeys: String, CodingKey {
        case openaiApiKey = "OPENAI_API_KEY"
        case tokens
        case lastRefresh = "last_refresh"
    }
}

nonisolated struct CodexTokens: Codable {
    let idToken: String?
    let accessToken: String?
    let refreshToken: String?
    let accountId: String?

    enum CodingKeys: String, CodingKey {
        case idToken = "id_token"
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case accountId = "account_id"
    }
}
