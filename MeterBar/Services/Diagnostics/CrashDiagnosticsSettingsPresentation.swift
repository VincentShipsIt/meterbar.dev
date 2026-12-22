import Foundation

/// What the Diagnostics settings pane shows for a given state, kept out of the
/// view so it can be tested without a window.
struct CrashDiagnosticsSettingsPresentation: Equatable {
    /// Payloads that can go into a report.
    var payloadCount: Int
    /// Files on disk, including any that are unreadable or too large to report.
    var storedFileCount: Int

    var canCopy: Bool { payloadCount > 0 }
    var canClear: Bool { storedFileCount > 0 }

    var countLine: String {
        guard payloadCount > 0 else {
            return String(
                localized: "settings.diagnostics.empty",
                defaultValue: """
                No diagnostics collected yet. macOS delivers them after a crash or hang, usually at the next launch.
                """
            )
        }
        return String(
            localized: "settings.diagnostics.count",
            defaultValue: "\(payloadCount) diagnostic reports stored on this Mac"
        )
    }

    static func feedback(for outcome: CrashDiagnosticsController.CopyOutcome?) -> String? {
        switch outcome {
        case .none:
            nil
        case .copied:
            String(localized: "settings.diagnostics.copied", defaultValue: "Copied. Review it before posting.")
        case .nothingToCopy:
            String(localized: "settings.diagnostics.nothing", defaultValue: "Nothing to copy yet.")
        case .pasteboardRefused:
            String(
                localized: "settings.diagnostics.copyFailed",
                defaultValue: "Could not copy to the clipboard. Try again."
            )
        }
    }
}
