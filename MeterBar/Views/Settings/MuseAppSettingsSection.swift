import MeterBarShared
import SwiftUI

/// The Muse app's Providers-settings panel: connects the browser's muse.ai
/// sign-in, with the pasted `Cookie` header as the folded-away fallback.
struct MuseAppSettingsSection: View {
    let onChange: () -> Void
    @ObservedObject var service = MuseAppService.shared

    var body: some View {
        SingleKeyProviderSettingsSection(
            service: .museApp,
            logoKind: .museApp,
            accent: MeterBarTheme.museAppAccent,
            notice: String(
                localized: "settings.muse_app.notice",
                defaultValue: """
                Reads the weekly limit of your Muse plan, the one the Muse app and muse.ai share. Muse \
                Code is a separate plan with its own provider. Sign in at muse.ai in your browser, then \
                click Connect Muse. macOS asks for the browser's Keychain key (choose Always Allow), and \
                may ask you to allow the browser in Files & Folders. MeterBar reads only the muse.ai \
                sign-in, keeps it in macOS Keychain and sends it to muse.ai only. This can stop working \
                when Meta changes the site.
                """
            ),
            keyPlaceholder: String(
                localized: "settings.muse_app.key_placeholder",
                defaultValue: "Cookie header from muse.ai"
            ),
            helpURL: URL(string: MuseAppService.origin),
            helpTitle: String(localized: "settings.muse_app.open_site", defaultValue: "Open muse.ai"),
            hasAccess: service.hasAccess,
            hasKey: service.hasCookie,
            // One card at a time: a failed Connect is the newer fact.
            lastError: service.connectProblem == nil ? service.lastError : nil,
            unauthenticatedDetail: String(
                localized: "settings.muse_app.unauthenticated",
                defaultValue: """
                The muse.ai session is missing or has expired. Sign in at muse.ai in your browser, then \
                click Connect Muse.
                """
            ),
            onSaveKey: { value in
                let saved = service.saveCookie(value)
                if saved { onChange() }
                return saved
            },
            onRemoveKey: {
                if service.removeCookie() { onChange() }
            },
            foldedKeyTitle: String(
                localized: "settings.muse_app.paste_title",
                defaultValue: "Paste a cookie instead"
            ),
            extra: {
                SettingsRowView(
                    title: String(localized: "settings.muse_app.sign_in", defaultValue: "Browser sign-in")
                ) {
                    connectButton
                }

                if let problem = service.connectProblem {
                    problemCard(problem)
                }

                if let note = service.statusNote ?? service.usageNote {
                    SettingsRowView(
                        title: String(localized: "settings.muse_app.usage", defaultValue: "Weekly limit")
                    ) {
                        Text(note)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                }
            }
        )
    }

    /// Prominent until it works, then a quiet "Reconnect", as for Muse Code.
    @ViewBuilder private var connectButton: some View {
        let button = Button(connectTitle) {
            Task {
                if await service.connect() { onChange() }
            }
        }
        .disabled(service.isConnecting)

        if service.hasAccess {
            button.buttonStyle(.bordered)
        } else {
            button.buttonStyle(.borderedProminent)
        }
    }

    private var connectTitle: String {
        if service.isConnecting {
            return String(localized: "settings.muse_app.connecting", defaultValue: "Connecting…")
        }
        return service.hasAccess
            ? String(localized: "settings.muse_app.reconnect", defaultValue: "Reconnect")
            : String(localized: "settings.muse_app.connect", defaultValue: "Connect Muse")
    }

    @ViewBuilder
    private func problemCard(_ problem: MuseAppConnectProblem) -> some View {
        let title = String(localized: "settings.muse_app.problem_title", defaultValue: "Could not connect")
        if case .browserBlocked = problem {
            EmptyStateCard(
                systemImage: "exclamationmark.triangle.fill",
                title: title,
                message: Self.message(for: problem),
                tone: .warning,
                actionTitle: String(
                    localized: "settings.muse_app.open_privacy",
                    defaultValue: "Open Files & Folders"
                ),
                action: { Self.openPrivacySettings() }
            )
        } else {
            EmptyStateCard(
                systemImage: "exclamationmark.triangle.fill",
                title: title,
                message: Self.message(for: problem),
                tone: .warning
            )
        }
    }

    static func message(for problem: MuseAppConnectProblem) -> String {
        switch problem {
        case .notSignedIn:
            return String(
                localized: "settings.muse_app.problem.not_signed_in",
                defaultValue: """
                No muse.ai sign-in was found in your browsers. Sign in at muse.ai, then click Connect \
                Muse again. Safari is not supported: paste the Cookie header instead.
                """
            )
        case .browserBlocked(let browser):
            return String(
                localized: "settings.muse_app.problem.blocked",
                defaultValue: """
                macOS is blocking MeterBar from reading \(browser). In System Settings → Privacy & \
                Security → Files & Folders, turn on \(browser) under MeterBar, then reopen MeterBar and \
                click Connect Muse again.
                """
            )
        case .keychainDenied(let browser):
            return String(
                localized: "settings.muse_app.problem.keychain",
                defaultValue: """
                MeterBar was not allowed to use the \(browser) key in your Keychain. Click Connect Muse \
                again and choose Always Allow.
                """
            )
        case .notSaved:
            return String(
                localized: "settings.muse_app.problem.not_saved",
                defaultValue: "The sign-in could not be saved in macOS Keychain. Click Connect Muse again."
            )
        }
    }

    private static func openPrivacySettings() {
        let page = "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders"
        if let url = URL(string: page) { NSWorkspace.shared.open(url) }
    }
}
