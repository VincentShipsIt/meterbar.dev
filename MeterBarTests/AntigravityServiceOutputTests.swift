import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// Classifying output around the JSON, sign-in wording and status fields.
final class AntigravityServiceOutputTests: AntigravityServiceTestCase {
    // MARK: Output around the JSON and sign-in wording

    func testBannerLinesBeforeTheJSONStillMapTheWindows() async throws {
        let harness = Harness(now: origin)
        let quota = harness.quota()
        var stdout = Data("Update available: agy 1.2.0\n[info] loading {profile}\n".utf8)
        stdout.append(quota.stdout)
        harness.enqueue(AntigravityProcessOutput(termination: .exited(0), stdout: stdout, stderr: Data()))

        let metrics = try await harness.service.fetchUsageMetrics()

        XCTAssertEqual(metrics.sessionLimit?.used ?? -1, 25, accuracy: 0.001)
        XCTAssertNil(harness.service.statusNote)
    }

    func testJSONAfterASignInBannerIsDriftNotASignInComplaint() async {
        let harness = Harness(now: origin)
        harness.enqueue(AntigravityProcessOutput(
            termination: .exited(0),
            stdout: Data("Please sign in for more quota.\n{\"hello\":1}\n".utf8),
            stderr: Data()
        ))

        do {
            _ = try await harness.service.fetchUsageMetrics()
            XCTFail("expected a parsing error")
        } catch {
            guard case ServiceError.parsingError = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(harness.service.statusNote, AntigravityCopy.unreadable)
    }

    func testMentioningASignedInSessionIsNotASignInComplaint() async {
        let messages = [
            "Signed in. error: quota backend unavailable",
            "Authenticated session established; request failed",
            "error: could not write the login keychain cache",
            "authentication service latency is high"
        ]
        for message in messages {
            let failed = Harness(now: origin)
            failed.enqueue(AntigravityProcessOutput(
                termination: .exited(1),
                stdout: Data(),
                stderr: Data(message.utf8)
            ))
            do {
                _ = try await failed.service.fetchUsageMetrics()
                XCTFail("expected a failure")
            } catch {
                assertAPIError(error, "Request failed")
            }
            XCTAssertNil(failed.service.statusNote, message)

            let plain = Harness(now: origin)
            plain.enqueue(AntigravityProcessOutput(
                termination: .exited(0),
                stdout: Data(message.utf8),
                stderr: Data()
            ))
            do {
                _ = try await plain.service.fetchUsageMetrics()
                XCTFail("expected a parsing error")
            } catch {
                guard case ServiceError.parsingError = error else { return XCTFail("\(error)") }
            }
            XCTAssertEqual(plain.service.statusNote, AntigravityCopy.unreadable, message)
        }
    }

    func testRealSignInComplaintsAreStillRecognized() async {
        let messages = [
            "Error: not signed in.",
            "You are not logged in.",
            "Please sign in to continue.",
            "Run `agy` to log in.",
            "Please login first",
            "error: authentication required",
            "Authentication failed",
            "request failed: 401 Unauthorized",
            "UNAUTHENTICATED"
        ]
        for message in messages {
            let harness = Harness(now: origin)
            harness.enqueue(AntigravityProcessOutput(
                termination: .exited(1),
                stdout: Data(),
                stderr: Data(message.utf8)
            ))
            do {
                _ = try await harness.service.fetchUsageMetrics()
                XCTFail("expected notAuthenticated")
            } catch {
                guard case ServiceError.notAuthenticated = error else {
                    XCTFail("\(message): \(error)")
                    continue
                }
            }
            XCTAssertEqual(harness.service.statusNote, AntigravityCopy.notSignedIn, message)
        }
    }

    func testASignedOutAnswerReportedThroughTheStatusFieldIsNotSignedIn() async {
        for code in [Int32(0), 1] {
            let harness = Harness(now: origin)
            harness.enqueue(AntigravityProcessOutput(
                termination: .exited(code),
                stdout: Data(Harness.signedOutDocument(response: "You are not signed in. Run agy to log in.").utf8),
                stderr: Data()
            ))

            do {
                _ = try await harness.service.fetchUsageMetrics()
                XCTFail("expected notAuthenticated (exit \(code))")
            } catch {
                guard case ServiceError.notAuthenticated = error else { return XCTFail("\(code): \(error)") }
                assertNoSecrets(in: [error.localizedDescription, String(describing: error)])
            }
            XCTAssertEqual(harness.service.statusNote, AntigravityCopy.notSignedIn, "exit \(code)")
        }
    }

    func testASignedOutStatusWithoutWordsIsStillNotSignedIn() async {
        for status in ["SIGNED_OUT", "UNAUTHENTICATED", "unauthorized"] {
            let harness = Harness(now: origin)
            harness.enqueue(AntigravityProcessOutput(
                termination: .exited(0),
                stdout: Data(Harness.signedOutDocument(status: status, response: "").utf8),
                stderr: Data()
            ))

            do {
                _ = try await harness.service.fetchUsageMetrics()
                XCTFail("expected notAuthenticated for \(status)")
            } catch {
                guard case ServiceError.notAuthenticated = error else { return XCTFail("\(status): \(error)") }
            }
            XCTAssertEqual(harness.service.statusNote, AntigravityCopy.notSignedIn, status)
        }
    }

    func testAnotherNonSuccessStatusIsAGenericFailureNotDrift() async {
        let harness = Harness(now: origin)
        harness.enqueue(AntigravityProcessOutput(
            termination: .exited(0),
            stdout: Data(Harness.signedOutDocument(status: "ERROR", response: "backend unavailable \(Harness.secret)").utf8),
            stderr: Data()
        ))

        do {
            _ = try await harness.service.fetchUsageMetrics()
            XCTFail("expected a failure")
        } catch {
            assertAPIError(error, "Request failed")
            assertNoSecrets(in: [error.localizedDescription, String(describing: error)])
        }
        XCTAssertNil(harness.service.statusNote)
        assertNoSecrets(in: [harness.service.statusNote])
    }

    func testASuccessStatusWithoutQuotaIsStillDrift() async {
        let harness = Harness(now: origin)
        harness.enqueue(AntigravityProcessOutput(
            termination: .exited(0),
            stdout: Data(Harness.signedOutDocument(status: "SUCCESS", response: "You are not signed in.").utf8),
            stderr: Data()
        ))

        do {
            _ = try await harness.service.fetchUsageMetrics()
            XCTFail("expected a parsing error")
        } catch {
            guard case ServiceError.parsingError = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(harness.service.statusNote, AntigravityCopy.unreadable)
    }

    func testASignInComplaintCutMidCharacterByTheCaptureLimitIsStillRead() async {
        // The classifier reads the first 4,096 bytes. Land a two-byte
        // character across that edge: strict UTF-8 decoding of the slice
        // would fail and throw the whole complaint away.
        let complaint = "Error: not signed in. "
        let filler = String(repeating: "x", count: 4_096 - complaint.utf8.count - 1)
        let stdout = Data((complaint + filler + "é tail").utf8)
        XCTAssertNil(String(bytes: stdout.prefix(4_096), encoding: .utf8), "the slice must end inside a character")

        let harness = Harness(now: origin)
        harness.enqueue(AntigravityProcessOutput(termination: .exited(1), stdout: stdout, stderr: Data()))

        do {
            _ = try await harness.service.fetchUsageMetrics()
            XCTFail("expected notAuthenticated")
        } catch {
            guard case ServiceError.notAuthenticated = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(harness.service.statusNote, AntigravityCopy.notSignedIn)
    }

    func testAnInvalidByteInStderrDoesNotHideAComplaintAroundIt() async {
        let harness = Harness(now: origin)
        var stderr = Data("warning: ".utf8)
        stderr.append(0xFF)
        stderr.append(Data(" not signed in".utf8))
        harness.enqueue(AntigravityProcessOutput(termination: .exited(1), stdout: Data(), stderr: stderr))

        do {
            _ = try await harness.service.fetchUsageMetrics()
            XCTFail("expected notAuthenticated")
        } catch {
            guard case ServiceError.notAuthenticated = error else { return XCTFail("\(error)") }
        }
    }
}
