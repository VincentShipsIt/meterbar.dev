import Combine
import Foundation
import MeterBarShared

/// Injected edges for `MuseAppService`, so no test reads a real session.
struct MuseAppServiceDependencies: Sendable {
    var isEnabled: @Sendable () -> Bool
    var fetch: @Sendable (URLRequest) async throws -> MuseAppService.Response
    var settingsDirectory: URL?
    var now: @Sendable () -> Date

    static let live = MuseAppServiceDependencies(
        isEnabled: {
            ProviderEnablement.isEnabled(.museApp, preferenceKey: StorageKeys.museAppProviderEnabled)
        },
        fetch: MuseAppLiveTransport.send,
        settingsDirectory: SharedMetricsStore.containerURL,
        now: { Date() }
    )
}

/// Production transport. Redirects are refused: `URLSession` copies a
/// hand-written `Cookie` header onto the redirected request, which would send
/// the session to another host.
nonisolated enum MuseAppLiveTransport {
    private static let session: URLSession = {
        let configuration = ServiceSupport.makeUsageSession().configuration
        return URLSession(
            configuration: configuration,
            delegate: PublicProfileRedirectBlocker(),
            delegateQueue: nil
        )
    }()

    static func send(_ request: URLRequest) async throws -> MuseAppService.Response {
        let (data, response) = try await ServiceSupport.data(for: request, session: session)
        guard let http = response as? HTTPURLResponse else {
            throw ServiceError.apiError("Invalid response type")
        }
        return MuseAppService.Response(data: data, statusCode: http.statusCode)
    }
}

/// Reads the weekly usage of a Muse plan (the muse.ai app and website) the way
/// the site's own settings dialog does (`MuseAppParser`). Muse Code is a
/// separate subscription with its own provider.
///
/// Meta publishes no usage API for Muse, and the macOS app keeps its sign-in in
/// a Keychain group only Meta's apps can read. The user therefore pastes the
/// `Cookie` header from a signed-in request. It stays in MeterBar's Keychain and
/// is sent to `https://muse.ai/` only: never to script chunks, never through a
/// redirect. No browser cookie store is opened.
///
/// The action id is not a secret. It is shared with the CLI so a refresh does
/// not search the page again until the site changes.
final class MuseAppService: ObservableObject, SimpleUsageProviding {
    nonisolated static let shared = MuseAppService()
    nonisolated static let keychainKey = "museAppCookie"
    nonisolated static let origin = "https://muse.ai"
    nonisolated static let maximumPageChunks = 192
    nonisolated static let maximumSettingsChunks = 32
    nonisolated static let chunkBatchSize = 8
    nonisolated static let maximumScriptCharacters = 12 * 1_024 * 1_024
    /// A search can download several megabytes, so a failed one is not repeated
    /// on every refresh.
    nonisolated static let failedSearchCooldown: TimeInterval = 30 * 60

    @Published private(set) var lastError: ServiceError?
    @Published private(set) var support: MuseAppAccountSupport?
    /// Provider data, memory only.
    @Published private(set) var planName: String?
    /// "2.8B tokens left", memory only.
    @Published private(set) var usageNote: String?

    struct Response: Sendable {
        let data: Data
        let statusCode: Int
    }

    private let cookieStore: ProviderAPIKeyStore
    private let dependencies: MuseAppServiceDependencies
    private let accessCache = BriefAccessCache()
    private var searchBlockedUntil: Date?
    /// Counts credential changes, so a poll in flight across one can tell that
    /// its result belongs to the previous session.
    private var credentialGeneration = 0

    init(keychain: KeychainManager = .shared, dependencies: MuseAppServiceDependencies = .live) {
        self.cookieStore = ProviderAPIKeyStore(keychainKey: Self.keychainKey, keychain: keychain)
        self.dependencies = dependencies
        self.support = MuseAppSharedSetting.loadSupport(directory: dependencies.settingsDirectory)
    }

    /// Attribute-only Keychain probe: never decrypts, never prompts.
    var hasCookie: Bool { cookieStore.hasKey }

    /// Enabled, with a session muse.ai has not rejected. A rejected one clears
    /// access until it is replaced, so the card asks for a fresh cookie.
    var hasAccess: Bool {
        guard dependencies.isEnabled() else { return false }
        if case .notAuthenticated? = lastError { return false }
        return hasCookie
    }

