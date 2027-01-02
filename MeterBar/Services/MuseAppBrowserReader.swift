import AppKit
import Foundation
import SweetCookieKit

/// One browser profile that may hold a muse.ai sign-in.
nonisolated struct MuseAppBrowserSource: Sendable, Equatable {
    /// Browser, profile and store. Not secret; kept so an expired session can be
    /// read again from the same place.
    let id: String
    let browserName: String
    /// macOS refuses to list the browser's profile folder.
    var isBlocked = false
}

/// Reads the muse.ai sign-in a browser already has.
///
/// Injected, so no test opens a real browser profile or the Keychain.
nonisolated struct MuseAppBrowserReader: Sendable {
    struct AccessDenied: Error {}

    /// Every candidate, default browser first.
    var sources: @Sendable () -> [MuseAppBrowserSource]
    /// The `Cookie` header for muse.ai, or nil when this profile has none.
    /// Throws `AccessDenied` when the Keychain refuses the browser's key. Only
    /// `interactive` may put a Keychain prompt on screen.
    var cookie: @Sendable (_ sourceID: String, _ interactive: Bool) throws -> String?

    static let live = MuseAppBrowserReader(
        sources: { MuseAppBrowserLiveReader.sources() },
        cookie: { try MuseAppBrowserLiveReader.cookie(sourceID: $0, interactive: $1) }
    )
}

/// The live reader, on SweetCookieKit. It asks for `muse.ai` cookies only, and
/// the library filters by host before it requests the browser's Keychain key.
///
/// Safari is left out: its cookies need Full Disk Access, which is far more than
/// one sign-in is worth. Pasting the header still covers it.
nonisolated enum MuseAppBrowserLiveReader {
    private static let host = "muse.ai"

    static func sources() -> [MuseAppBrowserSource] {
        // The CLI has nobody to answer a permission prompt, and a grant made
        // from a terminal would not reach the app.
        guard KeychainPromptPermission.process.isGranted else { return [] }
        var blockedFolders = Set<String>()
        return browsers().flatMap { browser -> [MuseAppBrowserSource] in
            if let folder = profileFolder(of: browser), isBlocked(folder) {
                // Several Firefox editions share one folder.
                guard blockedFolders.insert(folder.path).inserted else { return [] }
                return [
                    MuseAppBrowserSource(
                        id: browser.rawValue,
                        browserName: browser.displayName,
                        isBlocked: true
                    ),
                ]
            }
            return BrowserCookieClient().stores(for: browser).map {
                MuseAppBrowserSource(id: sourceID($0), browserName: browser.displayName)
            }
        }
    }

    static func cookie(sourceID id: String, interactive: Bool) throws -> String? {
        guard KeychainPromptPermission.process.isGranted,
              let browser = id.split(separator: "|").first.flatMap({ Browser(rawValue: String($0)) }),
              let store = BrowserCookieClient().stores(for: browser).first(where: { sourceID($0) == id }) else {
            return nil
        }
        var result: Result<[BrowserCookieRecord], Error> = .success([])
        // The library's own no-prompt flags do not cover the login-keychain
        // dialog; MeterBar's gate does.
        let status = LegacyKeychainInteractionGate().withUserInteraction(allowed: interactive) {
            result = Result { try records(in: store, interactive: interactive) }
            return errSecSuccess
        }
        guard status == errSecSuccess else { throw MuseAppBrowserReader.AccessDenied() }
        do {
            return header(from: try result.get())
        } catch BrowserCookieError.accessDenied {
            throw MuseAppBrowserReader.AccessDenied()
        }
    }

    /// What the browser itself would send to `https://muse.ai/`.
    static func header(from records: [BrowserCookieRecord]) -> String? {
        let pairs = records
            .filter { $0.path == "/" && isSafe($0.name) && isSafe($0.value) && !$0.name.contains("=") }
            .map { "\($0.name)=\($0.value)" }
        return MuseAppCookie.normalized(pairs.joined(separator: "; "))
    }

    /// A cookie that could break out of its pair is dropped on its own, so one
    /// odd value does not cost the whole sign-in.
    private static func isSafe(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { (0x21...0x7E).contains($0.value) && $0 != ";" }
    }

    private static func records(
        in store: BrowserCookieStore,
        interactive: Bool
    ) throws -> [BrowserCookieRecord] {
        let query = BrowserCookieQuery(domains: [host], domainMatch: .exact)
        guard !interactive else { return try BrowserCookieClient().records(matching: query, in: store) }
        return try BrowserCookieKeychainAccessGate.withUserInteractionDisallowed {
            try BrowserCookieClient().records(matching: query, in: store)
        }
    }

    private static func sourceID(_ store: BrowserCookieStore) -> String {
        [store.browser.rawValue, store.profile.name, store.kind.rawValue].joined(separator: "|")
    }

    private static func browsers() -> [Browser] {
        let supported = Browser.defaultImportOrder.filter { $0 != .safari }
        let defaultApp = URL(string: MuseAppService.origin)
            .flatMap { NSWorkspace.shared.urlForApplication(toOpen: $0) }?
            .deletingPathExtension().lastPathComponent
        return supported.filter { $0.appBundleName == defaultApp }
            + supported.filter { $0.appBundleName != defaultApp }
    }

    private static func profileFolder(of browser: Browser) -> URL? {
        guard let path = browser.chromiumProfileRelativePath ?? browser.geckoProfilesFolder else { return nil }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support")
            .appendingPathComponent(path)
    }

    /// macOS 27 refuses other apps a browser's profile folder until the browser
    /// is allowed in Files & Folders. Without this check that looks the same as
    /// "no profiles".
    static func isBlocked(_ folder: URL) -> Bool {
        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            return false
        } catch {
            return (error as? CocoaError)?.code == .fileReadNoPermission
        }
    }
}
