import XCTest
@testable import MeterBar

@MainActor
final class BriefAccessCacheTests: XCTestCase {
    func testAnswerIsReusedWithinTheLifetime() {
        var clock = Date(timeIntervalSince1970: 1_000)
        let cache = BriefAccessCache(lifetime: 5) { clock }
        var probes = 0

        XCTAssertTrue(cache.value { probes += 1; return true })
        clock = clock.addingTimeInterval(4)
        XCTAssertTrue(cache.value { probes += 1; return false })

        XCTAssertEqual(probes, 1, "a fresh answer must not stat the file system again")
    }

    func testAnswerIsProbedAgainOnceTheLifetimeElapses() {
        var clock = Date(timeIntervalSince1970: 1_000)
        let cache = BriefAccessCache(lifetime: 5) { clock }

        XCTAssertFalse(cache.value { false })
        clock = clock.addingTimeInterval(5)

        XCTAssertTrue(cache.value { true }, "an install is noticed after the lifetime")
    }

    func testInvalidateForcesANewProbe() {
        let clock = Date(timeIntervalSince1970: 1_000)
        let cache = BriefAccessCache(lifetime: 5) { clock }

        XCTAssertFalse(cache.value { false })
        cache.invalidate()

        XCTAssertTrue(cache.value { true })
    }

    func testClockMovingBackwardsDoesNotServeAStaleAnswer() {
        var clock = Date(timeIntervalSince1970: 1_000)
        let cache = BriefAccessCache(lifetime: 5) { clock }

        XCTAssertFalse(cache.value { false })
        clock = clock.addingTimeInterval(-60)

        XCTAssertTrue(cache.value { true })
    }

    func testKeyedCacheIsolatesEntriesAndSupportsPerKeyInvalidation() {
        var clock = Date(timeIntervalSince1970: 1_000)
        let cache = KeyedBriefAccessCache<UUID>(lifetime: 5) { clock }
        let first = UUID()
        let second = UUID()
        var firstProbes = 0
        var secondProbes = 0

        XCTAssertTrue(cache.value(for: first) { firstProbes += 1; return true })
        XCTAssertFalse(cache.value(for: second) { secondProbes += 1; return false })

        clock = clock.addingTimeInterval(3)
        XCTAssertTrue(cache.value(for: first) { firstProbes += 1; return false })
        XCTAssertFalse(cache.value(for: second) { secondProbes += 1; return true })
        XCTAssertEqual(firstProbes, 1)
        XCTAssertEqual(secondProbes, 1)

        cache.invalidate(for: first)
        XCTAssertFalse(cache.value(for: first) { firstProbes += 1; return false })
        XCTAssertFalse(cache.value(for: second) { secondProbes += 1; return true })
        XCTAssertEqual(firstProbes, 2)
        XCTAssertEqual(secondProbes, 1)
    }
}
