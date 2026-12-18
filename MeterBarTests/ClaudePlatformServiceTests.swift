import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

final class ClaudePlatformServiceTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-10-13T00:00:00Z") ?? Date()
    private let apiOrg = "22222222-2222-4222-8222-222222222222"
    private let otherOrg = "33333333-3333-4333-8333-333333333333"
    private var settingsDirectory: URL!

    override func setUpWithError() throws {
        settingsDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-platform-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: settingsDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: settingsDirectory)
    }

    private nonisolated final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [URLRequest] = []

        var requests: [URLRequest] {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }

        var paths: [String] { requests.compactMap { $0.url?.path } }

        func record(_ request: URLRequest) {
            lock.lock()
            stored.append(request)
            lock.unlock()
        }
    }

    private nonisolated static func organizations(_ entries: [(String, String, [String])]) -> Data {
        let body = entries.map { id, name, capabilities in
            let caps = capabilities.map { "\"\($0)\"" }.joined(separator: ",")
            return "{\"uuid\":\"\(id)\",\"name\":\"\(name)\",\"capabilities\":[\(caps)]}"
        }.joined(separator: ",")
        return Data("[\(body)]".utf8)
    }

    private nonisolated static let credits = Data("""
    {"amount":18725,"currency":"USD","balance":{"credits":{"amount_minor":18725,"exponent":2}},
     "promo_tranches":[{"remaining_amount_minor_units":12475,"granted_amount_minor_units":20000,
       "expires_at":"2026-10-28T00:00:00Z","program_id":"subscription_api_credit","name":"API credit (Max 20x)"}],
     "tranches":[{"remaining_amount_minor_units":6250,"granted_amount_minor_units":10000,
       "expires_at":"2027-05-01T00:00:00Z","program_id":"api_credits","name":null}]}
    """.utf8)

    private func makeService(
        sessionKey: String? = "sk-ant-sid01-secretvalue",
        recorder: Recorder = Recorder(),
        respond: @escaping @Sendable (URLRequest) throws -> ClaudePlatformService.Response
    ) -> (service: ClaudePlatformService, recorder: Recorder, keychain: KeychainManager) {
        let keychain = KeychainManager(
            backend: SeededKeychainBackend(),
            currentService: "test.claudeplatform.\(UUID().uuidString)",
            legacyServices: []
        )
        if let sessionKey {
            XCTAssertTrue(keychain.save(key: ClaudePlatformService.keychainKey, value: sessionKey))
        }
        let now = now
        let service = ClaudePlatformService(
            keychain: keychain,
            fetch: { request in
                recorder.record(request)
                return try respond(request)
            },
            settingsDirectory: settingsDirectory,
            now: { now }
        )
        return (service, recorder, keychain)
    }

    private nonisolated static func ok(_ data: Data) -> ClaudePlatformService.Response {
        ClaudePlatformService.Response(data: data, statusCode: 200)
    }

    private nonisolated static func status(_ code: Int) -> ClaudePlatformService.Response {
        ClaudePlatformService.Response(data: Data(#"{"error":"body must not leak"}"#.utf8), statusCode: code)
    }

    /// The healthy account: organizations, credits and spend.
    private func healthy(_ request: URLRequest) throws -> ClaudePlatformService.Response {
        let path = request.url?.path ?? ""
        if path == "/api/organizations" {
            return Self.ok(Self.organizations([
                ("11111111-1111-4111-8111-111111111111", "Chat Org", ["chat"]),
                (apiOrg, "API Org", ["api"])
            ]))
        }
        if path.hasSuffix("/prepaid/credits") { return Self.ok(Self.credits) }
        if path.hasSuffix("/current_spend") { return Self.ok(Data(#"{"amount":4321}"#.utf8)) }
        return Self.status(404)
    }

    // MARK: - Request shape

    func testReadsOnlyTheThreeConsoleEndpointsForTheApiOrganization() async throws {
        let (service, recorder, _) = makeService(respond: healthy)

        let metrics = try await service.fetchUsageMetrics()

        XCTAssertEqual(metrics.service, .claudePlatform)
        XCTAssertEqual(metrics.weeklyLimit?.total ?? 0, 200, accuracy: 0.0001)
        XCTAssertEqual(recorder.paths, [
            "/api/organizations",
            "/api/organizations/\(apiOrg)/prepaid/credits",
            "/api/organizations/\(apiOrg)/current_spend"
        ])
        for request in recorder.requests {
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertNil(request.httpBody)
            XCTAssertEqual(request.url?.scheme, "https")
            XCTAssertEqual(request.url?.host, "platform.claude.com")
            XCTAssertNil(request.url?.query)
            XCTAssertFalse(request.httpShouldHandleCookies)
        }
    }

    func testRequestCarriesOnlyTheSessionKeyCookieAndBrowserHeaders() async throws {
        let (service, recorder, _) = makeService(respond: healthy)

        _ = try await service.fetchUsageMetrics()

        let request = try XCTUnwrap(recorder.requests.first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "sessionKey=sk-ant-sid01-secretvalue")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(request.value(forHTTPHeaderField: "x-api-key"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), "https://platform.claude.com")
    }

    func testOrganizationIDsAreValidatedBeforeTheyEnterAPath() async {
        let (service, recorder, _) = makeService { request in
            Self.ok(Self.organizations([("../admin", "Evil", ["api"])]))
        }

        do {
            _ = try await service.fetchUsageMetrics()
            XCTFail("expected a parse failure")
        } catch ServiceError.parsingError {
            XCTAssertEqual(recorder.paths, ["/api/organizations"])
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    // MARK: - Account shapes

    func testChatOnlyAccountIsAnAnswerNotAFailure() async throws {
        let (service, recorder, _) = makeService { _ in
            Self.ok(Self.organizations([("11111111-1111-4111-8111-111111111111", "Chat", ["chat"])]))
        }

        let metrics = try await service.fetchUsageMetrics()

        XCTAssertFalse(metrics.hasData)
        XCTAssertEqual(recorder.paths, ["/api/organizations"])
        XCTAssertEqual(service.support, .noAPIOrganization)
        XCTAssertNil(service.lastError)
        XCTAssertTrue(service.hasAccess)
        XCTAssertNotNil(service.statusNote)
        XCTAssertEqual(ClaudePlatformSupportSetting.load(directory: settingsDirectory), .noAPIOrganization)
    }

    func testForbiddenOrganizationFallsThroughToTheNextReadableOne() async throws {
        let (service, recorder, _) = makeService { [apiOrg, otherOrg] request in
            let path = request.url?.path ?? ""
            if path == "/api/organizations" {
                return Self.ok(Self.organizations([(apiOrg, "Member", ["api"]), (otherOrg, "Owner", ["api"])]))
            }
            if path == "/api/organizations/\(apiOrg)/prepaid/credits" { return Self.status(403) }
            if path.hasSuffix("/prepaid/credits") { return Self.ok(Self.credits) }
            return Self.ok(Data(#"{"amount":100}"#.utf8))
        }

        let metrics = try await service.fetchUsageMetrics()

        XCTAssertTrue(metrics.hasData)
        XCTAssertEqual(recorder.paths, [
            "/api/organizations",
            "/api/organizations/\(apiOrg)/prepaid/credits",
            "/api/organizations/\(otherOrg)/prepaid/credits",
            "/api/organizations/\(otherOrg)/current_spend"
        ])
        XCTAssertEqual(service.support, .readable)
        XCTAssertTrue(service.hasAccess)
    }

    func testEveryApiOrganizationForbiddenReportsBillingDeniedWithoutRejectingTheSession() async throws {
        let (service, _, _) = makeService { [apiOrg] request in
            let path = request.url?.path ?? ""
            if path == "/api/organizations" { return Self.ok(Self.organizations([(apiOrg, "Member", ["api"])])) }
            return Self.status(403)
        }

        let metrics = try await service.fetchUsageMetrics()

        XCTAssertFalse(metrics.hasData)
        XCTAssertEqual(service.support, .billingAccessDenied)
        XCTAssertTrue(service.hasAccess, "billing access is not a credential problem")
    }

    func testSpendFailureKeepsTheBalance() async throws {
        let (service, _, _) = makeService { [apiOrg] request in
            let path = request.url?.path ?? ""
            if path == "/api/organizations" { return Self.ok(Self.organizations([(apiOrg, "Org", ["api"])])) }
            if path.hasSuffix("/prepaid/credits") { return Self.ok(Self.credits) }
            return Self.status(500)
        }

        let metrics = try await service.fetchUsageMetrics()

        XCTAssertTrue(metrics.hasData)
        let note = try XCTUnwrap(service.balanceNote)
        XCTAssertTrue(note.contains("$187.25"), note)
        XCTAssertFalse(note.contains("This month"), note)
    }

    func testBalanceNoteCarriesBalanceSpendAndUTCExpiry() async throws {
        let (service, _, _) = makeService(respond: healthy)

        _ = try await service.fetchUsageMetrics()

        let note = try XCTUnwrap(service.balanceNote)
        XCTAssertTrue(note.contains("Balance $187.25"), note)
        XCTAssertTrue(note.contains("This month $43.21"), note)
        XCTAssertTrue(note.contains("Oct 28 (UTC)"), note)
    }

    // MARK: - Credentials and failures

    func testNoSessionIsNotAuthenticatedWithoutNetwork() async {
        let (service, recorder, _) = makeService(sessionKey: nil) { _ in Self.status(500) }

        do {
            _ = try await service.fetchUsageMetrics()
            XCTFail("expected notAuthenticated")
        } catch ServiceError.notAuthenticated {
            XCTAssertTrue(recorder.requests.isEmpty)
            XCTAssertFalse(service.hasAccess)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testRejectedSessionClearsAccessUntilReplaced() async throws {
        for code in [401, 403] {
            let (service, _, _) = makeService { _ in Self.status(code) }
            XCTAssertTrue(service.hasAccess)

            do {
                _ = try await service.fetchUsageMetrics()
                XCTFail("expected notAuthenticated for \(code)")
            } catch ServiceError.notAuthenticated {
                XCTAssertFalse(service.hasAccess)
                XCTAssertTrue(service.hasSessionKey)
            }

            XCTAssertTrue(service.saveSessionKey("sessionKey=sk-ant-replacement"))
            XCTAssertTrue(service.hasAccess)
            XCTAssertNil(service.lastError)
        }
    }

    func testUnauthorizedCreditRequestAlsoRejectsTheSession() async {
        let (service, _, _) = makeService { [apiOrg] request in
            let path = request.url?.path ?? ""
            if path == "/api/organizations" { return Self.ok(Self.organizations([(apiOrg, "Org", ["api"])])) }
            return Self.status(401)
        }

        do {
            _ = try await service.fetchUsageMetrics()
            XCTFail("expected notAuthenticated")
        } catch ServiceError.notAuthenticated {
            XCTAssertFalse(service.hasAccess)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testRateLimitAndOutageSurfaceOnlyTheStatusCodeAndKeepAccess() async {
        for code in [429, 503] {
            let (service, _, _) = makeService { _ in Self.status(code) }

            do {
                _ = try await service.fetchUsageMetrics()
                XCTFail("expected an error for \(code)")
            } catch {
                let text = ServiceSupport.safeErrorMessage(for: error)
                XCTAssertEqual(text, "HTTP \(code)")
                XCTAssertFalse(text.contains("leak"))
                XCTAssertTrue(service.hasAccess)
            }
        }
    }

    func testFormatDriftIsAParsingErrorAndKeepsAccess() async {
        let (service, _, _) = makeService { [apiOrg] request in
            let path = request.url?.path ?? ""
            if path == "/api/organizations" { return Self.ok(Self.organizations([(apiOrg, "Org", ["api"])])) }
            return Self.ok(Data(#"{"shape":"changed"}"#.utf8))
        }

        do {
            _ = try await service.fetchUsageMetrics()
            XCTFail("expected a parsing error")
        } catch ServiceError.parsingError {
            XCTAssertTrue(service.hasAccess)
            XCTAssertNotNil(service.lastError)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testErrorsNeverCarryTheSessionOrProviderBody() async {
        let (service, _, _) = makeService(sessionKey: "sk-ant-sid01-fixture-secret") { request in
            throw ServiceError.apiError(
                "boom \(request.value(forHTTPHeaderField: "Cookie") ?? "") {\"raw\":\"body\"}"
            )
        }

        do {
            _ = try await service.fetchUsageMetrics()
            XCTFail("expected a failure")
        } catch {
            let text = ServiceSupport.safeErrorMessage(for: error)
            XCTAssertFalse(text.contains("fixture-secret"))
            XCTAssertFalse(text.contains("raw"))
            XCTAssertFalse(service.lastError?.localizedDescription.contains("fixture-secret") ?? false)
        }
    }

    func testSessionLivesInTheKeychainNotInTheSharedSettings() async throws {
        let (service, _, _) = makeService(respond: healthy)

        _ = try await service.fetchUsageMetrics()

        let files = try FileManager.default.contentsOfDirectory(atPath: settingsDirectory.path)
        for name in files {
            let text = (try? String(contentsOf: settingsDirectory.appendingPathComponent(name), encoding: .utf8)) ?? ""
            XCTAssertFalse(text.contains("secretvalue"), name)
            XCTAssertFalse(text.contains("187.25"), "billing figures stay in memory: \(name)")
        }
    }

    func testSaveKeepsOnlyTheSessionKeyAndRejectsUnusableInput() {
        let (service, _, keychain) = makeService(sessionKey: nil) { _ in Self.status(500) }

        XCTAssertFalse(service.saveSessionKey("  \n"))
        XCTAssertFalse(service.saveSessionKey("foo=1; bar=2"))
        XCTAssertFalse(service.hasSessionKey)
        XCTAssertTrue(service.saveSessionKey("Cookie: a=1; sessionKey=sk-ant-keep; b=2"))
        XCTAssertEqual(keychain.get(key: ClaudePlatformService.keychainKey), "sk-ant-keep")
    }

    func testRemovingTheSessionClearsAccessAndClassification() async throws {
        let (service, _, _) = makeService(respond: healthy)
        _ = try await service.fetchUsageMetrics()
        XCTAssertNotNil(service.balanceNote)

        service.removeSessionKey()

        XCTAssertFalse(service.hasAccess)
        XCTAssertNil(service.balanceNote)
        XCTAssertNil(service.support)
        XCTAssertNil(ClaudePlatformSupportSetting.load(directory: settingsDirectory))
    }

    // MARK: - Usage observation (polled USD ledger)

    /// Thread-safe holder for the organization a scripted Console answers as.
    private nonisolated final class ActiveOrganization: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: String
        private var spend: String?

        init(_ id: String, spend: String? = #"{"amount":4321}"#) {
            stored = id
            self.spend = spend
        }

        var id: String {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }

        var spendBody: String? {
            get { lock.lock(); defer { lock.unlock() }; return spend }
            set { lock.lock(); spend = newValue; lock.unlock() }
        }
    }

    private func scripted(_ active: ActiveOrganization) -> @Sendable (URLRequest) throws -> ClaudePlatformService.Response {
        { request in
            let path = request.url?.path ?? ""
            if path == "/api/organizations" {
                return Self.ok(Self.organizations([(active.id, "API Org", ["api"])]))
            }
            if path.hasSuffix("/prepaid/credits") { return Self.ok(Self.credits) }
            if path.hasSuffix("/current_spend") {
                guard let body = active.spendBody else { return Self.status(500) }
                return Self.ok(Data(body.utf8))
            }
            return Self.status(404)
        }
    }

    func testNoObservationBeforeAnyPoll() {
        let (service, _, _) = makeService(respond: healthy)

        XCTAssertNil(service.latestUsageObservation)
    }

    func testPublishesMonthToDateSpendAsAUSDObservation() async throws {
        let (service, _, _) = makeService(respond: healthy)

        _ = try await service.fetchUsageMetrics()

        let observation = try XCTUnwrap(service.latestUsageObservation)
        XCTAssertEqual(observation.provider, .claudePlatform)
        XCTAssertEqual(observation.unit, .usd)
        XCTAssertEqual(observation.runningTotal, 43.21, accuracy: 0.0001)
        XCTAssertEqual(observation.observedAt, now)
        XCTAssertNil(observation.authoritativeDailyTotal)
        XCTAssertFalse(observation.startsNewSeries, "the first poll has nothing to be separate from")
    }

    /// The balance is a stock that moves with purchases, grants and expiry, not
    /// spend: it must never become the running counter.
    func testObservationIsTheSpendCounterNeverTheBalance() async throws {
        let (service, _, _) = makeService(respond: healthy)

        _ = try await service.fetchUsageMetrics()

        let observation = try XCTUnwrap(service.latestUsageObservation)
        XCTAssertNotEqual(observation.runningTotal, 187.25, accuracy: 0.0001)
        XCTAssertNotEqual(observation.runningTotal, 200, accuracy: 0.0001)
    }

    func testSpendUnavailableOnASuccessfulPollPublishesNoObservationRatherThanZero() async throws {
        let (service, _, _) = makeService { [apiOrg] request in
            let path = request.url?.path ?? ""
            if path == "/api/organizations" { return Self.ok(Self.organizations([(apiOrg, "Org", ["api"])])) }
            if path.hasSuffix("/prepaid/credits") { return Self.ok(Self.credits) }
            return Self.status(500)
        }

        let metrics = try await service.fetchUsageMetrics()

        XCTAssertTrue(metrics.hasData, "the balance still reports")
        XCTAssertNil(service.latestUsageObservation)
    }

    func testMalformedSpendPublishesNoObservation() async throws {
        for body in [#"{}"#, #"{"amount":"lots"}"#, "not json", #"{"amount":-5}"#] {
            let active = ActiveOrganization(apiOrg, spend: body)
            let (service, _, _) = makeService(respond: scripted(active))

            _ = try await service.fetchUsageMetrics()

            XCTAssertNil(service.latestUsageObservation, body)
        }
    }

    /// A spend report that vanishes must not leave the previous poll's counter
    /// to be recorded a second time.
    func testSpendDisappearingClearsThePreviousObservation() async throws {
        let active = ActiveOrganization(apiOrg)
        let (service, _, _) = makeService(respond: scripted(active))
        _ = try await service.fetchUsageMetrics()
        XCTAssertNotNil(service.latestUsageObservation)

        active.spendBody = nil
        _ = try await service.fetchUsageMetrics()

        XCTAssertNil(service.latestUsageObservation)
    }

    func testAccountsThatCannotBeReadPublishNoObservation() async throws {
        let (chatOnly, _, _) = makeService { _ in
            Self.ok(Self.organizations([("11111111-1111-4111-8111-111111111111", "Chat", ["chat"])]))
        }
        _ = try await chatOnly.fetchUsageMetrics()
        XCTAssertNil(chatOnly.latestUsageObservation)

        let (denied, _, _) = makeService { [apiOrg] request in
            let path = request.url?.path ?? ""
            if path == "/api/organizations" { return Self.ok(Self.organizations([(apiOrg, "Member", ["api"])])) }
            return Self.status(403)
        }
        _ = try await denied.fetchUsageMetrics()
        XCTAssertNil(denied.latestUsageObservation)
    }

    /// Non-USD credits are refused, and the spend counter shares their exponent
    /// and currency, so it must not reach the USD ledger either.
    func testNonUSDAccountIsRefusedAndPublishesNoObservation() async throws {
        let euro = Data("""
        {"amount":18725,"currency":"EUR","balance":{"credits":{"amount_minor":18725,"exponent":2}},
         "promo_tranches":[],"tranches":[]}
        """.utf8)
        let (service, _, _) = makeService { [apiOrg] request in
            let path = request.url?.path ?? ""
            if path == "/api/organizations" { return Self.ok(Self.organizations([(apiOrg, "Org", ["api"])])) }
            if path.hasSuffix("/prepaid/credits") { return Self.ok(euro) }
            return Self.ok(Data(#"{"amount":4321}"#.utf8))
        }

        do {
            _ = try await service.fetchUsageMetrics()
            XCTFail("expected a non-USD refusal")
        } catch {
            XCTAssertNil(service.latestUsageObservation)
        }
    }

    func testFailedPollClearsThePreviousObservation() async throws {
        let active = ActiveOrganization(apiOrg)
        let failing = FailureSwitch()
        let respond = scripted(active)
        let (service, _, _) = makeService { request in
            if failing.isOn { return Self.status(503) }
            return try respond(request)
        }
        _ = try await service.fetchUsageMetrics()
        XCTAssertNotNil(service.latestUsageObservation)

        failing.isOn = true
        _ = try? await service.fetchUsageMetrics()

        XCTAssertNil(service.latestUsageObservation)
    }

    func testSignOutClearsTheObservationAndTheNextPollStartsANewSeries() async throws {
        let active = ActiveOrganization(apiOrg)
        let (service, _, _) = makeService(respond: scripted(active))
        _ = try await service.fetchUsageMetrics()
        XCTAssertNotNil(service.latestUsageObservation)

        service.removeSessionKey()
        XCTAssertNil(service.latestUsageObservation)

        XCTAssertTrue(service.saveSessionKey("sk-ant-sid01-another"))
        _ = try await service.fetchUsageMetrics()
        XCTAssertEqual(service.latestUsageObservation?.startsNewSeries, true)
    }

    func testReplacingTheSessionKeyStartsANewSeries() async throws {
        let active = ActiveOrganization(apiOrg)
        let (service, _, _) = makeService(respond: scripted(active))
        _ = try await service.fetchUsageMetrics()
        XCTAssertEqual(service.latestUsageObservation?.startsNewSeries, false)

        XCTAssertTrue(service.saveSessionKey("sk-ant-sid01-replacement"))
        _ = try await service.fetchUsageMetrics()

        XCTAssertEqual(service.latestUsageObservation?.startsNewSeries, true)
        service.didPersistUsageObservation(try XCTUnwrap(service.latestUsageObservation))
        _ = try await service.fetchUsageMetrics()
        XCTAssertEqual(service.latestUsageObservation?.startsNewSeries, false, "only until the boundary is persisted")
    }

    func testSwitchingOrganizationStartsANewSeriesOnce() async throws {
        let active = ActiveOrganization(apiOrg)
        let (service, _, _) = makeService(respond: scripted(active))
        _ = try await service.fetchUsageMetrics()
        _ = try await service.fetchUsageMetrics()
        XCTAssertEqual(service.latestUsageObservation?.startsNewSeries, false, "same organization")

        active.id = otherOrg
        _ = try await service.fetchUsageMetrics()
        XCTAssertEqual(service.latestUsageObservation?.startsNewSeries, true)

        service.didPersistUsageObservation(try XCTUnwrap(service.latestUsageObservation))
        _ = try await service.fetchUsageMetrics()
        XCTAssertEqual(service.latestUsageObservation?.startsNewSeries, false)
    }

    /// A flagged reading the ledger never stored (failed save, rejected
    /// timestamp) must not use up the boundary: the next poll would difference
    /// the new account's counter against the old account's baseline.
    func testUnpersistedBoundaryStaysPendingAndBooksNoCrossAccountSpend() async throws {
        let active = ActiveOrganization(apiOrg, spend: #"{"amount":10000}"#)
        let (service, _, _) = makeService(respond: scripted(active))
        var ledger = ProviderUsageLedger()
        _ = try await service.fetchUsageMetrics()
        ledger.record(try XCTUnwrap(service.latestUsageObservation))

        active.id = otherOrg
        active.spendBody = #"{"amount":90000}"#
        _ = try await service.fetchUsageMetrics()
        XCTAssertEqual(service.latestUsageObservation?.startsNewSeries, true)
        // Not recorded and not acknowledged: the save failed.

        active.spendBody = #"{"amount":90100}"#
        _ = try await service.fetchUsageMetrics()
        ledger.record(try XCTUnwrap(service.latestUsageObservation))

        XCTAssertEqual(ledger.dailyUSDSeries(for: .claudePlatform), [])
    }

    /// An acknowledgement for a reading that is no longer the published one
    /// must not clear a boundary raised after it.
    func testAcknowledgingAStaleObservationKeepsTheNewBoundary() async throws {
        let active = ActiveOrganization(apiOrg)
        let (service, _, _) = makeService(respond: scripted(active))
        _ = try await service.fetchUsageMetrics()
        let stale = try XCTUnwrap(service.latestUsageObservation)

        XCTAssertTrue(service.saveSessionKey("sk-ant-sid01-replacement"))
        service.didPersistUsageObservation(stale)
        _ = try await service.fetchUsageMetrics()

        XCTAssertEqual(service.latestUsageObservation?.startsNewSeries, true)
    }

    func testRemovingTheKeyMidPollPublishesNothing() async throws {
        let service = makeService { $0.removeSessionKey() }

        do {
            _ = try await service.fetchUsageMetrics()
            XCTFail("a poll for a removed key must not succeed")
        } catch {
            guard case ServiceError.notAuthenticated = error else { return XCTFail("unexpected \(error)") }
        }

        XCTAssertNil(service.latestUsageObservation)
        XCTAssertNil(service.balanceNote)
        XCTAssertNil(service.support)
    }

    /// The first key answers as one organization and its replacement as another:
    /// only the replacement's figures may be published.
    func testReplacingTheKeyMidPollPublishesOnlyTheNewAccount() async throws {
        let service = makeService { XCTAssertTrue($0.saveSessionKey("sk-ant-sid01-replacement")) }

        _ = try await service.fetchUsageMetrics()

        let observation = try XCTUnwrap(service.latestUsageObservation)
        XCTAssertEqual(observation.runningTotal, 2, accuracy: 0.0001)
        XCTAssertTrue(observation.startsNewSeries)
    }

    /// The old key's rejection says nothing about the key that replaced it.
    func testAFailureForAReplacedKeyDoesNotRejectTheNewOne() async throws {
        let service = makeService(oldKeyFails: true) {
            XCTAssertTrue($0.saveSessionKey("sk-ant-sid01-replacement"))
        }

        _ = try await service.fetchUsageMetrics()

        XCTAssertNil(service.lastError)
        XCTAssertTrue(service.hasAccess)
    }

    private final class ServiceBox {
        var service: ClaudePlatformService?
        var pendingChange: ((ClaudePlatformService) -> Void)?

        func applyPendingChange() {
            guard let service, let change = pendingChange else { return }
            pendingChange = nil
            change(service)
        }
    }

    /// A service whose credential is changed by `change` while its first poll is
    /// in flight. The original key spends $1, any other key $2.
    private func makeService(
        oldKeyFails: Bool = false,
        changingKeyMidPoll change: @escaping (ClaudePlatformService) -> Void
    ) -> ClaudePlatformService {
        let keychain = KeychainManager(
            backend: SeededKeychainBackend(),
            currentService: "test.claudeplatform.\(UUID().uuidString)",
            legacyServices: []
        )
        XCTAssertTrue(keychain.save(key: ClaudePlatformService.keychainKey, value: "sk-ant-sid01-original"))
        let box = ServiceBox()
        box.pendingChange = change
        let original = ActiveOrganization(apiOrg, spend: #"{"amount":100}"#)
        let replacement = ActiveOrganization(otherOrg, spend: #"{"amount":200}"#)
        let respondOriginal = scripted(original)
        let respondReplacement = scripted(replacement)
        let now = now
        let service = ClaudePlatformService(
            keychain: keychain,
            fetch: { request in
                let isOriginal = request.value(forHTTPHeaderField: "Cookie")?.contains("original") == true
                await box.applyPendingChange()
                if isOriginal, oldKeyFails { return Self.status(401) }
                return try isOriginal ? respondOriginal(request) : respondReplacement(request)
            },
            settingsDirectory: settingsDirectory,
            now: { now }
        )
        box.service = service
        return service
    }

    /// If the new organization's spend cannot be read, the pending re-baseline
    /// must survive until a poll that does publish a counter.
    func testPendingNewSeriesSurvivesAPollWithoutSpend() async throws {
        let active = ActiveOrganization(apiOrg)
        let (service, _, _) = makeService(respond: scripted(active))
        _ = try await service.fetchUsageMetrics()

        active.id = otherOrg
        active.spendBody = nil
        _ = try await service.fetchUsageMetrics()
        XCTAssertNil(service.latestUsageObservation)

        active.spendBody = #"{"amount":100}"#
        _ = try await service.fetchUsageMetrics()
        XCTAssertEqual(service.latestUsageObservation?.startsNewSeries, true)
    }

    func testObservationCarriesNoOrganizationOrAccountIdentifier() async throws {
        let (service, _, _) = makeService(respond: healthy)
        _ = try await service.fetchUsageMetrics()

        let text = String(describing: try XCTUnwrap(service.latestUsageObservation))

        XCTAssertFalse(text.contains(apiOrg), text)
        XCTAssertFalse(text.contains("API Org"), text)
        XCTAssertFalse(text.contains("secretvalue"), text)
    }

    /// End to end through the ledger: the first poll is only a baseline, later
    /// polls add the counter's growth, an organization switch adds nothing, and
    /// nothing in the serialized ledger names the organization.
    func testPolledObservationsFeedTheLedgerWithoutBackfillOrCrossAccountDeltas() async throws {
        let active = ActiveOrganization(apiOrg, spend: #"{"amount":10000}"#)
        let (service, _, _) = makeService(respond: scripted(active))
        var ledger = ProviderUsageLedger()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current

        _ = try await service.fetchUsageMetrics()
        ledger.record(try XCTUnwrap(service.latestUsageObservation), calendar: calendar)
        XCTAssertEqual(ledger.dailyUSDSeries(for: .claudePlatform), [], "a $100 counter is not one day of spend")

        active.spendBody = #"{"amount":10250}"#
        _ = try await service.fetchUsageMetrics()
        ledger.record(try XCTUnwrap(service.latestUsageObservation), calendar: calendar)
        XCTAssertEqual(ledger.dailyUSDSeries(for: .claudePlatform).first?.amount ?? 0, 2.5, accuracy: 0.0001)

        active.id = otherOrg
        active.spendBody = #"{"amount":999900}"#
        _ = try await service.fetchUsageMetrics()
        ledger.record(try XCTUnwrap(service.latestUsageObservation), calendar: calendar)
        XCTAssertEqual(ledger.dailyUSDSeries(for: .claudePlatform).first?.amount ?? 0, 2.5, accuracy: 0.0001)

        let encoded = try JSONEncoder().encode(ledger)
        let text = String(decoding: encoded, as: UTF8.self)
        XCTAssertFalse(text.contains(apiOrg))
        XCTAssertFalse(text.contains(otherOrg))
        XCTAssertFalse(text.contains("API Org"))
    }

    private nonisolated final class FailureSwitch: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isOn: Bool {
            get { lock.lock(); defer { lock.unlock() }; return value }
            set { lock.lock(); value = newValue; lock.unlock() }
        }
    }

    func testExpiryTextIsTheUTCCalendarDate() {
        let date = ISO8601DateFormatter().date(from: "2026-10-28T00:00:00Z") ?? Date()
        XCTAssertEqual(ClaudePlatformService.expiryText(date), "Oct 28 (UTC)")
    }
}
