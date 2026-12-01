import Combine
import MeterBarShared
import SwiftUI

/// Antigravity's Providers panel. There is no credential field: the `agy` CLI
/// owns the sign-in, and MeterBar only runs `agy -p /usage` to read quota.
struct AntigravitySettingsSection: View {
    let onChange: () -> Void

    var body: some View {
        SettingsPanelSection(
            title: ServiceType.antigravity.displayName,
            logoKind: .antigravity,
            color: MeterBarTheme.antigravityAccent
        ) {
            SettingsNotice(
                text: String(
                    localized: "settings.antigravity.notice",
                    defaultValue: """
                    MeterBar runs the Antigravity CLI's own usage command (agy -p /usage) and reads the \
                    5-hour and weekly quota it prints. It needs agy 1.1.11 or later, and agy keeps its \
                    own sign-in: MeterBar never reads an Antigravity credential or calls a Google \
                    endpoint. Refreshes run at most every two minutes.
                    """
                ),
                color: .secondary
            )

            SettingsRowView(
                title: String(localized: "settings.antigravity.connection", defaultValue: "Antigravity CLI")
            ) {
                StatusPill(title: connectionTitle, isConnected: probe == .installed)
            }

            if let statusNote = service.statusNote {
                SettingsRowView(title: String(localized: "settings.antigravity.status", defaultValue: "Status")) {
                    Text(statusNote)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let lastError = service.lastError, service.statusNote == nil {
                EmptyStateCard(
                    systemImage: "exclamationmark.triangle.fill",
                    title: String(localized: "settings.antigravity.error_title", defaultValue: "Could not read quota"),
                    message: lastError.localizedDescription,
                    tone: .warning
                )
            }

            Button(String(localized: "settings.antigravity.refresh", defaultValue: "Refresh now")) {
                probe = AntigravityService.currentProbe()
                onChange()
            }
            .buttonStyle(.bordered)
            .padding(.vertical, MeterBarTheme.Spacing.sm)
        }
        .task { probe = AntigravityService.currentProbe() }
        // Any refresh outcome (including the header refresh action) re-reads the
        // file lookup, so a freshly installed `agy` flips the pill without
        // reopening Settings. The lookup never launches the CLI.
        .onReceive(service.objectWillChange) { _ in
            probe = AntigravityService.currentProbe()
        }
    }

    @ObservedObject private var service = AntigravityService.shared
    @State private var probe: AntigravityCLIProbe?

    private var connectionTitle: String {
        switch probe {
        case .installed:
            return String(localized: "settings.antigravity.installed", defaultValue: "Installed")
        case .notInstalled:
            return String(localized: "settings.antigravity.not_installed", defaultValue: "Not installed")
        case .disabled, nil:
            return String(localized: "settings.antigravity.not_connected", defaultValue: "Not connected")
        }
    }
}
