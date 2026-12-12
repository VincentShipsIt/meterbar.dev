import MeterBarShared
import SwiftUI

/// Status word on a provider card header or overview row.
///
/// Every state uses the same uppercase `MeterBarChip` treatment. Keeping the
/// surface stable prevents a provider card from changing its visual grammar
/// when it crosses a quota threshold; only the label and semantic tint change.
struct ProviderCardStatusLabel: View {
    let text: String
    let color: Color
    /// Why a notice is up (for example the reason a refresh failed), shown on
    /// hover so "Stale" is not a dead end.
    let help: String?

    init(snapshot: ProviderSnapshot) {
        text = ProviderCardPresentation.statusText(for: snapshot)
        color = ProviderCardPresentation.statusColor(for: snapshot)
        help = snapshot.authNotice?.detail
    }

    init(band: QuotaBand) {
        text = band.shortLabel
        color = band.color
        help = nil
    }

    var body: some View {
        MeterBarChip(text, tint: color, style: .flat)
            .help(help ?? "")
    }
}
