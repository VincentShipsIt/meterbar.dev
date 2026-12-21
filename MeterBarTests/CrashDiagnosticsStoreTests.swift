import Foundation
import XCTest
@testable import MeterBar

final class CrashDiagnosticsStoreTests: XCTestCase {
    // MARK: Internal

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CrashDiagnosticsStore-\(UUID().uuidString)", isDirectory: true)
        clock = ClockBox()
    }

    override func tearDownWithError() throws {
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
        directory = nil
        try super.tearDownWithError()
    }

    func testStoredPayloadRoundTripsByteForByte() {
        let store = makeStore(maxPayloadBytes: 64 * 1024)
        let payload = CrashDiagnosticsFixtures.crashPayload()

        let result = store.ingest([payload])

        XCTAssertEqual(result.stored, 1)
        XCTAssertEqual(store.load().map(\.data), [payload])
        XCTAssertEqual(store.load().first?.receivedAt, clock.value)
    }

    func testKeepsOnlyTheLatestPayloadsNewestFirst() {
        let store = makeStore(maxPayloads: 3)

        for marker in 1 ... 5 {
            store.ingest([CrashDiagnosticsFixtures.smallPayload(marker: marker)])
            clock.tick()
        }

        let kept = store.load().compactMap { String(bytes: $0.data, encoding: .utf8) }
        XCTAssertEqual(kept.count, 3)
        XCTAssertTrue(kept[0].contains("\"signal\":5"))
        XCTAssertTrue(kept[1].contains("\"signal\":4"))
        XCTAssertTrue(kept[2].contains("\"signal\":3"))
        XCTAssertEqual(store.count, 3)
    }

    func testOneBatchLargerThanTheLimitIsPrunedToo() {
        let store = makeStore(maxPayloads: 2)

        store.ingest((1 ... 6).map { CrashDiagnosticsFixtures.smallPayload(marker: $0) })

        XCTAssertEqual(store.count, 2)
        XCTAssertEqual(try? FileManager.default.contentsOfDirectory(atPath: directory.path).count, 2)
    }

    func testRedeliveringTheSamePayloadStoresItOnce() {
        let store = makeStore()
        let payload = CrashDiagnosticsFixtures.smallPayload(marker: 7)

        XCTAssertEqual(store.ingest([payload]).stored, 1)
        clock.tick()
        let again = store.ingest([payload, payload])

        XCTAssertEqual(again.stored, 0)
        XCTAssertEqual(again.duplicates, 2)
        XCTAssertEqual(store.count, 1)
    }

    func testPayloadsThatAreNotJSONObjectsAreRejected() {
        let store = makeStore()

        let result = store.ingest([Data("not json".utf8), Data("[1,2]".utf8), Data()])

        XCTAssertEqual(result.stored, 0)
        XCTAssertEqual(result.rejected, 3)
        XCTAssertEqual(store.count, 0)
    }

    func testOversizedPayloadKeepsItsMetadataByDroppingTheCallStacks() throws {
        let store = makeStore(maxPayloadBytes: 4096)
        let huge = CrashDiagnosticsFixtures.hugeCallStackPayload(frames: 500)
        XCTAssertGreaterThan(huge.count, 4096)

        let result = store.ingest([huge])

        XCTAssertEqual(result.stored, 1)
        XCTAssertEqual(result.trimmed, 1)
        let stored = try XCTUnwrap(store.load().first).data
        XCTAssertLessThanOrEqual(stored.count, 4096)
        let text = try XCTUnwrap(String(bytes: stored, encoding: .utf8))
        XCTAssertTrue(text.contains("9.1 sec"), "the hang duration is the point of the payload")
        XCTAssertTrue(text.contains("omitted"))
    }

    func testPayloadThatStaysOversizedAfterTrimmingIsSkipped() {
        let store = makeStore(maxPayloadBytes: 256)
        let bulk = String(repeating: "x", count: 1024)
        let payload = Data(#"{"crashDiagnostics":[{"diagnosticMetaData":{"terminationReason":"\#(bulk)"}}]}"#.utf8)

        let result = store.ingest([payload])

        XCTAssertEqual(result.stored, 0)
        XCTAssertEqual(result.oversized, 1)
        XCTAssertEqual(store.count, 0)
    }

    func testFilesAreOwnerOnlyInAnOwnerOnlyDirectory() throws {
        let store = makeStore()
        store.ingest([CrashDiagnosticsFixtures.smallPayload(marker: 1)])

        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: directory.path).first)
        let fileMode = try FileManager.default.attributesOfItem(
            atPath: directory.appendingPathComponent(file).path
        )[.posixPermissions] as? Int
        let directoryMode = try FileManager.default.attributesOfItem(
            atPath: directory.path
        )[.posixPermissions] as? Int

        XCTAssertEqual(fileMode, 0o600)
        XCTAssertEqual(directoryMode, 0o700)
    }

    func testClearRemovesEveryStoredPayloadAndNothingElse() throws {
        let store = makeStore()
        store.ingest([
            CrashDiagnosticsFixtures.smallPayload(marker: 1),
            CrashDiagnosticsFixtures.smallPayload(marker: 2),
        ])
        let bystander = directory.appendingPathComponent("notes.txt")
        try Data("keep".utf8).write(to: bystander)

        store.clear()

        XCTAssertEqual(store.count, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: bystander.path))
    }

    func testMissingDirectoryReadsAsEmpty() {
        let store = makeStore()

        XCTAssertEqual(store.count, 0)
        XCTAssertTrue(store.load().isEmpty)
        store.clear()
    }

    func testIngestToAnUnwritableLocationDoesNotCrashAndStoresNothing() throws {
        let blocker = directory.deletingLastPathComponent().appendingPathComponent("blocker-\(UUID().uuidString)")
        try Data().write(to: blocker)
        defer { try? FileManager.default.removeItem(at: blocker) }
        let store = CrashDiagnosticsStore(directory: blocker.appendingPathComponent("sub"))

        let result = store.ingest([CrashDiagnosticsFixtures.smallPayload(marker: 1)])

        XCTAssertEqual(result.stored, 0)
        XCTAssertEqual(result.failed, 1)
        XCTAssertEqual(result.failureReasons.count, 1)
        for reason in result.failureReasons {
            for path in [blocker.path, blocker.deletingLastPathComponent().path, NSHomeDirectory(), "/Users/"] {
                XCTAssertFalse(reason.contains(path), "a failure reason must not carry a path: \(reason)")
            }
        }
    }

    func testRetentionFollowsArrivalOrderEvenWhenTheClockMovesBackwards() {
        let store = makeStore(maxPayloads: 2)
        clock.value = Date(timeIntervalSince1970: 2_000_000_000)
        store.ingest([CrashDiagnosticsFixtures.smallPayload(marker: 1)])

        clock.value = Date(timeIntervalSince1970: 1_000_000_000)
        store.ingest([CrashDiagnosticsFixtures.smallPayload(marker: 2)])
        store.ingest([CrashDiagnosticsFixtures.smallPayload(marker: 3)])

        let kept = store.load().compactMap { String(bytes: $0.data, encoding: .utf8) }
        XCTAssertEqual(kept.count, 2)
        XCTAssertTrue(kept[0].contains("\"signal\":3"), "the newest arrival leads")
        XCTAssertTrue(kept[1].contains("\"signal\":2"), "the oldest arrival is pruned, not the far-future stamp")
    }

    func testUnreadableOrOversizedFilesOnDiskAreIgnoredWhenLoading() throws {
        let store = makeStore(maxPayloadBytes: 1024)
        store.ingest([CrashDiagnosticsFixtures.smallPayload(marker: 1)])
        let planted = directory.appendingPathComponent("payload-9999999999999-9999999999999-deadbeefdeadbeef.json")
        try Data(repeating: 0x20, count: 4096).write(to: planted)

        XCTAssertEqual(store.load().count, 1, "a file past the size cap is not a payload this store wrote")
    }

    // MARK: Private

    /// A mutable test clock the store reads through an `@Sendable` closure.
    private final class ClockBox: @unchecked Sendable {
        var value = Date(timeIntervalSince1970: 1_780_000_000)

        func tick() { value = value.addingTimeInterval(60) }
    }

    private var directory: URL!
    private var clock = ClockBox()

    private func makeStore(maxPayloads: Int = 3, maxPayloadBytes: Int = 4096) -> CrashDiagnosticsStore {
        let clock = clock
        return CrashDiagnosticsStore(
            directory: directory,
            limits: .init(maxPayloads: maxPayloads, maxPayloadBytes: maxPayloadBytes),
            now: { clock.value }
        )
    }
}
