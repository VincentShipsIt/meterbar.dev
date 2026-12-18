import Combine
import Foundation
import MeterBarShared

// MARK: - CodexResetCreditConsumptionStore

/// Tracks Codex and Grok reset credits that were spent but are not yet reflected in any
/// snapshot, keyed by credential profile.
///
/// `consumeResetCredit` can succeed and still fail to refetch usage, in which
/// case the card is left quoting the pre-spend credit count. Offering the action
/// against that count invites a second, real redemption, so the spend has to be
/// remembered somewhere until fresher numbers arrive.
///
/// It used to be remembered in the card's own `@State`, which was not durable
/// enough: the dashboard deals cards into columns by array position, so any
/// change to the snapshot list — another account finishing a poll, a provider
/// gaining or losing metrics — could move a card, tear down its state, and
/// re-offer the credit it had just spent. Keying the record by profile puts
/// it out of reach of view churn.
///
/// The record is deliberately not a permanent latch. Each spend is stamped with
/// the moment it completed, and any snapshot whose metrics were fetched after
/// that instant supersedes it: those numbers already account for the spend, so
/// the eligibility rule can be trusted again and an account with a second banked
/// credit gets its button back. Superseded records are left in place rather than
/// pruned — reads happen from `body`, which must not mutate — with one
/// entry per profile used in this session. Nothing is persisted; a relaunch refetches
/// usage before any card can offer the action.
@MainActor
final class CodexResetCreditConsumptionStore: ObservableObject {
    // MARK: Internal

    static let shared = CodexResetCreditConsumptionStore()

    /// A request outlives its presenting card. A poll during the request
    /// cannot release this guard, even if it supplies a newer snapshot.
    @Published private(set) var inFlight: Set<Profile> = []

    func begin(profile: Profile, snapshotUpdatedAt: Date?) -> Bool {
        guard !hasPendingConsumption(profile: profile, snapshotUpdatedAt: snapshotUpdatedAt) else {
            return false
        }
        return inFlight.insert(profile).inserted
    }

    struct Notice: Equatable {
        let title: String
        let message: String?
    }

    struct Profile: Hashable {
        let service: ServiceType
        let id: UUID
        let revision: CredentialRevision?

        init(service: ServiceType, id: UUID, revision: CredentialRevision? = nil) {
            self.service = service
            self.id = id
            self.revision = revision
        }

        static func resolve(
            service: ServiceType, id: UUID?, codex: CodexAccountStore, grok: GrokAccountStore
        ) -> Self? {
            guard let id else { return nil }
            switch service {
            case .codexCli where codex.accounts.contains(where: { $0.id == id }):
                return Self(service: service, id: id, revision: codex.credentialRevisions[id])
            case .xai where grok.accounts.contains(where: { $0.id == id }):
                return Self(service: service, id: id, revision: grok.credentialRevisions[id])
            default:
                return nil
            }
        }
    }

    /// Outcomes survive card dismissal, independently of request eligibility.
    @Published private(set) var notices: [Profile: Notice] = [:]

    func finish(profile: Profile, notice: Notice? = nil) {
        inFlight.remove(profile)
        notices[profile] = notice
    }

    func dismissNotice(profile: Profile) {
        notices.removeValue(forKey: profile)
    }

    /// Completion instant of the last unconfirmed redemption per account.
    @Published private(set) var consumedAt: [Profile: Date] = [:]

    /// Records a redemption whose result is not yet visible in any snapshot.
    func markConsumed(profile: Profile, at date: Date = Date()) {
        consumedAt[profile] = date
    }

    /// Drops the record because authoritative post-spend numbers arrived — the
    /// count on screen is now the real remaining balance.
    func clear(profile: Profile) {
        consumedAt.removeValue(forKey: profile)
    }

    /// Whether `snapshotUpdatedAt` may still be quoting a credit this account
    /// has already spent. A pure read: it is called from view bodies.
    ///
    /// An undated snapshot has no cached metrics at all, so it can never be the
    /// newer evidence that clears a record.
    func hasPendingConsumption(profile: Profile?, snapshotUpdatedAt: Date?) -> Bool {
        guard let profile else { return false }
        // A failed refresh can retain the account's old metrics across any
        // number of directory edits, including a return to the same directory.
        let cutoff = [profile.revision?.changedAt, consumedAt[profile]].compactMap { $0 }.max()
        guard let cutoff else { return false }
        guard let snapshotUpdatedAt else { return true }
        return snapshotUpdatedAt <= cutoff
    }

    func clearAll() {
        consumedAt.removeAll()
        notices.removeAll()
    }
}