    /// Main-actor UI probe. Only the Keychain answer is remembered.
    var cachedHasAccess: Bool {
        guard dependencies.isEnabled() else {
            accessCache.invalidate()
            return false
        }
        if case .notAuthenticated? = lastError { return false }
        return accessCache.value { hasCookie }
    }

    /// Explains a plan with no weekly percentage on the empty card.
    var statusNote: String? {
        guard let support, !support.isReadable else { return nil }
        return support.message
    }

    /// muse.ai reports percentages and no running token or dollar counter.
    var latestUsageObservation: ProviderUsageObservation? { nil }

    /// Returns false when nothing in `pasted` can be used as a Cookie header.
    @discardableResult
    func saveCookie(_ pasted: String) -> Bool {
        guard let cookie = MuseAppCookie.normalized(pasted), cookieStore.save(cookie) else { return false }
        credentialChanged()
        return true
    }

    @discardableResult
    func removeCookie() -> Bool {
        let removed = cookieStore.remove()
        credentialChanged()
        return removed
    }

    func fetchUsageMetrics() async throws -> UsageMetrics {
        // A disabled provider reads no credential and records no failure.
        guard dependencies.isEnabled() else { throw ServiceError.notAuthenticated }
        guard let cookie = cookieStore.key(), !cookie.isEmpty else {
            let error = ServiceError.notAuthenticated
            lastError = error
            throw error
        }
        let fetch = dependencies.fetch
        let directory = dependencies.settingsDirectory
        let now = dependencies.now()
        let maySearch = searchBlockedUntil.map { now >= $0 } ?? true
        let generation = credentialGeneration
        let result: Result<MuseAppParser.Reading, Error>
        do {
            result = .success(try await ServiceSupport.detached {
                try await MuseAppClient(cookie: cookie, fetch: fetch, settingsDirectory: directory)
                    .reading(maySearch: maySearch, now: now)
            })
        } catch {
            result = .failure(error)
        }
        // The session changed mid-poll, so this result describes the previous one.
        guard generation == credentialGeneration else { return try await fetchUsageMetrics() }

        switch result {
        case .success(let reading):
            lastError = nil
            searchBlockedUntil = nil
            support = reading.support
            planName = reading.planName
            usageNote = reading.tokensLeft
            MuseAppSharedSetting.saveSupport(reading.support, directory: directory)
            return reading.metrics
        case .failure(let error):
            if error is MuseAppClient.ActionNotFound {
                if maySearch { searchBlockedUntil = now.addingTimeInterval(Self.failedSearchCooldown) }
                lastError = .parsingError(nil)
                throw ServiceError.parsingError(nil)
            }
            let serviceError = ServiceSupport.serviceError(from: error)
            lastError = serviceError
            throw serviceError
        }
    }

    private func credentialChanged() {
        credentialGeneration += 1
        accessCache.invalidate()
        objectWillChange.send()
        lastError = nil
        searchBlockedUntil = nil
        support = nil
        planName = nil
        usageNote = nil
        MuseAppSharedSetting.saveSupport(nil, directory: dependencies.settingsDirectory)
    }
}

