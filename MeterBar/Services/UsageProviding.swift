import Foundation
import MeterBarShared

/// The single-account provider surface `UsageDataManager` orchestrates (Cursor,
/// Kimi Code).
/// Behind a protocol so the manager's merge / graceful-degradation
/// logic can be tested with stub providers instead of the real network + local
/// credential files. Claude Code has its own account-aware path and is not part
/// of this seam.
protocol SimpleUsageProviding: AnyObject {
    var hasAccess: Bool { get }

    /// Returns once `hasAccess` is meaningful. A provider that checks access
    /// asynchronously at construction waits for that first check here, so the
    /// refresh gates do not read its initial `false` as "signed out".
    func prepareAccess() async

    func fetchUsageMetrics() async throws -> UsageMetrics

    /// The running counter this provider reported on its last successful poll,
    /// or nil if it has not polled successfully or publishes no such counter.
    ///
    /// Required, with no default: a provider that serves a running scalar and
    /// no history will not re-serve a day once it has passed, so the poll is
    /// the only point at which its spend can be captured for a dated series.
    /// One that publishes none returns nil and says why. Read after
    /// `fetchUsageMetrics()` rather than returned from it, because that return
    /// value is serialized into the app-group cache the widget and the CLI
    /// decode.
    var latestUsageObservation: ProviderUsageObservation? { get }

    /// Called after the ledger accepted `observation` and was saved. A provider
    /// whose reading marks an account change must keep marking until then.
    func didPersistUsageObservation(_ observation: ProviderUsageObservation)
}

/// `prepareAccess()` is defaulted because providers whose `hasAccess` is
/// computed on demand have nothing to prepare, and `didPersistUsageObservation`
/// because only a provider that marks series boundaries has state to clear.
/// `latestUsageObservation` is deliberately
/// not, so a new provider has to decide whether it has a counter to record
/// instead of silently opting out of the ledger.
extension SimpleUsageProviding {
    func prepareAccess() async {}
    func didPersistUsageObservation(_ observation: ProviderUsageObservation) {}
}

extension CursorLocalService: SimpleUsageProviding {}

protocol ClaudeCodeUsageProviding: AnyObject {
    var hasAccess: Bool { get }
    /// What the service last observed per account. `hasAccess` above describes
    /// only the default profile, so it cannot say why a secondary account's
    /// refresh failed — without this the manager would fall back to that
    /// account's cache with no way to mark the card as stale or logged out.
    var accountAuthStates: [UUID: ClaudeCodeAuthState] { get }
    func fetchUsageMetrics(account: ClaudeCodeAccount) async throws -> UsageMetrics
    func fetchUsageMetrics(
        account: ClaudeCodeAccount,
        trigger: ClaudeTokenRefreshTrigger
    ) async throws -> UsageMetrics
}

extension ClaudeCodeUsageProviding {
    func fetchUsageMetrics(
        account: ClaudeCodeAccount,
        trigger: ClaudeTokenRefreshTrigger
    ) async throws -> UsageMetrics {
        _ = trigger
        return try await fetchUsageMetrics(account: account)
    }
}

extension ClaudeCodeLocalService: ClaudeCodeUsageProviding {}

protocol CodexUsageProviding: AnyObject {
    /// `nonisolated` so the witness thunk forwards `account` without a main-actor
    /// entry hop — see the lifetime note on `CodexCliLocalService.canAccess`.
    /// The refresh legs call this off the main actor, which is exactly where a
    /// hopping thunk would strand the indirect argument.
    nonisolated func canAccess(account: CodexAccount) async -> Bool
    func fetchUsageMetrics(account: CodexAccount) async throws -> UsageMetrics
}

extension CodexCliLocalService: CodexUsageProviding {}

protocol GrokUsageProviding: AnyObject {
    func canAccess(account: GrokAccount) -> Bool
    func fetchUsageMetrics(account: GrokAccount) async throws -> UsageMetrics
}

extension GrokCLIUsageService: GrokUsageProviding {}

/// Account-aware seam for the OpenRouter API keys. `canAccess` is a sync,
/// prompt-free Keychain attribute probe (never a decrypt), so — unlike Codex's
/// async probe — it can gate the leg directly.
protocol OpenRouterUsageProviding: AnyObject {
    func canAccess(account: OpenRouterAccount) -> Bool
    func fetchUsageMetrics(account: OpenRouterAccount) async throws -> UsageMetrics
    /// Per-key running-spend observations from the most recent polls, keyed by
    /// account id. Read after the fan-out folds to build the ledger entry.
    var latestAccountObservations: [UUID: ProviderUsageObservation] { get }
}

extension OpenRouterService: OpenRouterUsageProviding {}
