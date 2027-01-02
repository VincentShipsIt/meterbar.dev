import Combine
import Foundation
import MeterBarShared

/// Injected edges for `MuseAppService`, so no test reads a real session.
struct MuseAppServiceDependencies: Sendable {
    var isEnabled: @Sendable () -> Bool
    var fetch: @Sendable (URLRequest) async throws -> MuseAppService.Response
    var settingsDirectory: URL?
    var now: @Sendable () -> Date
    var browser = MuseAppBrowserReader.live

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
    static let session = ServiceSupport.makeUsageSession(delegate: PublicProfileRedirectBlocker())

    static func send(_ request: URLRequest) async throws -> MuseAppService.Response {
        let (data, response) = try await ServiceSupport.data(for: request, session: session)
        guard let http = response as? HTTPURLResponse else {
            throw ServiceError.apiError("Invalid response type")
        }
        return MuseAppService.Response(data: data, statusCode: http.statusCode)
    }
}

/// Why Connect did not find a muse.ai sign-in to use.
nonisolated enum MuseAppConnectProblem: Equatable, Sendable {
    /// No browser MeterBar can read is signed in to muse.ai.
    case notSignedIn
    /// macOS blocks MeterBar from this browser's profile.
    case browserBlocked(String)
    /// The Keychain refused this browser's key.
    case keychainDenied(String)
    /// MeterBar could not store the session in its own Keychain item.
    case notSaved
}