/// One poll: ask with the remembered action id, look the id up again when the
/// site no longer accepts it, and ask once more.
nonisolated struct MuseAppClient: Sendable {
    /// The site no longer exposes the action where MeterBar looks for it.
    struct ActionNotFound: Error {}

    let cookie: String
    let fetch: @Sendable (URLRequest) async throws -> MuseAppService.Response
    let settingsDirectory: URL?

    func reading(maySearch: Bool, now: Date) async throws -> MuseAppParser.Reading {
        if let remembered = MuseAppSharedSetting.loadActionID(directory: settingsDirectory) {
            let response = try await fetch(actionRequest(id: remembered))
            if !Self.isStaleAction(response.statusCode) {
                return try await parsed(response, now: now)
            }
        }
        guard maySearch else { throw ActionNotFound() }

        let actionID = try await findActionID()
        let response = try await fetch(actionRequest(id: actionID))
        if Self.isStaleAction(response.statusCode) { throw ActionNotFound() }
        let reading = try await parsed(response, now: now)
        // Kept only after it produced a reading.
        MuseAppSharedSetting.saveActionID(actionID, directory: settingsDirectory)
        return reading
    }

    /// A redeployed site answers an old id with one of these.
    private static func isStaleAction(_ statusCode: Int) -> Bool {
        [400, 404, 409].contains(statusCode)
    }

    private func parsed(_ response: MuseAppService.Response, now: Date) async throws -> MuseAppParser.Reading {
        switch response.statusCode {
        case 200:
            return try MuseAppParser.reading(response.data, now: now)
        case 401:
            throw ServiceError.notAuthenticated
        case 300...399, 403:
            // Also what the site answers to a request it does not like the look
            // of. Only the page itself says whether the session has ended.
            _ = try await signedInPage()
            throw ServiceError.apiError("HTTP \(response.statusCode)")
        default:
            throw ServiceError.apiError("HTTP \(response.statusCode)")
        }
    }

    private func signedInPage() async throws -> String {
        let response = try await fetch(pageRequest())
        switch response.statusCode {
        case 200:
            let page = String(bytes: response.data, encoding: .utf8) ?? ""
            if MuseAppParser.isSignedOut(page: page) { throw ServiceError.notAuthenticated }
            return page
        case 300...399, 401, 403:
            throw ServiceError.notAuthenticated
        default:
            throw ServiceError.apiError("HTTP \(response.statusCode)")
        }
    }

    private func findActionID() async throws -> String {
        let paths = MuseAppParser.chunkPaths(in: try await signedInPage())
            .prefix(MuseAppService.maximumPageChunks)
        var seen = ""
        var settingsPaths: [String] = []
        for batch in Self.batches(of: Array(paths)) {
            let scripts = await scripts(at: batch)
            if let id = scripts.lazy.compactMap(MuseAppParser.actionID(in:)).first { return id }
            guard settingsPaths.isEmpty else { continue }
            seen += scripts.joined(separator: "\n")
            guard seen.utf8.count <= MuseAppService.maximumScriptCharacters else { throw ActionNotFound() }
            settingsPaths = MuseAppParser.settingsChunkPaths(in: seen)
        }
        for batch in Self.batches(of: Array(settingsPaths.prefix(MuseAppService.maximumSettingsChunks))) {
            if let id = await scripts(at: batch).lazy.compactMap(MuseAppParser.actionID(in:)).first { return id }
        }
        throw ActionNotFound()
    }

    private static func batches(of paths: [String]) -> [[String]] {
        stride(from: 0, to: paths.count, by: MuseAppService.chunkBatchSize).map {
            Array(paths[$0..<min($0 + MuseAppService.chunkBatchSize, paths.count)])
        }
    }

    /// Public static files, in the order asked for. One that fails to load is
    /// skipped: the action may be in another.
    private func scripts(at paths: [String]) async -> [String] {
        await withTaskGroup(of: (Int, String).self) { group in
            for (index, path) in paths.enumerated() {
                group.addTask {
                    guard let request = try? Self.request(path: path, accept: "*/*"),
                          let response = try? await fetch(request), response.statusCode == 200 else {
                        return (index, "")
                    }
                    return (index, String(bytes: response.data, encoding: .utf8) ?? "")
                }
            }
            var result = [String](repeating: "", count: paths.count)
            for await (index, script) in group { result[index] = script }
            return result
        }
    }

    // MARK: - Requests

    private func pageRequest() throws -> URLRequest {
        var request = try Self.request(path: "/", accept: "text/html")
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        return request
    }

    private func actionRequest(id: String) throws -> URLRequest {
        var request = try Self.request(path: "/", accept: "text/x-component")
        request.httpMethod = "POST"
        request.httpBody = Data(#"[{"includeAgreement":true}]"#.utf8)
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue(id, forHTTPHeaderField: "Next-Action")
        request.setValue("text/plain;charset=UTF-8", forHTTPHeaderField: "Content-Type")
        // The site refuses server actions that do not look same-origin.
        request.setValue("same-origin", forHTTPHeaderField: "Sec-Fetch-Site")
        request.setValue("cors", forHTTPHeaderField: "Sec-Fetch-Mode")
        request.setValue("empty", forHTTPHeaderField: "Sec-Fetch-Dest")
        return request
    }

    private static func request(path: String, accept: String) throws -> URLRequest {
        guard let url = URL(string: MuseAppService.origin + path),
              url.scheme == "https", url.host == "muse.ai" else {
            throw ServiceError.invalidURL
        }
        var request = URLRequest(url: url)
        ServiceSupport.applyBrowserHeaders(to: &request, for: .muse, accept: accept)
        request.httpShouldHandleCookies = false
        return request
    }
}
