import MeterBarShared
import SwiftUI

/// The Muse app's Providers-settings panel: the muse.ai session cookie
/// (Keychain) and what the last refresh read.
struct MuseAppSettingsSection: View {
    let onChange: () -> Void

    var body: some View {
        SingleKeyProviderSettingsSection(
            service: .museApp,
            logoKind: .museApp,
            accent: MeterBarTheme.museAppAccent,
            notice: String(
                localized: "settings.muse_app.notice",
                defaultValue: """
                Reads the weekly limit of your Muse plan, the one the Muse app and muse.ai share. Muse \
                Code is a separate plan with its own provider. Meta has no usage API for Muse, so sign \
                in at muse.ai in your browser, copy the Cookie header from any request there, and paste \
                it below. MeterBar keeps it in macOS Keychain and sends it to muse.ai only. Paste a \
                fresh one when the session expires. This can stop working when Meta changes the site.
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
            lastError: service.lastError,
            unauthenticatedDetail: String(
                localized: "settings.muse_app.unauthenticated",
                defaultValue: """
                The muse.ai session is missing or has expired. Sign in at muse.ai and paste a fresh \
                Cookie header.
                """
            ),
            onSaveKey: { value in
                let saved = service.saveCookie(value)
                if saved { onChange() }
                return saved
            },
            onRemoveKey: {
                service.removeCookie()
                onChange()
            },
            extra: {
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

    @ObservedObject private var service = MuseAppService.shared
}
