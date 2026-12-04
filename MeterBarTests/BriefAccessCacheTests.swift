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
}
