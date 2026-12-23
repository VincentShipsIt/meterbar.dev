import Foundation
@testable import MeterBar
@testable import MeterBarShared
import XCTest

/// When prices are downloaded, and what a bad download may change (#735).
@MainActor
final class ModelPriceStoreTests: XCTestCase {
    /// Answers in order and records the ETag of every request.
    private actor Server {
        private var answers: [Result<ModelPriceResponse, any Error>]
        private(set) var etags: [String?] = []

        init(_ answers: [Result<ModelPriceResponse, any Error>]) {
            self.answers = answers
        }

        func answer(etag: String?) throws -> ModelPriceResponse {
            etags.append(etag)
            return try answers.isEmpty ? .notModified : answers.removeFirst().get()
        }
    }

    /// Holds a download open until the test lets it finish.
    private actor Gate {
        private var isOpen = false
        private var isReached = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private var watching: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            isReached = true
            watching.forEach { $0.resume() }
            watching = []
            if !isOpen { await withCheckedContinuation { waiting.append($0) } }
        }

        func waitUntilReached() async {
            if !isReached { await withCheckedContinuation { watching.append($0) } }
        }

        func open() {
            isOpen = true
            waiting.forEach { $0.resume() }
            waiting = []
        }
    }

    private let day: TimeInterval = 24 * 60 * 60
    /// Late on the bundled day, so a file dated the same day is not in the future.
    private let start = ModelPriceTable.bundled.asOfDate.addingTimeInterval(12 * 60 * 60)
    private var directory = URL(fileURLWithPath: "/dev/null")
    private var suiteName = ""

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelPriceStoreTests-\(UUID().uuidString)", isDirectory: true)
        suiteName = "ModelPriceStoreTests-\(UUID().uuidString)"
        ModelPricing.activate(.bundled)
    }

    override func tearDown() async throws {
        ModelPricing.activate(.bundled)
        UserDefaults().removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    func testAnAcceptedDownloadPricesUsageAndSurvivesARelaunch() async throws {
        let server = Server([.success(.document(try prices(opusInput: 7), etag: "\"v2\""))])
        let store = try makeStore(server)
        XCTAssertTrue(store.isAutomaticUpdateEnabled, "on by default")

        await store.refreshIfDue()
        XCTAssertEqual(opusInputRate, 7)

        ModelPricing.activate(.bundled)
        let relaunched = try makeStore(server, now: start + day)
        XCTAssertEqual(opusInputRate, 7, "the saved copy is used before any request")

        await relaunched.refreshIfDue()
        let etags = await server.etags
        XCTAssertEqual(etags, [nil, "\"v2\""])
        XCTAssertEqual(opusInputRate, 7, "an unchanged file keeps the copy")
    }

    func testAtMostOneRequestADay() async throws {
        let server = Server([])
        let store = try makeStore(server)
        await store.refreshIfDue()
        await store.refreshIfDue()
        try await makeStore(server, now: start + day - 1).refreshIfDue()
        var count = await server.etags.count
        XCTAssertEqual(count, 1)

        try await makeStore(server, now: start + day).refreshIfDue()
        count = await server.etags.count
        XCTAssertEqual(count, 2)

        try await makeStore(server, now: start - day).refreshIfDue()
        count = await server.etags.count
        XCTAssertEqual(count, 3, "a clock set back must not block updates")
    }

    func testTurnedOffMeansNoRequestAndIsRemembered() async throws {
        let server = Server([])
        try makeStore(server).setAutomaticUpdateEnabled(false)

        let store = try makeStore(server)
        XCTAssertFalse(store.isAutomaticUpdateEnabled)
        await store.refreshIfDue()
        let etags = await server.etags
        XCTAssertTrue(etags.isEmpty)
    }

    func testABadDownloadKeepsTheLastValidCopyAndWaitsADay() async throws {
        let first = Server([.success(.document(try prices(opusInput: 7), etag: "\"v2\""))])
        try await makeStore(first).refreshIfDue()

        let bad: [Result<ModelPriceResponse, any Error>] = [
            .failure(URLError(.timedOut)),
            .success(.document(Data("<html>".utf8), etag: "\"x\"")),
            .success(.document(try prices(opusInput: 7) { $0["schemaVersion"] = 2 }, etag: "\"x\"")),
            .success(.document(try prices(opusInput: 7) { $0["asOf"] = "2020-01-01" }, etag: "\"x\"")),
            .success(.document(try prices(opusInput: -1), etag: "\"x\"")),
            .success(.document(try prices(opusInput: 5_000), etag: "\"x\""))
        ]
        let server = Server(bad)
        for attempt in 1...bad.count {
            let store = try makeStore(server, now: start + Double(attempt) * day)
            await store.refreshIfDue()
            await store.refreshIfDue()
            XCTAssertEqual(opusInputRate, 7, "attempt \(attempt)")
        }
        let etags = await server.etags
        XCTAssertEqual(etags, Array(repeating: "\"v2\"", count: bad.count), "one request each, same saved copy")
    }

    func testASavedCopyThatNoLongerValidatesIsReplacedNotRevalidated() async throws {
        // As after an app update that bundles newer prices than the saved ones.
        let cache = ModelPriceCache(fileURL: cacheURL)
        try cache.save(prices(opusInput: 7) { $0["asOf"] = "2020-01-01" }, etag: "\"old\"")
        let server = Server([])

        let store = try makeStore(server)
        XCTAssertEqual(ModelPricing.activeTable, .bundled)
        await store.refreshIfDue()
        let etags = await server.etags
        XCTAssertEqual(etags, [nil])
    }

    /// A scan that starts during a download waits for it. Otherwise the new
    /// prices would arrive halfway through that scan.
    func testASecondCallerWaitsForTheDownloadInProgress() async throws {
        let gate = Gate()
        let body = try prices(opusInput: 7)
        let store = makeStore { _ in
            await gate.wait()
            return .document(body, etag: nil)
        }

        let first = Task { await store.refreshIfDue() }
        await gate.waitUntilReached()
        var secondFinished = false
        let second = Task {
            await store.refreshIfDue()
            secondFinished = true
            return self.opusInputRate
        }
        for _ in 0 ..< 50 { await Task.yield() }
        XCTAssertFalse(secondFinished)

        await gate.open()
        await first.value
        let rate = await second.value
        XCTAssertEqual(rate, 7)
    }

    /// The skipped check is not recorded, so the next scan still makes it.
    func testNoDownloadStartsDuringAScan() async throws {
        let server = Server([.success(.document(try prices(opusInput: 7), etag: nil))])
        let store = try makeStore(server)

        await store.refreshIfDue(unless: { true })
        let during = await server.etags.count
        XCTAssertEqual(during, 0)

        await store.refreshIfDue()
        XCTAssertEqual(opusInputRate, 7)
    }

    func testTurningUpdatesOffDiscardsTheDownloadInProgress() async throws {
        let gate = Gate()
        let body = try prices(opusInput: 7)
        let store = makeStore { _ in
            await gate.wait()
            return .document(body, etag: nil)
        }
        let before = opusInputRate

        let refresh = Task { await store.refreshIfDue() }
        await gate.waitUntilReached()
        store.setAutomaticUpdateEnabled(false)
        await gate.open()
        await refresh.value

        XCTAssertEqual(opusInputRate, before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    /// Prices in use that were not saved would be lost at the next launch,
    /// while the totals they produced stayed.
    func testPricesThatCannotBeSavedAreNotUsed() async throws {
        try Data().write(to: directory)
        let before = opusInputRate
        let store = try makeStore(Server([.success(.document(try prices(opusInput: 7), etag: nil))]))

        await store.refreshIfDue()

        XCTAssertEqual(opusInputRate, before)
    }

    func testWithNowhereToSaveNothingIsDownloaded() async throws {
        let before = opusInputRate
        let server = Server([.success(.document(try prices(opusInput: 7), etag: nil))])
        let date = start
        let store = ModelPriceStore(
            userDefaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)),
            cache: nil,
            fetch: { try await server.answer(etag: $0) },
            now: { date }
        )

        await store.refreshIfDue()

        let requests = await server.etags.count
        XCTAssertEqual(requests, 0)
        XCTAssertEqual(opusInputRate, before)
    }

    func testAnUnreadableCacheFallsBackToTheBundledPrices() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: cacheURL)
        let cache = ModelPriceCache(fileURL: cacheURL)
        XCTAssertFalse(cache.activate(now: start))
        XCTAssertEqual(ModelPricing.activeTable, .bundled)
    }

    // MARK: - Helpers

    private var cacheURL: URL { directory.appendingPathComponent(ModelPriceCache.fileName) }

    private var opusInputRate: Double {
        ModelPricing.resolveClaude(for: "claude-opus-4-8", at: start).pricing.input
    }

    private func makeStore(_ server: Server, now: Date? = nil) throws -> ModelPriceStore {
        let date = now ?? start
        return ModelPriceStore(
            userDefaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)),
            cache: ModelPriceCache(fileURL: cacheURL),
            fetch: { try await server.answer(etag: $0) },
            now: { date }
        )
    }

    private func makeStore(fetch: @escaping ModelPriceStore.Fetch) -> ModelPriceStore {
        let date = start
        return ModelPriceStore(
            userDefaults: UserDefaults(suiteName: suiteName) ?? .standard,
            cache: ModelPriceCache(fileURL: cacheURL),
            fetch: fetch,
            now: { date }
        )
    }

    /// The bundled file with every Opus 4.8 input rate replaced.
    private func prices(
        opusInput: Double,
        edit: (inout [String: Any]) -> Void = { _ in }
    ) throws -> Data {
        var document = try XCTUnwrap(
            JSONSerialization.jsonObject(with: ModelPriceTable.bundledData) as? [String: Any]
        )
        var models = try XCTUnwrap(document["models"] as? [String: Any])
        var model = try XCTUnwrap(models["claude-opus-4-8"] as? [String: Any])
        let entries = try XCTUnwrap(model["entries"] as? [[String: Any]])
        model["entries"] = entries.map { $0.merging(["input": opusInput]) { $1 } }
        models["claude-opus-4-8"] = model
        document["models"] = models
        edit(&document)
        return try JSONSerialization.data(withJSONObject: document)
    }
}
