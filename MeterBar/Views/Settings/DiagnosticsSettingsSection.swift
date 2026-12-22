import SwiftUI

/// Settings > About > Diagnostics: copy a scrubbed crash and hang report to
/// attach to a GitHub issue, or clear what macOS has delivered. Everything
/// stays on this Mac; Copy only fills the pasteboard.
struct DiagnosticsSettingsSection: View {
    // MARK: Internal

    var body: some View {
        SettingsPanelSection(
            title: String(localized: "settings.diagnostics.title", defaultValue: "Diagnostics"),
            systemImage: "stethoscope",
            color: MeterBarTheme.appAccent
        ) {
            SettingsRowView(
                title: String(localized: "settings.diagnostics.title", defaultValue: "Diagnostics"),
                detail: String(
                    localized: "settings.diagnostics.summary",
                    defaultValue: """
                    MeterBar keeps the crash and hang reports macOS gives it, on this Mac only. \
                    Copy a version with names, paths, emails and keys removed to attach to a GitHub issue. \
                    Nothing is sent anywhere.
                    """
                )
            ) {
                VStack(alignment: .trailing, spacing: 6) {
                    HStack {
                        Button(String(localized: "settings.diagnostics.copy", defaultValue: "Copy diagnostics")) {
                            outcome = diagnostics.copyReport()
                        }
                        .disabled(!presentation.canCopy)
                        Button(
                            String(localized: "settings.diagnostics.clear", defaultValue: "Clear"),
                            role: .destructive
                        ) {
                            diagnostics.clear()
                            outcome = nil
                        }
                        .disabled(!presentation.canClear)
                    }
                    .buttonStyle(.bordered)

                    Text(CrashDiagnosticsSettingsPresentation.feedback(for: outcome) ?? presentation.countLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                }
            }
        }
    }

    // MARK: Private

    @StateObject private var diagnostics = CrashDiagnosticsController.shared
    @State private var outcome: CrashDiagnosticsController.CopyOutcome?

    private var presentation: CrashDiagnosticsSettingsPresentation {
        CrashDiagnosticsSettingsPresentation(
            payloadCount: diagnostics.payloadCount,
            storedFileCount: diagnostics.storedFileCount
        )
    }
}
