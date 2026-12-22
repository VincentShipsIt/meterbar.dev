import Foundation
import XCTest
@testable import MeterBar

final class CrashDiagnosticsScrubberTests: XCTestCase {
    // MARK: Internal

    func testHomePathsLoseTheirUsername() {
        let report = scrubbedCrashReport()

        XCTAssertFalse(report.contains("janedoe"), "the username must not survive anywhere")
        XCTAssertFalse(report.contains("someone-else"), "any /Users/<name> is a username, not only the current one")
        XCTAssertTrue(report.contains("~/Library/Application Support/MeterBar/cost-scan-claude.json"))
    }

    func testRealNameAndHostnamesAreRemoved() {
        let report = scrubbedCrashReport()

        XCTAssertFalse(report.contains("Jane Marie Doe"))
        XCTAssertFalse(report.localizedCaseInsensitiveContains("janes-macbook-pro"))
        XCTAssertFalse(report.contains("devbox-17"), "a Bonjour name is a hostname even when it is not this Mac's")
        XCTAssertTrue(report.contains("<host>"))
    }

    func testEmailAddressesAreRemoved() {
        let report = scrubbedCrashReport()

        XCTAssertFalse(report.contains(CrashDiagnosticsFixtures.email))
        XCTAssertFalse(report.contains("@example.com"))
        XCTAssertTrue(report.contains("<email>"))
    }

    func testCredentialLikeStringsAreRemoved() {
        let report = scrubbedCrashReport()

        for secret in [
            CrashDiagnosticsFixtures.anthropicKey,
            CrashDiagnosticsFixtures.githubToken,
            CrashDiagnosticsFixtures.bearer,
            CrashDiagnosticsFixtures.jwt,
            CrashDiagnosticsFixtures.blob,
            "8f14e45fceea167a5a36dedd4bea2543e4b7a1c9d0f3b2a6c5d8e7f9a0b1c2d",
            "hunter2-not-a-real-key",
            "correct-horse-battery",
            "sk-ant-sid01-abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGH",
        ] {
            XCTAssertFalse(report.contains(secret), "leaked: \(secret.prefix(16))…")
        }
        XCTAssertTrue(report.contains("<redacted>"))
    }

    /// The point of collecting diagnostics: scrubbing must not eat the fields
    /// a maintainer reads to find the bug.
    func testDiagnosticFieldsSurviveScrubbing() {
        let report = scrubbedCrashReport()

        for kept in [
            "\"appVersion\" : \"1.9.0\"",
            "\"appBuildVersion\" : \"412\"",
            "\"bundleIdentifier\" : \"dev.meterbar.app\"",
            "\"deviceType\" : \"Mac15,6\"",
            "macOS 26.1 (25B78)",
            "Segmentation fault: 11",
            "\"binaryName\" : \"MeterBar\"",
            "\"hangDuration\" : \"4.2 sec\"",
            CrashDiagnosticsFixtures.uuid,
            "4300000000",
            "123456",
        ] {
            XCTAssertTrue(report.contains(kept), "scrubbing removed a field the report needs: \(kept)")
        }
    }

    func testScrubbedPayloadIsStillValidJSON() throws {
        let report = scrubbedCrashReport()

        let parsed = try JSONSerialization.jsonObject(with: Data(report.utf8)) as? [String: Any]
        XCTAssertEqual((parsed?["crashDiagnostics"] as? [Any])?.count, 1)
        XCTAssertEqual((parsed?["hangDiagnostics"] as? [Any])?.count, 1)
    }

    func testScrubbingTwiceChangesNothing() {
        let once = scrubbedCrashReport()
        XCTAssertEqual(scrubber.scrubPayload(Data(once.utf8)), once)
    }

    func testPayloadThatIsNotJSONIsStillScrubbedAsText() {
        let raw = "crash at /Users/janedoe/x for \(CrashDiagnosticsFixtures.email) "
            + "token \(CrashDiagnosticsFixtures.githubToken)"

        let scrubbed = scrubber.scrubPayload(Data(raw.utf8))

        XCTAssertFalse(scrubbed.contains("janedoe"))
        XCTAssertFalse(scrubbed.contains(CrashDiagnosticsFixtures.email))
        XCTAssertFalse(scrubbed.contains(CrashDiagnosticsFixtures.githubToken))
    }

