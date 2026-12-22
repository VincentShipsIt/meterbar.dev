import Foundation
import XCTest
@testable import MeterBar

// MARK: - CrashDiagnosticsControllerTests

@MainActor
final class CrashDiagnosticsControllerTests: XCTestCase {
    // MARK: Internal

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CrashDiagnosticsController-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
        directory = nil
        try super.tearDownWithError()
    }

    // MARK: Subscription

    func testStartSubscribesOnceAndStopUnsubscribes() {
        let source = FakeSource()
        let controller = makeController(source: source)

        controller.start()
        controller.start()
        XCTAssertEqual(source.startCount, 1)

        controller.stop()
        XCTAssertEqual(source.stopCount, 1)
    }

    func testPayloadsDeliveredByTheSourceAreStoredAndCounted() async throws {
        let source = FakeSource()
        let controller = makeController(source: source)
        controller.start()
        XCTAssertEqual(controller.payloadCount, 0)

        source.emit([CrashDiagnosticsFixtures.crashPayload()])
        try await waitUntil { controller.payloadCount == 1 }

        XCTAssertEqual(controller.payloadCount, 1)
        XCTAssertNotNil(controller.lastReceivedAt)
    }

    func testStoredCountIsAvailableBeforeAnyDelivery() {
        let first = makeController()
        first.receive([CrashDiagnosticsFixtures.smallPayload(marker: 1)])

        let relaunched = makeController()

        XCTAssertEqual(relaunched.payloadCount, 1)
    }

    // MARK: Copy

    func testCopyPutsAScrubbedReportOnThePasteboard() throws {
        let pasteboard = FakePasteboard()
        let controller = makeController(pasteboard: pasteboard)
        controller.receive([CrashDiagnosticsFixtures.crashPayload()])

        let outcome = controller.copyReport()

        XCTAssertEqual(outcome, .copied(payloads: 1))
        let report = try XCTUnwrap(pasteboard.contents.last)
        XCTAssertTrue(report.contains("MeterBar diagnostics"))
        XCTAssertTrue(report.contains("1.9.0 (412)"))
        XCTAssertTrue(report.contains("Segmentation fault: 11"))
        for leak in [
            "janedoe",
            "Jane Marie Doe",
            "Janes-MacBook",
            CrashDiagnosticsFixtures.email,
            CrashDiagnosticsFixtures.anthropicKey,
            CrashDiagnosticsFixtures.githubToken,
        ] {
            XCTAssertFalse(report.contains(leak), "the pasteboard must never hold: \(leak)")
        }
    }

    func testCopyReportsFailureWhenThePasteboardRefusesTheText() {
        let pasteboard = FakePasteboard()
        pasteboard.accepts = false
        let controller = makeController(pasteboard: pasteboard)
        controller.receive([CrashDiagnosticsFixtures.smallPayload(marker: 1)])

        let outcome = controller.copyReport()

        XCTAssertEqual(outcome, .pasteboardRefused)
        XCTAssertNotEqual(
            CrashDiagnosticsSettingsPresentation.feedback(for: outcome),
            CrashDiagnosticsSettingsPresentation.feedback(for: .copied(payloads: 1)),
            "a refused write must not say Copied"
        )
    }

    func testCopyWithNothingStoredLeavesThePasteboardAlone() {
        let pasteboard = FakePasteboard()
        let controller = makeController(pasteboard: pasteboard)

        XCTAssertEqual(controller.copyReport(), .nothingToCopy)
        XCTAssertTrue(pasteboard.contents.isEmpty)
    }

    func testReportStaysUnderTheIssueBodyLimitAndSaysWhatItLeftOut() throws {
        let pasteboard = FakePasteboard()
        let controller = makeController(pasteboard: pasteboard, maxPayloads: 10)
        let filler = String(repeating: "frame of a long call stack. ", count: 400)
        let payloads = (1 ... 6).map { marker in
            Data(#"{"hangDiagnostics":[{"diagnosticMetaData":{"marker":\#(marker),"note":"\#(filler)"}}]}"#.utf8)
        }
        controller.receive(payloads)

        XCTAssertEqual(controller.copyReport(), .copied(payloads: 6))

        let report = try XCTUnwrap(pasteboard.contents.last)
        XCTAssertLessThanOrEqual(report.count, CrashDiagnosticsReport.maximumCharacters)
        XCTAssertTrue(report.contains("older payload"), "a truncated report must say so")
    }

    func testASinglePayloadPastTheBudgetIsTruncatedNotIncludedWhole() throws {
        let filler = String(repeating: "frame of a long call stack. ", count: 4000)
        let huge = Data(#"{"hangDiagnostics":[{"diagnosticMetaData":{"note":"\#(filler)"}}]}"#.utf8)
        XCTAssertGreaterThan(huge.count, CrashDiagnosticsReport.maximumCharacters)

        let report = try XCTUnwrap(CrashDiagnosticsReport.make(
            payloads: [StoredDiagnosticPayload(receivedAt: Date(timeIntervalSince1970: 1_780_000_000), data: huge)],
            scrubber: DiagnosticsScrubber(identity: identity),
            environment: .init(
                appVersion: "1.9.0 (412)",
                osVersion: "macOS 26.1",
                now: { Date(timeIntervalSince1970: 0) }
            )
        ))

        XCTAssertLessThanOrEqual(report.count, CrashDiagnosticsReport.maximumCharacters)
        XCTAssertTrue(report.contains("[truncated to fit a GitHub issue]"))
    }

    func testAReportThatExactlyFillsTheBudgetStillEndsInsideIt() throws {
        func report(secondBody: Int) throws -> String {
            let payloads = [29000, secondBody, 29000, 29000].map { size in
                let filler = String(repeating: "ab ", count: size / 3) + String(repeating: ".", count: size % 3)
                return StoredDiagnosticPayload(
                    receivedAt: Date(timeIntervalSince1970: 1_780_000_000),
                    data: Data(#"{"note":"\#(filler)"}"#.utf8)
                )
            }
            return try XCTUnwrap(CrashDiagnosticsReport.make(
                payloads: payloads,
                scrubber: DiagnosticsScrubber(identity: identity),
                environment: .init(appVersion: "1", osVersion: "26", now: { Date(timeIntervalSince1970: 0) })
            ))
        }
        let base = 29000
        let room = try CrashDiagnosticsReport.maximumCharacters - report(secondBody: base).count
        XCTAssertGreaterThan(room, 3)

        for nudge in -3 ... 3 {
            let text = try report(secondBody: base + room + nudge)
            XCTAssertLessThanOrEqual(text.count, CrashDiagnosticsReport.maximumCharacters, "nudge \(nudge)")
        }
    }

    // MARK: Clear

    func testUnreadablePayloadsCanStillBeCleared() throws {
        let controller = makeController()
        controller.receive([CrashDiagnosticsFixtures.smallPayload(marker: 1)])
        let name = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: directory.path).first)
        try Data(repeating: 0x20, count: 65 * 1024).write(to: directory.appendingPathComponent(name))

        let relaunched = makeController()
        XCTAssertEqual(relaunched.payloadCount, 0)
        XCTAssertEqual(relaunched.storedFileCount, 1)

        relaunched.clear()

        XCTAssertEqual(relaunched.storedFileCount, 0)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func testClearEmptiesTheStoreAndTheCount() {
        let controller = makeController()
        controller.receive([
            CrashDiagnosticsFixtures.smallPayload(marker: 1),
            CrashDiagnosticsFixtures.smallPayload(marker: 2),
        ])
        XCTAssertEqual(controller.payloadCount, 2)

        controller.clear()

        XCTAssertEqual(controller.payloadCount, 0)
        XCTAssertNil(controller.lastReceivedAt)
        XCTAssertEqual(controller.copyReport(), .nothingToCopy)
    }

    // MARK: Private

    // MARK: Fakes

    private final class FakeSource: DiagnosticPayloadSource {
        // MARK: Internal

        private(set) var startCount = 0
        private(set) var stopCount = 0

        func start(deliver: @escaping @Sendable ([Data]) -> Void) {
            startCount += 1
            self.deliver = deliver
        }

        func stop() {
            stopCount += 1
            deliver = nil
        }

        func emit(_ payloads: [Data]) { deliver?(payloads) }

        // MARK: Private

        private var deliver: (@Sendable ([Data]) -> Void)?
    }

    private final class FakePasteboard: DiagnosticsPasteboard {
        private(set) var contents: [String] = []
        var accepts = true

        func replaceContents(with string: String) -> Bool {
            guard accepts else {
                return false
            }
            contents.append(string)
            return true
        }
    }

    private var directory: URL!
    private let identity = CrashDiagnosticsFixtures.identity

    private func makeController(
        source: FakeSource = FakeSource(),
        pasteboard: FakePasteboard = FakePasteboard(),
        maxPayloads: Int = 5
    ) -> CrashDiagnosticsController {
        CrashDiagnosticsController(
            source: source,
            store: CrashDiagnosticsStore(
                directory: directory,
                limits: .init(maxPayloads: maxPayloads, maxPayloadBytes: 64 * 1024)
            ),
            pasteboard: pasteboard,
            scrubber: DiagnosticsScrubber(identity: identity),
            environment: .init(
                appVersion: "1.9.0 (412)",
                osVersion: "macOS 26.1",
                now: { Date(timeIntervalSince1970: 1_780_000_000) }
            )
        )
    }

    // MARK: Helpers

    private func waitUntil(timeout: TimeInterval = 2, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

// MARK: - CrashDiagnosticsSettingsPresentationTests

final class CrashDiagnosticsSettingsPresentationTests: XCTestCase {
    func testCopyNeedsAUsablePayloadAndClearNeedsAnyStoredFile() {
        let empty = CrashDiagnosticsSettingsPresentation(payloadCount: 0, storedFileCount: 0)
        XCTAssertFalse(empty.canCopy)
        XCTAssertFalse(empty.canClear)

        let unreadable = CrashDiagnosticsSettingsPresentation(payloadCount: 0, storedFileCount: 1)
        XCTAssertFalse(unreadable.canCopy)
        XCTAssertTrue(unreadable.canClear)

        let usable = CrashDiagnosticsSettingsPresentation(payloadCount: 1, storedFileCount: 1)
        XCTAssertTrue(usable.canCopy)
        XCTAssertTrue(usable.canClear)
    }

    func testFeedbackFollowsTheLastCopyOutcome() {
        XCTAssertNil(CrashDiagnosticsSettingsPresentation.feedback(for: nil))
        XCTAssertEqual(
            CrashDiagnosticsSettingsPresentation.feedback(for: .copied(payloads: 2)),
            String(localized: "settings.diagnostics.copied", defaultValue: "Copied. Review it before posting.")
        )
        XCTAssertEqual(
            CrashDiagnosticsSettingsPresentation.feedback(for: .nothingToCopy),
            String(localized: "settings.diagnostics.nothing", defaultValue: "Nothing to copy yet.")
        )
        XCTAssertEqual(
            CrashDiagnosticsSettingsPresentation.feedback(for: .pasteboardRefused),
            String(
                localized: "settings.diagnostics.copyFailed",
                defaultValue: "Could not copy to the clipboard. Try again."
            )
        )
    }
}
