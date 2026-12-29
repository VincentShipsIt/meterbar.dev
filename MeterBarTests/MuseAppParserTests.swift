import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// Synthetic payloads in the shape muse.ai's settings page reads. None is a
/// live capture.
final class MuseAppParserTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private let actionID = String(repeating: "a1", count: 21)

    private func reading(_ subscription: String, success: String = "true") throws -> MuseAppParser.Reading {
        let body = """
        0:{"a":"$@1","f":"","q":"","i":false}
        1:{"success":\(success),"subscription":\(subscription)}
        """
        return try MuseAppParser.reading(Data(body.utf8), now: now)
    }

    private func assertDrift(_ subscription: String, line: UInt = #line) {
        XCTAssertThrowsError(try reading(subscription), line: line) { error in
            guard case ServiceError.parsingError = error else {
                return XCTFail("Expected parse drift, got \(error)", line: line)
            }
        }
    }

    // MARK: - Weekly limit

    func testReadsTheWeeklyLimitPlanAndTokensLeft() throws {
        let result = try reading("""
        {"tier":{"name":"Maximum"},
         "usage":{"state":"METERED","percentUsed":3,"resetsAt":1790500000},
         "usageRowValueLabel":"3% used (2.8B tokens left)"}
        """.replacingOccurrences(of: "\n", with: ""))

        let weekly = try XCTUnwrap(result.metrics.weeklyLimit)
        XCTAssertEqual(result.metrics.service, .museApp)
        XCTAssertEqual(weekly.used, 3, accuracy: 0.0001)
        XCTAssertEqual(weekly.total, 100)
        XCTAssertEqual(weekly.resetTime, Date(timeIntervalSince1970: 1_790_500_000))
        XCTAssertEqual(weekly.windowSeconds, 7 * 24 * 3_600)
        XCTAssertEqual(weekly.periodKind, .weekly)
        XCTAssertNil(result.metrics.sessionLimit)
        XCTAssertTrue(result.metrics.additionalLimits.isEmpty)
        XCTAssertEqual(result.support, .readable)
        XCTAssertEqual(result.planName, "Maximum")
        XCTAssertEqual(result.tokensLeft, "2.8B tokens left")
    }

    func testPercentIsClampedAtFullAndZeroIsAReading() throws {
        XCTAssertEqual(try reading(#"{"usage":{"percentUsed":104.5}}"#).metrics.weeklyLimit?.used, 100)
        XCTAssertEqual(try reading(#"{"usage":{"percentUsed":0}}"#).metrics.weeklyLimit?.used, 0)
    }

    func testAnImplausibleResetIsUnknownAndKeepsThePercentage() throws {
        for reset in ["null", "0", "\"soon\"", "1790000000000", "\(1_790_000_000 + 9 * 86_400)"] {
            let weekly = try reading(#"{"usage":{"percentUsed":3,"resetsAt":\#(reset)}}"#).metrics.weeklyLimit
            XCTAssertEqual(weekly?.used, 3, reset)
            XCTAssertNil(weekly?.resetTime, reset)
        }
    }

    // MARK: - No percentage

    func testOnlyANamedStateExplainsAMissingPercentage() throws {
        for (state, support) in [("UNLIMITED", MuseAppAccountSupport.unlimited), ("UNKNOWN", .notReported)] {
            for percent in ["null", "0"] {
                let result = try reading(
                    #"{"usage":{"state":"\#(state)","percentUsed":\#(percent)},"topupBalance":5,"topupTotal":10}"#
                )
                XCTAssertEqual(result.support, support)
                XCTAssertFalse(result.metrics.hasData, "\(state) with \(percent) must not read as 0%")
            }
        }
        assertDrift(#"{"usage":{"state":"METERED"}}"#)
        assertDrift(#"{"usage":{"state":"BRAND_NEW"}}"#)
        assertDrift(#"{"usage":{}}"#)
    }

    func testUnreadableShapesAreDrift() {
        assertDrift(#"{"usage":{"percentUsed":"3"}}"#)
        assertDrift(#"{"usage":{"percentUsed":true}}"#)
        assertDrift(#"{"usage":{"percentUsed":-1}}"#)
        assertDrift(#"{"tier":{"name":"Maximum"}}"#)
        for success in ["false", "1", "\"true\""] {
            XCTAssertThrowsError(try reading(#"{"usage":{"percentUsed":3}}"#, success: success), success)
        }
        for body in ["", "not a payload", "1:{\"success\":true", "<!doctype html><html></html>"] {
            XCTAssertThrowsError(try MuseAppParser.reading(Data(body.utf8), now: now), body)
        }
    }

    // MARK: - Additional tokens

    func testRemainingTopUpIsAnExtraRowWithoutAReset() throws {
        let extra = try XCTUnwrap(
            reading(#"{"usage":{"percentUsed":3},"topupBalance":60,"topupTotal":80}"#).metrics.additionalLimits.first
        )
        XCTAssertEqual(extra.used, 25, accuracy: 0.0001)
        XCTAssertEqual(extra.label, "Additional tokens")
        XCTAssertNil(extra.resetTime)
    }

    func testAnEmptyOrInconsistentTopUpIsNotALimit() throws {
        for (balance, total) in [("0", "80"), ("0", "0"), ("90", "80"), ("null", "80"), ("\"5\"", "80"), ("5", "null")] {
            let metrics = try reading(
                #"{"usage":{"percentUsed":3},"topupBalance":\#(balance),"topupTotal":\#(total)}"#
            ).metrics
            XCTAssertTrue(metrics.additionalLimits.isEmpty, "\(balance)/\(total)")
        }
    }

    func testNoOtherProviderTextReachesTheTokensLeftNote() {
        XCTAssertEqual(MuseAppParser.tokensLeft("3% used (914M tokens left)"), "914M tokens left")
        let others: [Any?] = [
            "3% used", "someone@example.com", "lots of tokens left", "12345 tokens left", "1,234 tokens left", nil, 3,
        ]
        for value in others {
            XCTAssertNil(MuseAppParser.tokensLeft(value))
        }
    }

    // MARK: - Page and chunks

    func testSignedOutPageIsRecognisedPlainAndEscaped() {
        XCTAssertTrue(MuseAppParser.isSignedOut(page: #"{"user":{"kind":"loggedOut"}}"#))
        XCTAssertTrue(MuseAppParser.isSignedOut(page: #"push([1,"{\"user\":{\"kind\":\"loggedOut\"}}"])"#))
        XCTAssertFalse(MuseAppParser.isSignedOut(page: #"{"user":{"kind":"loggedIn"}}"#))
    }

    func testChunkPathsKeepPageOrderWithoutDuplicatesOrOtherHosts() {
        let page = """
        <script src="/_next/static/chunks/b-1.js"></script><script src="/_next/static/immutable/chunks/a~2.js">
        </script><script src="/_next/static/chunks/b-1.js"></script><script src="https://evil.example/x.js"></script>
        """
        XCTAssertEqual(
            MuseAppParser.chunkPaths(in: page),
            ["/_next/static/chunks/b-1.js", "/_next/static/immutable/chunks/a~2.js"]
        )
    }

    func testActionIDIsTheOneNamedForTheSubscription() {
        let other = String(repeating: "f", count: 42)
        let script = #"let a=(0,r.createServerReference)("\#(other)",r.callServer,void 0,r.find,"otherAction"),"#
            + #"b=(0,r.createServerReference)("\#(actionID)",r.callServer,void 0,r.find,"fetchSubscriptionAction")"#
        XCTAssertEqual(MuseAppParser.actionID(in: script), actionID)
        XCTAssertNil(MuseAppParser.actionID(in: #"("\#(other)",r.callServer,"otherAction")"#))
    }

    func testSettingsModuleChunksAreFoundFromTheLazyLoader() {
        // Another settings-like module comes first, and the loader is in a later script.
        let preload = #"e.A(7).then(({AudioSettings:t})=>t);e.A(48213).then(({SettingsDialog:t})=>t);"#
        let loader = #"x={48213,e=>{e.v(t=>Promise.all(["static/chunks/s1.js","static/chunks/s2.js"].map(t=>e.l(t))))}}"#
        var modules = MuseAppParser.SettingsModules()
        modules.scan(preload)
        XCTAssertTrue(modules.chunkPaths.isEmpty)
        modules.scan(loader)
        XCTAssertEqual(
            modules.chunkPaths,
            ["/_next/static/chunks/s1.js", "/_next/static/chunks/s2.js"]
        )
    }

    // MARK: - Pasted cookie

    func testCookieHeaderIsNormalised() {
        XCTAssertEqual(MuseAppCookie.normalized("  Cookie: a=1;b=2 ; \n"), "a=1; b=2")
        XCTAssertEqual(MuseAppCookie.normalized("session=abc=="), "session=abc==")
        XCTAssertEqual(MuseAppCookie.normalized("pref=; session=abc"), "pref=; session=abc")
    }

    func testAnythingThatIsNotACookieHeaderIsRefused() {
        for pasted in [
            "", "   ", "just-a-token", "=value", "name=", "a=1; broken", "a=1\r\nHost: evil.example", "a=\u{e9}",
            "curl -H x=1", "a=" + String(repeating: "x", count: 17_000),
        ] {
            XCTAssertNil(MuseAppCookie.normalized(pasted), pasted.prefix(30).description)
        }
    }
}