    func testObjectKeysAreScrubbedToo() {
        let raw = Data(#"{"/Users/janedoe/secret.txt": {"owner": "jane.doe@example.com"}}"#.utf8)

        let scrubbed = scrubber.scrubPayload(raw)

        XCTAssertFalse(scrubbed.contains("janedoe"))
        XCTAssertFalse(scrubbed.contains("example.com"))
    }

    func testShortOrCommonUserNamesDoNotMangleUnrelatedText() {
        let shortUser = DiagnosticsIdentity(homeDirectory: "/Users/me", userName: "me", fullName: "", hostNames: [""])
        let scrubber = DiagnosticsScrubber(identity: shortUser)

        let scrubbed = scrubber.scrub("memory region for /Users/me/x, /Users/other/y and the meter name")

        XCTAssertEqual(scrubbed, "memory region for ~/x, /Users/<user>/y and the meter name")
    }

    func testAQuotedCredentialWithSpacesIsRedactedWhole() {
        let scrubbed = scrubber.scrub(#"login failed, password: "two words" and "token": "a b c d", passwd=plain1"#)

        XCTAssertFalse(scrubbed.contains("two"))
        XCTAssertFalse(scrubbed.contains("words"))
        XCTAssertFalse(scrubbed.contains("a b c d"))
        XCTAssertFalse(scrubbed.contains("plain1"))
        XCTAssertTrue(scrubbed.contains(#"password: "<redacted>""#))
        XCTAssertEqual(scrubber.scrub(scrubbed), scrubbed, "scrubbing again changes nothing")
    }

    func testEscapedQuotesDoNotEndAQuotedCredential() {
        let cases = [
            #"password: "one \"two words\" remain here" after"#,
            #"password: 'one \'two words\' remain here' after"#,
        ]
        for text in cases {
            let scrubbed = scrubber.scrub(text)
            XCTAssertFalse(scrubbed.contains("words"), scrubbed)
            XCTAssertFalse(scrubbed.contains("remain"), scrubbed)
            XCTAssertTrue(scrubbed.hasSuffix(" after"), scrubbed)
            XCTAssertEqual(scrubber.scrub(scrubbed), scrubbed)
        }
    }

    func testACredentialWhoseQuoteNeverClosesIsRedactedToTheEndOfTheLine() {
        let scrubbed = scrubber.scrub("password: \"two words\\\"\nnext line")

        XCTAssertFalse(scrubbed.contains("two"), scrubbed)
        XCTAssertFalse(scrubbed.contains("words"), scrubbed)
        XCTAssertTrue(scrubbed.hasSuffix("\nnext line"), scrubbed)
    }

    func testAValueUnderACredentialKeyIsRedactedWhateverItLooksLike() throws {
        let payload = #"""
        {"password":"plain words","meta":{"api_key":["short",1234],"Authorization":{"raw":"zig zag"}},
        "signal":11,"note":"kept","session_token":null}
        """#
        let scrubbed = scrubber.scrubPayload(Data(payload.utf8))

        for leak in ["plain", "words", "short", "1234", "zig"] {
            XCTAssertFalse(scrubbed.contains(leak), "leaked \(leak): \(scrubbed)")
        }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(scrubbed.utf8)) as? [String: Any])
        XCTAssertEqual(object["password"] as? String, "<redacted>")
        XCTAssertEqual(object["signal"] as? Int, 11)
        XCTAssertEqual(object["note"] as? String, "kept")
        XCTAssertTrue(object["session_token"] is NSNull)
        XCTAssertEqual(scrubber.scrubPayload(Data(scrubbed.utf8)), scrubbed)
    }

    func testTheHomeDirectoryOnlyMatchesAtAPathBoundary() {
        let jane = DiagnosticsScrubber(identity: DiagnosticsIdentity(
            homeDirectory: "/Users/jane", userName: "jane", fullName: "", hostNames: []
        ))

        XCTAssertEqual(jane.scrub("/Users/janedoe/x"), "/Users/<user>/x")
        XCTAssertEqual(jane.scrub("/Users/jane-doe/x"), "/Users/<user>/x")
        XCTAssertEqual(jane.scrub("/Users/jane.doe/x"), "/Users/<user>/x")
        XCTAssertEqual(jane.scrub("/Users/jane/x"), "~/x")
        XCTAssertEqual(jane.scrub("in \"/Users/jane\""), "in \"~\"")
        XCTAssertEqual(jane.scrub("open /Users/jane."), "open ~.")
    }

    func testHostNamesOnlyMatchWholeWords() {
        let host = DiagnosticsIdentity(homeDirectory: "/Users/zed", userName: "zed", fullName: "", hostNames: ["Mac"])
        let scrubber = DiagnosticsScrubber(identity: host)

        let scrubbed = scrubber.scrub("refreshMacUsage on Mac, then Mac.local and MacBook")

        XCTAssertTrue(scrubbed.contains("refreshMacUsage"), "a host name inside an identifier is not the host")
        XCTAssertTrue(scrubbed.contains("MacBook"))
        XCTAssertTrue(scrubbed.contains("on <host>,"))
    }

    func testUUIDsAndHexAddressesAreNotTreatedAsCredentials() {
        let text = "uuid \(CrashDiagnosticsFixtures.uuid) at 0x00000001a2b3c4d5 offset 4294967296"

        XCTAssertEqual(scrubber.scrub(text), text)
    }

    func testMangledSwiftSymbolsAreNotTreatedAsCredentials() {
        let symbol = "$s8MeterBar22UsageDataManagerV7refreshyyYaKF3Abc0De1Fg2Hi3Jk4Lm5Nn6Op"

        XCTAssertEqual(scrubber.scrub("frame \(symbol)"), "frame \(symbol)")
    }

    func testCurrentIdentityMatchesTheRunningUser() {
        let identity = DiagnosticsIdentity.current

        XCTAssertEqual(identity.homeDirectory, NSHomeDirectory())
        XCTAssertEqual(identity.userName, NSUserName())
        XCTAssertFalse(identity.hostNames.isEmpty)
    }

    // MARK: Private

    private let scrubber = DiagnosticsScrubber(identity: CrashDiagnosticsFixtures.identity)

    private func scrubbedCrashReport() -> String {
        scrubber.scrubPayload(CrashDiagnosticsFixtures.crashPayload())
    }
}