/// Reads the weekly usage of a Muse plan (the muse.ai app and website) the way
/// the site's own settings dialog does (`MuseAppParser`). Muse Code is a
/// separate subscription with its own provider.
///
/// Meta publishes no usage API for Muse, and the macOS app keeps its sign-in in
/// a Keychain group only Meta's apps can read. Connect therefore copies the
/// muse.ai sign-in from the user's browser (`MuseAppBrowserReader`); pasting the
/// `Cookie` header is the fallback. It stays in MeterBar's Keychain and is sent
/// to `https://muse.ai/` only: never to script chunks, never through a redirect.
/// When the site rejects a browser session, the same profile is read once more
/// without a prompt before the user is asked to connect again.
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
    nonisolated static let maximumScriptBytes = 32 * 1_024 * 1_024
    /// A search can download several megabytes, so a failed one is not repeated
    /// on every refresh.
    nonisolated static let failedSearchCooldown: TimeInterval = 30 * 60

    @Published private(set) var lastError: ServiceError?
    @Published private(set) var support: MuseAppAccountSupport?
    /// Provider data, memory only.
    @Published private(set) var planName: String?
    /// "2.8B tokens left", memory only.
    @Published private(set) var usageNote: String?
    @Published private(set) var isConnecting = false
    @Published private(set) var connectProblem: MuseAppConnectProblem?

    struct Response: Sendable {
        let data: Data
        let statusCode: Int
    }

    private let cookieStore: ProviderAPIKeyStore
    private let dependencies: MuseAppServiceDependencies
    private let accessCache = BriefAccessCache()
    /// Shared with the CLI, whose every run is a new process.
    private var searchBlockedUntil: Date? {
        didSet {
            MuseAppSharedSetting.saveSearchBlockedUntil(searchBlockedUntil, directory: dependencies.settingsDirectory)
        }
    }
    private var inFlight: Task<UsageMetrics, Error>?
    private var permit: MuseAppPollPermit?
    /// Counts credential changes, so a poll in flight across one can tell that
    /// its result belongs to the previous session.
    private var credentialGeneration = 0

    init(keychain: KeychainManager = .shared, dependencies: MuseAppServiceDependencies = .live) {
        self.cookieStore = ProviderAPIKeyStore(keychainKey: Self.keychainKey, keychain: keychain)
        self.dependencies = dependencies
        self.support = MuseAppSharedSetting.loadSupport(directory: dependencies.settingsDirectory)
        self.searchBlockedUntil = MuseAppSharedSetting.loadSearchBlockedUntil(
            now: dependencies.now(),
            directory: dependencies.settingsDirectory
        )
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

    /// Looks through the user's browsers for a signed-in muse.ai session and
    /// keeps the first one the site accepts. Only ever called from a click: it
    /// may show a Keychain prompt.
    @discardableResult
    func connect() async -> Bool {
        guard dependencies.isEnabled(), !isConnecting else { return false }
        isConnecting = true
        connectProblem = nil
        defer { isConnecting = false }
        let generation = credentialGeneration
        let browser = dependencies.browser
        let sources = await Self.offMain { browser.sources() }
        var refused: [String] = []

        for source in sources where !source.isBlocked && !refused.contains(source.browserName) {
            let cookie: String?
            do {
                cookie = try await Self.offMain { Result { try browser.cookie(source.id, true) } }.get()
            } catch {
                // One refusal covers every profile of that browser.
                if error is MuseAppBrowserReader.AccessDenied { refused.append(source.browserName) }
                continue
            }
            guard let cookie, await !isSignedOut(cookie) else { continue }
            // Removed, replaced or switched off while the prompt was up.
            guard generation == credentialGeneration, dependencies.isEnabled() else { return false }
            guard cookieStore.save(cookie) else {
                connectProblem = .notSaved
                return false
            }
            credentialChanged()
            MuseAppSharedSetting.saveBrowserSource(source.id, directory: dependencies.settingsDirectory)
            return true
        }

        guard generation == credentialGeneration else { return false }
        if let name = refused.first {
            connectProblem = .keychainDenied(name)
        } else if let first = sources.first, first.isBlocked {
            connectProblem = .browserBlocked(first.browserName)
        } else {
            connectProblem = .notSignedIn
        }
        return false
    }

    /// Only the site's own word counts: an outage says nothing about a session.
    private func isSignedOut(_ cookie: String) async -> Bool {
        let permit = MuseAppPollPermit(isEnabled: dependencies.isEnabled)
        let client = MuseAppClient(cookie: cookie, fetch: dependencies.fetch, permit: permit)
        do {
            try await client.checkSignedIn()
            return false
        } catch ServiceError.notAuthenticated {
            return true
        } catch {
            return false
        }
    }

    /// Browser files and the Keychain can block for as long as a prompt is up.
    nonisolated private static func offMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await Task.detached(priority: .userInitiated) { work() }.value
    }

    /// Returns false when nothing in `pasted` can be used as a Cookie header.
    @discardableResult
    func saveCookie(_ pasted: String) -> Bool {
        guard let cookie = MuseAppCookie.normalized(pasted), cookieStore.save(cookie) else { return false }
        credentialChanged()
        MuseAppSharedSetting.saveBrowserSource(nil, directory: dependencies.settingsDirectory)
        return true
    }

    @discardableResult
    func removeCookie() -> Bool {
        guard cookieStore.remove() else { return false }
        credentialChanged()
        MuseAppSharedSetting.saveBrowserSource(nil, directory: dependencies.settingsDirectory)
        return true
    }

    /// Concurrent refreshes share one poll: a search downloads megabytes.
    func fetchUsageMetrics() async throws -> UsageMetrics {
        // A disabled provider reads no credential and records no failure.
        guard dependencies.isEnabled() else { throw ServiceError.notAuthenticated }
        if let inFlight { return try await inFlight.value }
        let task = Task { try await self.poll() }
        inFlight = task
        defer { inFlight = nil }
        // `task` is unstructured, so the caller's cancellation is forwarded.
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func poll(renewed: Bool = false) async throws -> UsageMetrics {
        guard dependencies.isEnabled() else { throw ServiceError.notAuthenticated }
        guard let cookie = cookieStore.key(), !cookie.isEmpty else {
            let error = ServiceError.notAuthenticated
            lastError = error
            throw error
        }
        let permit = MuseAppPollPermit(isEnabled: dependencies.isEnabled)
        self.permit = permit
        let client = MuseAppClient(cookie: cookie, fetch: dependencies.fetch, permit: permit)
        let remembered = MuseAppSharedSetting.loadActionID(directory: dependencies.settingsDirectory)
        let now = dependencies.now()
        let maySearch = searchBlockedUntil.map { now >= $0 } ?? true
        let generation = credentialGeneration
        let result: Result<MuseAppClient.Answer, Error>
        do {
            result = .success(try await withTaskCancellationHandler {
                try await ServiceSupport.detached {
                    try await client.answer(remembered: remembered, maySearch: maySearch, now: now)
                }
            } onCancel: {
                permit.revoke()
            })
        } catch {
            result = .failure(error)
        }
        try Task.checkCancellation()
        guard generation == credentialGeneration else {
            // The session changed mid-poll, so this result describes the previous
            // one. Removing it is not a failure to report.
            guard hasCookie else { throw ServiceError.notAuthenticated }
            return try await poll()
        }
        guard dependencies.isEnabled() else { throw ServiceError.notAuthenticated }

        switch result {
        case .success(let answer):
            apply(answer)
            return answer.reading.metrics
        case .failure(let error):
            if !renewed, case ServiceError.notAuthenticated = error, await renewFromBrowser(replacing: cookie) {
                return try await poll(renewed: true)
            }
            try Task.checkCancellation()
            guard generation == credentialGeneration else { throw ServiceError.notAuthenticated }
            throw record(error, searched: maySearch, now: now)
        }
    }

    /// A browser keeps its session fresh, so a rejected copy is often just old.
    /// Never prompts.
    private func renewFromBrowser(replacing old: String) async -> Bool {
        let directory = dependencies.settingsDirectory
        guard let source = MuseAppSharedSetting.loadBrowserSource(directory: directory) else { return false }
        let generation = credentialGeneration
        let browser = dependencies.browser
        let fresh = await Self.offMain { try? browser.cookie(source, false) }
        guard let fresh, fresh != old, generation == credentialGeneration, dependencies.isEnabled() else {
            return false
        }
        return cookieStore.save(fresh)
    }

    private func apply(_ answer: MuseAppClient.Answer) {
        lastError = nil
        searchBlockedUntil = nil
        support = answer.reading.support
        planName = answer.reading.planName
        usageNote = answer.reading.tokensLeft
        MuseAppSharedSetting.saveSupport(answer.reading.support, directory: dependencies.settingsDirectory)
        MuseAppSharedSetting.saveIsRejected(false, directory: dependencies.settingsDirectory)
        // Kept only after it produced a reading.
        MuseAppSharedSetting.saveActionID(answer.actionID, directory: dependencies.settingsDirectory)
    }

    private func record(_ error: Error, searched: Bool, now: Date) -> ServiceError {
        let serviceError: ServiceError
        if error is MuseAppClient.ActionNotFound {
            if searched { searchBlockedUntil = now.addingTimeInterval(Self.failedSearchCooldown) }
            serviceError = .parsingError(nil)
        } else {
            serviceError = ServiceSupport.serviceError(from: error)
        }
        if case .notAuthenticated = serviceError {
            // Neither the card nor `doctor` may describe the plan of an expired
            // session: both ask for a fresh cookie instead.
            forgetAccount()
            MuseAppSharedSetting.saveIsRejected(true, directory: dependencies.settingsDirectory)
        }
        lastError = serviceError
        return serviceError
    }

    private func credentialChanged() {
        credentialGeneration += 1
        permit?.revoke()
        accessCache.invalidate()
        objectWillChange.send()
        lastError = nil
        connectProblem = nil
        searchBlockedUntil = nil
        forgetAccount()
        MuseAppSharedSetting.saveIsRejected(false, directory: dependencies.settingsDirectory)
    }

    private func forgetAccount() {
        support = nil
        planName = nil
        usageNote = nil
        MuseAppSharedSetting.saveSupport(nil, directory: dependencies.settingsDirectory)
    }
}

