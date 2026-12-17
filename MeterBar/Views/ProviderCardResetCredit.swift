import Foundation
import MeterBarShared
import SwiftUI

/// Maps a Codex or Grok redemption result to a nonblocking notice.
///
/// The distinction this encodes is easy to get wrong inline: a failed *refresh*
/// after a *successful* redemption is not a failure. The credit is gone, so copy
/// that reads like an error invites the user to retry and burn a second one.
enum ProviderCardResetCreditOutcome {
    typealias Alert = CodexResetCreditConsumptionStore.Notice

    static let failureTitle = "Couldn't use reset credit"
    static let partialSuccessTitle = "Reset credit used"

    /// The redemption itself threw — nothing was spent.
    static func alert(for error: Error) -> Alert {
        Alert(title: failureTitle, message: error.localizedDescription)
    }

    /// Only accepted post-spend metrics can make the credit count authoritative.
    @MainActor
    static func recordRedemption(
        accountID: UUID,
        accepted: Bool,
        refreshError: String?,
        store: CodexResetCreditConsumptionStore
    ) -> Alert? {
        if accepted {
            store.clear(accountID: accountID)
            return nil
        }
        store.markConsumed(accountID: accountID)
        let refreshError = refreshError ?? "no valid usage data was received"
        let message = "The credit was used, but usage could not refresh (\(refreshError)). "
            + "Do not retry; refresh later."
        return Alert(title: partialSuccessTitle, message: message)
    }
}

/// Show feedback on the owning surface even if the selected card has gone away.
struct ResetCreditNotices: View {
    let snapshots: [ProviderSnapshot]
    @ObservedObject private var store = CodexResetCreditConsumptionStore.shared

    @ObservedObject private var codexAccounts = CodexAccountStore.shared
    @ObservedObject private var grokAccounts = GrokAccountStore.shared

    private func profile(for snapshot: ProviderSnapshot) -> CodexResetCreditConsumptionStore.Profile? {
        guard let id = snapshot.accountID else { return nil }
        switch snapshot.service {
        case .codexCli:
            return codexAccounts.accounts.first { $0.id == id }.map { .init($0) }
        case .xai:
            return grokAccounts.accounts.first { $0.id == id }.map { .init($0) }
        default:
            return nil
        }
    }

    var body: some View {
        ForEach(snapshots) { snapshot in
            if let profile = profile(for: snapshot), let notice = store.notice(for: profile) {
                DashboardTile(padding: .popover) {
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(snapshot.title) · \(notice.title)")
                                .font(.subheadline.weight(.semibold))
                            if let message = notice.message {
                                Text(message)
                                    .font(.caption)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 0)
                        Button("Dismiss", systemImage: "xmark") {
                            store.dismissNotice(accountID: profile.id)
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }
}
