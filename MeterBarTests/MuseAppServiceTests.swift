import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

final class MuseAppServiceTests: XCTestCase {
    private nonisolated static let cookie = "hatch_sess=secretvalue; other=1"
    private nonisolated static let currentID = String(repeating: "c", count: 42)
    private nonisolated static let oldID = String(repeating: "0", count: 42)
    private let start = Date(timeIntervalSince1970: 1_790_000_000)
    private var settingsDirectory: URL!

    override func setUpWithError() throws {
        settingsDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("muse-app-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: settingsDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: settingsDirectory)
    }

    private nonisolated final class Box<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value

        init(_ value: Value) { stored = value }

        var value: Value {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }

        func update(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
    }

    /// A muse.ai that knows one action id and serves it from its second chunk.
    private nonisolated struct Site: Sendable {
        var page = #"{"user":{"kind":"loggedIn"}} "static/chunks/one.js" "static/chunks/two.js""#
        var pageStatus = 200
        var actionStatus = 200
        var staleStatus = 404
        var exposesAction = true
        var inSettingsModule = false
        var answer: String?
        var scriptStatus = 200
        /// Sessions muse.ai no longer accepts.
        var expiredCookies: Set<String> = []

        func respond(_ request: URLRequest) -> MuseAppService.Response {
            func reply(_ text: String, _ status: Int = 200) -> MuseAppService.Response {
                MuseAppService.Response(data: Data(text.utf8), statusCode: status)
            }
            if let cookie = request.value(forHTTPHeaderField: "Cookie"), expiredCookies.contains(cookie) {
                return reply(#"{"user":{"kind":"loggedOut"}}"#)
            }
            if let id = request.value(forHTTPHeaderField: "Next-Action") {
                guard id == MuseAppServiceTests.currentID else { return reply("Server action not found", staleStatus) }
                guard actionStatus == 200 else { return reply("body must not leak", actionStatus) }
                return reply(answer ??
                    #"1:{"success":true,"subscription":{"tier":{"name":"Maximum"},"#
                        + #""usage":{"state":"METERED","percentUsed":3,"resetsAt":1790500000},"#
                        + #""usageRowValueLabel":"3% used (2.8B tokens left)"}}"#
                )
            }
            let actionPath = inSettingsModule ? "/_next/static/chunks/lazy.js" : "/_next/static/chunks/two.js"
            switch request.url?.path {
            case "/": return reply(page, pageStatus)
            case _ where scriptStatus != 200: return reply("", scriptStatus)
            case "/_next/static/chunks/one.js" where inSettingsModule:
                return reply(#"e.A(42).then(({SettingsDialog:t})=>t)"#)
            case "/_next/static/chunks/two.js" where inSettingsModule:
                return reply(#"{42,e=>{e.v(t=>Promise.all(["static/chunks/lazy.js"].map(t=>e.l(t))))}"#)
            case actionPath where exposesAction:
                return reply(#"r("\#(MuseAppServiceTests.currentID)",a.b,void 0,a.c,"fetchSubscriptionAction")"#)
            default: return reply("console.log(1)")
            }
        }
    }

    /// Browser profiles and the sign-in each holds. No real profile is opened.
    private nonisolated struct FakeBrowser: Sendable {
        var sources: [MuseAppBrowserSource] = []
        var cookies: [String: String] = [:]
        var deniedIDs: Set<String> = []
        var reads: [String] = []
    }

    private struct Harness {
        let service: MuseAppService
        let site: Box<Site>
        let requests: Box<[URLRequest]>
        let clock: Box<Date>
        let enabled: Box<Bool>
        let browser: Box<FakeBrowser>

        var actionIDs: [String] {
            requests.value.compactMap { $0.value(forHTTPHeaderField: "Next-Action") }
        }

        var pageLoads: Int {
            requests.value.filter { $0.url?.path == "/" && $0.httpMethod == "GET" }.count
        }
    }

    private func makeHarness(
        cookie: String? = MuseAppServiceTests.cookie,
        onRequest: @escaping @Sendable (URLRequest) async -> Void = { _ in }
    ) -> Harness {
        let keychain = KeychainManager(
            backend: SeededKeychainBackend(),
            currentService: "test.museapp.\(UUID().uuidString)",
            legacyServices: []
        )
        if let cookie { XCTAssertTrue(keychain.save(key: MuseAppService.keychainKey, value: cookie)) }
        let site = Box(Site())
        let requests = Box<[URLRequest]>([])
        let clock = Box(start)
        let enabled = Box(true)
        let browser = Box(FakeBrowser())
        let service = MuseAppService(keychain: keychain, dependencies: MuseAppServiceDependencies(
            isEnabled: { enabled.value },
            fetch: { request in
                requests.update { $0.append(request) }
                await onRequest(request)
                return site.value.respond(request)
            },
            settingsDirectory: settingsDirectory,
            now: { clock.value },
            browser: MuseAppBrowserReader(
                sources: { browser.value.sources },
                cookie: { id, interactive in
                    browser.update { $0.reads.append("\(id) \(interactive ? "prompt" : "silent")") }
                    if browser.value.deniedIDs.contains(id) { throw MuseAppBrowserReader.AccessDenied() }
                    return browser.value.cookies[id]
                }
            )
        ))
        return Harness(
            service: service,
            site: site,
            requests: requests,
            clock: clock,
            enabled: enabled,
            browser: browser
        )
    }

    private func failure(_ service: MuseAppService) async -> ServiceError? {
        do {
            _ = try await service.fetchUsageMetrics()
            return nil
        } catch {
            return error as? ServiceError
        }
    }

    private func isAuthFailure(_ error: ServiceError?) -> Bool {
        if case .notAuthenticated? = error { return true }
        return false
    }

    private func isDrift(_ error: ServiceError?) -> Bool {
        if case .parsingError? = error { return true }
        return false
    }

    // MARK: - Requests

    func testFirstReadFindsTheActionAndReadsTheWeeklyLimit() async throws {
        let harness = makeHarness()

        let metrics = try await harness.service.fetchUsageMetrics()

        XCTAssertEqual(metrics.weeklyLimit?.used, 3)
        XCTAssertEqual(harness.service.planName, "Maximum")
        XCTAssertEqual(harness.service.usageNote, "2.8B tokens left")
        XCTAssertEqual(harness.service.support, .readable)
        XCTAssertNil(harness.service.statusNote)
        XCTAssertNil(harness.service.lastError)
        XCTAssertEqual(MuseAppSharedSetting.loadActionID(directory: settingsDirectory), Self.currentID)
    }

    func testTheCookieGoesToThePageAndActionOnly() async throws {
        let harness = makeHarness()

        _ = try await harness.service.fetchUsageMetrics()

        XCTAssertEqual(harness.requests.value.count, 4)
        for request in harness.requests.value {
            XCTAssertEqual(request.url?.scheme, "https")
            XCTAssertEqual(request.url?.host, "muse.ai")
            XCTAssertFalse(request.httpShouldHandleCookies)
            let isScript = request.url?.path.hasPrefix("/_next/") == true
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), isScript ? nil : Self.cookie)
            XCTAssertFalse(request.url?.absoluteString.contains("secretvalue") == true)
        }
        let action = try XCTUnwrap(harness.requests.value.last)
        XCTAssertEqual(action.httpMethod, "POST")
        XCTAssertEqual(action.httpBody, Data(#"[{"includeAgreement":true}]"#.utf8))
        XCTAssertEqual(action.value(forHTTPHeaderField: "Sec-Fetch-Site"), "same-origin")
        XCTAssertEqual(action.value(forHTTPHeaderField: "Origin"), "https://muse.ai")
    }

    func testARememberedActionNeedsOneRequest() async throws {
        MuseAppSharedSetting.saveActionID(Self.currentID, directory: settingsDirectory)
        let harness = makeHarness()

        _ = try await harness.service.fetchUsageMetrics()

        XCTAssertEqual(harness.requests.value.count, 1)
    }

    func testARedeployedSiteIsSearchedAgain() async throws {
        for status in [400, 404, 409] {
            MuseAppSharedSetting.saveActionID(Self.oldID, directory: settingsDirectory)
            let harness = makeHarness()
            harness.site.update { $0.staleStatus = status }

            let metrics = try await harness.service.fetchUsageMetrics()

            XCTAssertEqual(metrics.weeklyLimit?.used, 3, "\(status)")
            XCTAssertEqual(harness.actionIDs, [Self.oldID, Self.currentID], "\(status)")
            XCTAssertEqual(MuseAppSharedSetting.loadActionID(directory: settingsDirectory), Self.currentID)
        }
    }

    func testATamperedStoredActionIsIgnored() {
        MuseAppSharedSetting.saveActionID("x\r\nHost: evil.example", directory: settingsDirectory)
        XCTAssertNil(MuseAppSharedSetting.loadActionID(directory: settingsDirectory))
    }

    // MARK: - Failures

    func testAFailedSearchIsNotRepeatedUntilTheCooldownEnds() async throws {
        let harness = makeHarness()
        harness.site.update { $0.exposesAction = false }

        let first = await failure(harness.service)
        let second = await failure(harness.service)
        XCTAssertTrue(isDrift(first))
        XCTAssertTrue(isDrift(second))
        XCTAssertEqual(harness.pageLoads, 1)
        XCTAssertTrue(harness.service.hasAccess, "a changed site is not a credential problem")

        // Every `meterbar refresh` is a new process.
        let nextProcess = makeHarness()
        _ = await failure(nextProcess.service)
        XCTAssertEqual(nextProcess.pageLoads, 0)

        harness.site.update { $0.exposesAction = true }
        harness.clock.update { $0 += MuseAppService.failedSearchCooldown }
        let metrics = try await harness.service.fetchUsageMetrics()
        XCTAssertEqual(metrics.weeklyLimit?.used, 3)
    }

    func testTheActionIsFoundInALazySettingsModule() async throws {
        let harness = makeHarness()
        harness.site.update { $0.inSettingsModule = true }
        let metrics = try await harness.service.fetchUsageMetrics()
        XCTAssertEqual(metrics.weeklyLimit?.used, 3)
    }

    func testScriptsThatFailToLoadAreNotAChangedSite() async throws {
        let harness = makeHarness()
        harness.site.update { $0.scriptStatus = 503 }
        let error = await failure(harness.service)
        XCTAssertNotNil(error)
        XCTAssertFalse(isDrift(error))

        harness.site.update { $0.scriptStatus = 200 }
        let metrics = try await harness.service.fetchUsageMetrics()
        XCTAssertEqual(metrics.weeklyLimit?.used, 3, "no cooldown after a network failure")
    }

    func testAnUnreadableAnswerIsASignOutOnlyWhenThePageAgrees() async {
        MuseAppSharedSetting.saveActionID(Self.currentID, directory: settingsDirectory)
        let harness = makeHarness()
        harness.site.update { $0.answer = #"1:{"success":false}"# }
        let unreadable = await failure(harness.service)
        XCTAssertTrue(isDrift(unreadable))
        XCTAssertTrue(harness.service.hasAccess)

        harness.site.update { $0.page = #"{"user":{"kind":"loggedOut"}}"# }
        let signedOut = await failure(harness.service)
        XCTAssertTrue(isAuthFailure(signedOut))
        XCTAssertNil(MuseAppSharedSetting.loadSupport(directory: settingsDirectory))
    }

    func testARefusedPageDoesNotStopPolling() async {
        let harness = makeHarness()
        harness.site.update { $0.pageStatus = 403 }
        let error = await failure(harness.service)
        XCTAssertNotNil(error)
        XCTAssertTrue(harness.service.hasAccess)
    }

    func testAPlanWithoutAWeeklyLimitExplainsItself() async throws {
        let harness = makeHarness()
        harness.site.update {
            $0.answer = #"1:{"success":true,"subscription":{"usage":{"state":"UNLIMITED","percentUsed":0}}}"#
        }
        let metrics = try await harness.service.fetchUsageMetrics()
        XCTAssertFalse(metrics.hasData)
        XCTAssertEqual(harness.service.statusNote, MuseAppAccountSupport.unlimited.message)
    }

    func testAnExpiredSessionForgetsThePlanAndIsRemembered() async throws {
        let harness = makeHarness()
        harness.site.update {
            $0.answer = #"1:{"success":true,"subscription":{"usage":{"state":"UNLIMITED","percentUsed":0}}}"#
        }
        _ = try await harness.service.fetchUsageMetrics()
        XCTAssertNotNil(harness.service.statusNote)

        harness.site.update { $0.actionStatus = 401 }
        _ = await failure(harness.service)
        XCTAssertNil(harness.service.statusNote, "the card must ask for a fresh cookie")
        XCTAssertTrue(MuseAppSharedSetting.loadIsRejected(directory: settingsDirectory))

        XCTAssertTrue(harness.service.saveCookie("hatch_sess=second"))
        XCTAssertFalse(MuseAppSharedSetting.loadIsRejected(directory: settingsDirectory))
    }

    func testTheLiveTransportKeepsNothingAndRefusesRedirects() {
        let session = MuseAppLiveTransport.session
        XCTAssertTrue(session.delegate is PublicProfileRedirectBlocker)
        XCTAssertNil(session.configuration.urlCache)
        XCTAssertNil(session.configuration.httpCookieStorage)
    }

    func testASignedOutPageAsksForAFreshCookie() async {
        let harness = makeHarness()
        harness.site.update { $0.page = #"{"user":{"kind":"loggedOut"}}"# }

        let error = await failure(harness.service)

        XCTAssertTrue(isAuthFailure(error))
        XCTAssertFalse(harness.service.hasAccess)
        XCTAssertTrue(harness.service.saveCookie("hatch_sess=fresh"))
        XCTAssertTrue(harness.service.hasAccess)
    }

    func testARefusedActionIsASignOutOnlyWhenThePageAgrees() async {
        MuseAppSharedSetting.saveActionID(Self.currentID, directory: settingsDirectory)
        let harness = makeHarness()
        harness.site.update { $0.actionStatus = 403 }

        let blocked = await failure(harness.service)
        XCTAssertFalse(isAuthFailure(blocked))
        XCTAssertNotNil(blocked)
        XCTAssertTrue(harness.service.hasAccess)

        harness.site.update { $0.page = #"{"user":{"kind":"loggedOut"}}"# }
        let signedOut = await failure(harness.service)
        XCTAssertTrue(isAuthFailure(signedOut))
    }

    func testServerErrorsKeepAccessAndNeverCarrySiteText() async {
        MuseAppSharedSetting.saveActionID(Self.currentID, directory: settingsDirectory)
        for status in [429, 500, 503] {
            let harness = makeHarness()
            harness.site.update { $0.actionStatus = status }
            let error = await failure(harness.service)
            XCTAssertTrue(harness.service.hasAccess, "\(status)")
            let text = "\(String(describing: error)) \(error?.localizedDescription ?? "")"
            XCTAssertFalse(text.contains("must not leak"))
            XCTAssertFalse(text.contains("secretvalue"))
        }
    }

    // MARK: - Credential and visibility

    func testADisabledProviderSendsNothingAndStaysUsableOnceEnabled() async throws {
        let harness = makeHarness()
        harness.enabled.value = false

        let error = await failure(harness.service)
        XCTAssertNotNil(error)
        XCTAssertTrue(harness.requests.value.isEmpty)
        XCTAssertFalse(harness.service.hasAccess)
        XCTAssertNil(harness.service.lastError)

        harness.enabled.value = true
        XCTAssertTrue(harness.service.hasAccess)
    }

    /// The first request is the page; whatever happens during it must stop the
    /// script downloads and the request that carries the cookie.
    func testSwitchingOffOrRemovingTheCookieMidSearchSendsNothingMore() async {
        for removes in [false, true] {
            let onPage = Box<(@Sendable () async -> Void)?>(nil)
            let harness = makeHarness(onRequest: { _ in await onPage.value?() })
            let service = harness.service
            let enabled = harness.enabled
            onPage.value = {
                if removes {
                    await MainActor.run { _ = service.removeCookie() }
                } else {
                    enabled.value = false
                }
            }

            let error = await failure(service)

            XCTAssertNotNil(error)
            XCTAssertEqual(harness.requests.value.count, 1, "removes: \(removes)")
            XCTAssertNil(service.lastError, "removes: \(removes)")
        }
    }

    func testConcurrentRefreshesShareOnePoll() async throws {
        let harness = makeHarness()
        async let first = harness.service.fetchUsageMetrics()
        async let second = harness.service.fetchUsageMetrics()
        let used = try await [first, second].map { $0.weeklyLimit?.used }
        XCTAssertEqual(used, [3, 3])
        XCTAssertEqual(harness.pageLoads, 1)
    }

    func testNoCookieMeansNoRequest() async {
        let harness = makeHarness(cookie: nil)
        let error = await failure(harness.service)
        XCTAssertTrue(isAuthFailure(error))
        XCTAssertTrue(harness.requests.value.isEmpty)
    }

    func testRemovingTheCookieForgetsTheAccount() async throws {
        let harness = makeHarness()
        _ = try await harness.service.fetchUsageMetrics()

        harness.service.removeCookie()

        XCTAssertFalse(harness.service.hasCookie)
        XCTAssertNil(harness.service.planName)
        XCTAssertNil(harness.service.usageNote)
        XCTAssertNil(MuseAppSharedSetting.loadSupport(directory: settingsDirectory))
    }

    func testAnUnusablePasteKeepsTheStoredCookie() {
        let harness = makeHarness()
        XCTAssertFalse(harness.service.saveCookie("not a cookie"))
        XCTAssertTrue(harness.service.hasCookie)
    }

    func testAPollThatStraddlesANewCookieIsRepeatedWithIt() async throws {
        MuseAppSharedSetting.saveActionID(Self.currentID, directory: settingsDirectory)
        let replace = Box<(@Sendable () async -> Void)?>(nil)
        let harness = makeHarness(onRequest: { _ in
            let action = replace.value
            replace.value = nil
            await action?()
        })
        let service = harness.service
        replace.value = { await MainActor.run { _ = service.saveCookie("hatch_sess=second") } }

        _ = try await service.fetchUsageMetrics()

        XCTAssertEqual(
            harness.requests.value.map { $0.value(forHTTPHeaderField: "Cookie") },
            [Self.cookie, "hatch_sess=second"]
        )
    }

    func testNothingWrittenForTheCLIContainsTheCookie() async throws {
        let harness = makeHarness()
        _ = try await harness.service.fetchUsageMetrics()
        let files = try FileManager.default.contentsOfDirectory(at: settingsDirectory, includingPropertiesForKeys: nil)
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let text = try String(decoding: Data(contentsOf: file), as: UTF8.self)
            XCTAssertFalse(text.contains("secretvalue"), file.lastPathComponent)
        }
    }

    // MARK: - Connect from the browser

    private nonisolated static func source(_ id: String, _ name: String = "Brave", blocked: Bool = false) -> MuseAppBrowserSource {
        MuseAppBrowserSource(id: id, browserName: name, isBlocked: blocked)
    }

    func testConnectCopiesTheBrowserSignInAndReadsTheWeeklyLimit() async throws {
        let harness = makeHarness(cookie: nil)
        harness.browser.update {
            $0.sources = [Self.source("empty"), Self.source("main")]
            $0.cookies = ["main": "hatch_sess=browser"]
        }

        let connected = await harness.service.connect()

        XCTAssertTrue(connected)
        XCTAssertTrue(harness.service.hasAccess)
        XCTAssertNil(harness.service.connectProblem)
        XCTAssertFalse(harness.service.isConnecting)
        XCTAssertEqual(harness.browser.value.reads, ["empty prompt", "main prompt"])
        let metrics = try await harness.service.fetchUsageMetrics()
        XCTAssertEqual(metrics.weeklyLimit?.used, 3)
        XCTAssertEqual(
            harness.requests.value.last?.value(forHTTPHeaderField: "Cookie"),
            "hatch_sess=browser"
        )
    }

    func testConnectSkipsAProfileThatIsSignedOut() async {
        let harness = makeHarness(cookie: nil)
        harness.site.update { $0.expiredCookies = ["hatch_sess=old"] }
        harness.browser.update {
            $0.sources = [Self.source("one"), Self.source("two")]
            $0.cookies = ["one": "hatch_sess=old", "two": "hatch_sess=good"]
        }

        let connected = await harness.service.connect()

        XCTAssertTrue(connected)
        XCTAssertEqual(MuseAppSharedSetting.loadBrowserSource(directory: settingsDirectory), "two")
    }

    func testAnOutageDoesNotHideABrowserSignIn() async {
        let harness = makeHarness(cookie: nil)
        harness.site.update { $0.pageStatus = 503 }
        harness.browser.update {
            $0.sources = [Self.source("main")]
            $0.cookies = ["main": "hatch_sess=browser"]
        }
        let connected = await harness.service.connect()
        XCTAssertTrue(connected)
    }

    func testAFailedConnectSaysWhyAndKeepsTheStoredSession() async {
        let cases: [([MuseAppBrowserSource], Set<String>, MuseAppConnectProblem, [String])] = [
            ([], [], .notSignedIn, []),
            ([Self.source("main")], [], .notSignedIn, ["main prompt"]),
            ([Self.source("brave", blocked: true)], [], .browserBlocked("Brave"), []),
            // The default browser comes first; another blocked one is not the story.
            (
                [Self.source("main"), Self.source("chrome", "Chrome", blocked: true)],
                [], .notSignedIn, ["main prompt"]
            ),
            // One refusal must not raise the same prompt for the next profile.
            (
                [Self.source("one"), Self.source("two"), Self.source("fox", "Firefox")],
                ["one", "two"], .keychainDenied("Brave"), ["one prompt", "fox prompt"]
            ),
        ]
        for (sources, denied, problem, reads) in cases {
            let harness = makeHarness()
            harness.browser.update {
                $0.sources = sources
                $0.deniedIDs = denied
            }

            let connected = await harness.service.connect()

            XCTAssertFalse(connected)
            XCTAssertEqual(harness.service.connectProblem, problem)
            XCTAssertEqual(harness.browser.value.reads, reads)
            XCTAssertTrue(harness.service.hasCookie)
            XCTAssertFalse(MuseAppSettingsSection.message(for: problem).isEmpty)
        }
    }

    func testTheProblemCopyNamesTheBrowserAndTheWayOut() {
        let blocked = MuseAppSettingsSection.message(for: .browserBlocked("Brave"))
        XCTAssertTrue(blocked.contains("turn on Brave under MeterBar"), blocked)
        let denied = MuseAppSettingsSection.message(for: .keychainDenied("Brave"))
        XCTAssertTrue(denied.contains("Always Allow"), denied)
    }

    func testADisabledProviderNeverOpensABrowser() async {
        let harness = makeHarness(cookie: nil)
        harness.enabled.value = false
        harness.browser.update { $0.sources = [Self.source("main")] }
        let connected = await harness.service.connect()
        XCTAssertFalse(connected)
        XCTAssertTrue(harness.browser.value.reads.isEmpty)
    }

    func testRemovingTheSessionDuringConnectWins() async {
        let hook = Box<(@Sendable () async -> Void)?>(nil)
        let harness = makeHarness(onRequest: { _ in await hook.value?() })
        let service = harness.service
        hook.value = { await MainActor.run { _ = service.removeCookie() } }
        harness.browser.update {
            $0.sources = [Self.source("main")]
            $0.cookies = ["main": "hatch_sess=browser"]
        }

        let connected = await service.connect()

        XCTAssertFalse(connected)
        XCTAssertFalse(service.hasCookie)
    }

    func testAnExpiredBrowserSessionIsReadAgainWithoutAPrompt() async throws {
        let harness = makeHarness(cookie: nil)
        harness.browser.update {
            $0.sources = [Self.source("main")]
            $0.cookies = ["main": "hatch_sess=first"]
        }
        _ = await harness.service.connect()
        harness.site.update { $0.expiredCookies = ["hatch_sess=first"] }
        harness.browser.update { $0.cookies = ["main": "hatch_sess=second"] }

        let metrics = try await harness.service.fetchUsageMetrics()

        XCTAssertEqual(metrics.weeklyLimit?.used, 3)
        XCTAssertNil(harness.service.lastError)
        XCTAssertEqual(harness.browser.value.reads, ["main prompt", "main silent"])
    }

    func testARejectedSessionIsRenewedAtMostOnce() async {
        let harness = makeHarness(cookie: nil)
        harness.browser.update {
            $0.sources = [Self.source("main")]
            $0.cookies = ["main": "hatch_sess=first"]
        }
        _ = await harness.service.connect()
        harness.site.update { $0.expiredCookies = ["hatch_sess=first", "hatch_sess=second"] }
        harness.browser.update { $0.cookies = ["main": "hatch_sess=second"] }

        let error = await failure(harness.service)

        XCTAssertTrue(isAuthFailure(error))
        XCTAssertFalse(harness.service.hasAccess)
        XCTAssertEqual(harness.browser.value.reads, ["main prompt", "main silent"])
    }

    func testAPastedSessionNeverOpensABrowser() async {
        let harness = makeHarness(cookie: nil)
        harness.browser.update {
            $0.sources = [Self.source("main")]
            $0.cookies = ["main": "hatch_sess=browser"]
        }
        _ = await harness.service.connect()
        XCTAssertTrue(harness.service.saveCookie("hatch_sess=pasted"))
        harness.browser.update { $0.reads = [] }
        harness.site.update { $0.expiredCookies = ["hatch_sess=pasted"] }

        let error = await failure(harness.service)

        XCTAssertTrue(isAuthFailure(error))
        XCTAssertTrue(harness.browser.value.reads.isEmpty)
    }
}