/// Whether a poll may still send. Revoked when the session changes or the
/// refresh is cancelled; switching the provider off has the same effect.
nonisolated final class MuseAppPollPermit: @unchecked Sendable {
    private let isEnabled: @Sendable () -> Bool
    private let lock = NSLock()
    private var isRevoked = false

    init(isEnabled: @escaping @Sendable () -> Bool) {
        self.isEnabled = isEnabled
    }

    func revoke() {
        lock.withLock { isRevoked = true }
    }

    func check() throws {
        guard !lock.withLock({ isRevoked }), isEnabled() else { throw CancellationError() }
    }
}

/// One poll: ask with the remembered action id, look the id up again when the
/// site no longer accepts it, and ask once more.
nonisolated struct MuseAppClient: Sendable {
    /// The site no longer exposes the action where MeterBar looks for it.
    struct ActionNotFound: Error {}

    struct Answer {
        let reading: MuseAppParser.Reading
        let actionID: String
    }

    let cookie: String
    let fetch: @Sendable (URLRequest) async throws -> MuseAppService.Response
    let permit: MuseAppPollPermit

    func answer(remembered: String?, maySearch: Bool, now: Date) async throws -> Answer {
        if let remembered {
            let response = try await send(actionRequest(id: remembered))
            if !Self.isStaleAction(response.statusCode) {
                return Answer(reading: try await parsed(response, now: now), actionID: remembered)
            }
        }
        guard maySearch else { throw ActionNotFound() }

        let actionID = try await findActionID()
        let response = try await send(actionRequest(id: actionID))
        if Self.isStaleAction(response.statusCode) { throw ActionNotFound() }
        return Answer(reading: try await parsed(response, now: now), actionID: actionID)
    }

    /// Throws `notAuthenticated` when the site says this session is signed out.
    func checkSignedIn() async throws {
        _ = try await signedInPage()
    }

    private func send(_ request: URLRequest) async throws -> MuseAppService.Response {
        try permit.check()
        return try await fetch(request)
    }

    /// A redeployed site answers an old id with one of these.
    private static func isStaleAction(_ statusCode: Int) -> Bool {
        [400, 404, 409].contains(statusCode)
    }

    private func parsed(_ response: MuseAppService.Response, now: Date) async throws -> MuseAppParser.Reading {
        let failure: Error
        switch response.statusCode {
        case 200:
            do {
                return try MuseAppParser.reading(response.data, now: now)
            } catch {
                failure = error
            }
        case 401:
            throw ServiceError.notAuthenticated
        case 300...399, 403:
            failure = ServiceError.apiError("HTTP \(response.statusCode)")
        default:
            throw ServiceError.apiError("HTTP \(response.statusCode)")
        }
        // An unreadable or refused answer can also mean the session ended. Only
        // the page itself says so.
        _ = try await signedInPage()
        throw failure
    }

    private func signedInPage() async throws -> String {
        let response = try await send(pageRequest())
        switch response.statusCode {
        case 200:
            let page = String(bytes: response.data, encoding: .utf8) ?? ""
            if MuseAppParser.isSignedOut(page: page) { throw ServiceError.notAuthenticated }
            return page
        case 300...399, 401:
            throw ServiceError.notAuthenticated
        default:
            // 403 included: a sign-out stops polling, and a refusal can pass.
            throw ServiceError.apiError("HTTP \(response.statusCode)")
        }
    }

    private func findActionID() async throws -> String {
        let paths = MuseAppParser.chunkPaths(in: try await signedInPage())
        var search = Search()
        if let id = try await actionID(at: paths.prefix(MuseAppService.maximumPageChunks), search: &search) {
            return id
        }
        let settingsPaths = search.settings.chunkPaths.prefix(MuseAppService.maximumSettingsChunks)
        if let id = try await actionID(at: settingsPaths, search: &search) { return id }
        // A script that did not load may be the one, so the site has not
        // necessarily changed.
        throw search.isIncomplete ? ServiceError.apiError("Request failed") : ActionNotFound()
    }

    private struct Search {
        var settings = MuseAppParser.SettingsModules()
        var bytes = 0
        var isIncomplete = false
    }

    private func actionID(at paths: ArraySlice<String>, search: inout Search) async throws -> String? {
        var remaining = paths
        while !remaining.isEmpty {
            let batch = Array(remaining.prefix(MuseAppService.chunkBatchSize))
            remaining = remaining.dropFirst(batch.count)
            try permit.check()
            for script in await scripts(at: batch) {
                guard let script else {
                    search.isIncomplete = true
                    continue
                }
                if let id = MuseAppParser.actionID(in: script) { return id }
                search.settings.scan(script)
                search.bytes += script.utf8.count
            }
            guard search.bytes <= MuseAppService.maximumScriptBytes else { throw ActionNotFound() }
        }
        return nil
    }

    /// Public static files, in the order asked for, without the cookie. `nil`
    /// is one that could not be loaded just now; a missing file is empty.
    private func scripts(at paths: [String]) async -> [String?] {
        await withTaskGroup(of: (Int, String?).self) { group in
            for (index, path) in paths.enumerated() {
                group.addTask {
                    guard let response = try? await send(Self.request(path: path, accept: "*/*")),
                          response.statusCode != 429, response.statusCode < 500 else {
                        return (index, nil)
                    }
                    guard response.statusCode == 200 else { return (index, "") }
                    return (index, String(bytes: response.data, encoding: .utf8) ?? "")
                }
            }
            var result = [String?](repeating: nil, count: paths.count)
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
