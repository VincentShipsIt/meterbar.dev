import MeterBarShared
import XCTest
@testable import MeterBar

final class ClaudeCodeCLIUsageParserTests: XCTestCase {
    func testParsesCurrentClaudeUsageOutput() throws {
        let output = """
        You are currently using your subscription to power your Claude Code usage

        Current session: 36% used · resets Jun 11 at 10:40am (Europe/Malta)
        Current week (all models): 100% used · resets Jun 12 at 7am (Europe/Malta)
        Current week (Sonnet only): 83% used · resets Jun 12 at 6:59am (Europe/Malta)
        """

        let now = Date(timeIntervalSince1970: 1_781_154_000)
        let metrics = try ClaudeCodeCLIUsageParser.parseMetrics(from: output, now: now)

        XCTAssertEqual(metrics.service, .claudeCode)
        let sessionLimit = try XCTUnwrap(metrics.sessionLimit)
        let weeklyLimit = try XCTUnwrap(metrics.weeklyLimit)
        let codeReviewLimit = try XCTUnwrap(metrics.codeReviewLimit)
        XCTAssertEqual(sessionLimit.percentage, 36, accuracy: 0.01)
        XCTAssertEqual(weeklyLimit.percentage, 100, accuracy: 0.01)
        XCTAssertEqual(codeReviewLimit.percentage, 83, accuracy: 0.01)
        XCTAssertEqual(metrics.modelLimitLabel, "Sonnet")
        XCTAssertNotNil(sessionLimit.resetTime)
        XCTAssertNotNil(weeklyLimit.resetTime)
        XCTAssertNotNil(codeReviewLimit.resetTime)
    }

    func testParsesRemainingPercentAsUsedPercent() throws {
        let output = """
        Current session: 64% remaining · resets Jun 11 at 10:40am
        Current week (all models): 25% left · resets Jun 12 at 7am
        """

        let metrics = try ClaudeCodeCLIUsageParser.parseMetrics(
            from: output,
            now: Date(timeIntervalSince1970: 1_781_154_000))

        let sessionLimit = try XCTUnwrap(metrics.sessionLimit)
        let weeklyLimit = try XCTUnwrap(metrics.weeklyLimit)
        XCTAssertEqual(sessionLimit.percentage, 36, accuracy: 0.01)
        XCTAssertEqual(weeklyLimit.percentage, 75, accuracy: 0.01)
    }

    /// The CLI renamed the model-specific window from "Sonnet only" to "Fable"
    /// (observed 2026-07, claude 2.1.205); both labels must keep parsing.
    func testParsesFableWeeklyWindow() throws {
        let output = """
        You are currently using your subscription to power your Claude Code usage

        Current session: 13% used · resets Jul 12 at 4pm (Europe/Malta)
        Current week (all models): 23% used · resets Jul 17 at 10pm (Europe/Malta)
        Current week (Fable): 32% used · resets Jul 17 at 10pm (Europe/Malta)

        What's contributing to your limits usage?
        Approximate, based on local sessions on this machine.
        """

        let metrics = try ClaudeCodeCLIUsageParser.parseMetrics(
            from: output,
            now: Date(timeIntervalSince1970: 1_781_154_000))

        let sessionLimit = try XCTUnwrap(metrics.sessionLimit)
        let weeklyLimit = try XCTUnwrap(metrics.weeklyLimit)
        let modelLimit = try XCTUnwrap(metrics.codeReviewLimit)
        XCTAssertEqual(sessionLimit.percentage, 13, accuracy: 0.01)
        XCTAssertEqual(weeklyLimit.percentage, 23, accuracy: 0.01)
        XCTAssertEqual(modelLimit.percentage, 32, accuracy: 0.01)
        XCTAssertEqual(metrics.modelLimitLabel, "Fable")
    }

    func testParsesResetAcrossYearRollover() throws {
        let calendar = Calendar.current
        let now = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026,
            month: 12,
            day: 31,
            hour: 12
        )))
        let metrics = try ClaudeCodeCLIUsageParser.parseMetrics(
            from: "Current session: 10% used · resets Jan 2 at 6pm",
            now: now
        )
        let reset = try XCTUnwrap(metrics.sessionLimit?.resetTime)

        XCTAssertEqual(calendar.component(.year, from: reset), 2027)
        XCTAssertEqual(calendar.component(.month, from: reset), 1)
        XCTAssertEqual(calendar.component(.day, from: reset), 2)
    }

    /// Reproduces GitHub issue #534, defect 1: `Calendar.current.component(.year,
    /// from:)` returns the year in the user's *region* calendar. Thailand's
    /// macOS default is Buddhist (Gregorian + 543), so under `th_TH` the old
    /// code spliced "2569" into an `en_US_POSIX` Gregorian date string and the
    /// reset landed 198,331 days in the future. `regionCalendar` must never
    /// leak its identity into this Gregorian parse — only its time zone.
    func testResetDateStaysGregorianUnderBuddhistRegionCalendar() throws {
        var regionCalendar = Calendar(identifier: .buddhist)
        regionCalendar.locale = Locale(identifier: "th_TH")
        regionCalendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))

        var gregorianUTC = Calendar(identifier: .gregorian)
        gregorianUTC.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let now = try XCTUnwrap(gregorianUTC.date(from: DateComponents(year: 2026, month: 9, day: 8, hour: 12)))

        // Sanity check the reproduction: this is genuinely the Buddhist-era
        // year the old code would have read from `now`.
        XCTAssertEqual(regionCalendar.component(.year, from: now), 2569)

        let metrics = try ClaudeCodeCLIUsageParser.parseMetrics(
            from: "Current session: 10% used · resets Sep 12 at 3pm",
            now: now,
            regionCalendar: regionCalendar)
        let reset = try XCTUnwrap(metrics.sessionLimit?.resetTime)

        XCTAssertEqual(gregorianUTC.component(.year, from: reset), 2026)
        XCTAssertEqual(gregorianUTC.component(.month, from: reset), 9)
        XCTAssertEqual(gregorianUTC.component(.day, from: reset), 12)
    }

    /// Same defect, `ar_SA` (islamic-umalqura): a reset date that falls behind
    /// `now` in the wall-clock sense must roll to *next Gregorian year*, not
    /// next Hijri year. The old code used `Calendar.current` for both the
    /// year splice and the rollover `.year` add, so under this calendar the
    /// limit read as permanently "reset due" (issue #534: −210,742 days).
    func testResetDateStaysGregorianUnderIslamicUmAlQuraRegionCalendarAcrossYearRollover() throws {
        var regionCalendar = Calendar(identifier: .islamicUmmAlQura)
        regionCalendar.locale = Locale(identifier: "ar_SA")
        regionCalendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))

        var gregorianUTC = Calendar(identifier: .gregorian)
        gregorianUTC.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let now = try XCTUnwrap(gregorianUTC.date(from: DateComponents(year: 2026, month: 9, day: 8, hour: 12)))

        // Sanity check the reproduction: the Hijri year the old code would
        // have read from `now` is nowhere near 2026.
        XCTAssertNotEqual(regionCalendar.component(.year, from: now), 2026)

        // "Sep 1" is already behind `now` (Sep 8), so this exercises the
        // reset-in-the-past → roll-to-next-year branch.
        let metrics = try ClaudeCodeCLIUsageParser.parseMetrics(
            from: "Current session: 10% used · resets Sep 1 at 3pm",
            now: now,
            regionCalendar: regionCalendar)
        let reset = try XCTUnwrap(metrics.sessionLimit?.resetTime)

        XCTAssertEqual(gregorianUTC.component(.year, from: reset), 2027)
        XCTAssertEqual(gregorianUTC.component(.month, from: reset), 9)
        XCTAssertEqual(gregorianUTC.component(.day, from: reset), 1)
    }

    func testStripsANSICodesBeforeParsing() throws {
        let output = "\u{001B}[31mCurrent session: 42% used · resets Jul 24 at 6pm\u{001B}[0m"

        let metrics = try ClaudeCodeCLIUsageParser.parseMetrics(from: output)

        XCTAssertEqual(metrics.sessionLimit?.percentage, 42)
    }

    func testClampsPercentAndIgnoresWindowWithoutPercent() throws {
        let output = """
        Current session: 105% used · resets Jul 24 at 6pm
        Current week (all models): usage unavailable
        """

        let metrics = try ClaudeCodeCLIUsageParser.parseMetrics(from: output)

        XCTAssertEqual(metrics.sessionLimit?.percentage, 100)
        XCTAssertNil(metrics.weeklyLimit)
    }

    func testKeepsCompleteWindowWhenCaptureEndsMidPercent() throws {
        let output = """
        Current session: 42% used · resets Jul 24 at 6pm
        Current week (all models): 9
        """

        let metrics = try ClaudeCodeCLIUsageParser.parseMetrics(from: output)

        XCTAssertEqual(metrics.sessionLimit?.percentage, 42)
        XCTAssertNil(metrics.weeklyLimit)
    }

    func testThrowsWhenNoUsageWindowsArePresent() {
        XCTAssertThrowsError(try ClaudeCodeCLIUsageParser.parseMetrics(from: "No usage data"))
    }

    /// Headless (non-TTY) spawns of `claude /usage` no longer render the usage
    /// screen — the CLI prints a session cost summary instead. The parser must
    /// recognise that shape and throw a legible, actionable error rather than a
    /// vague "No Claude usage windows found."
    func testDetectsCostSummaryInsteadOfUsageScreen() {
        let output = """
        Total cost:            $0.0000
        Total duration (API):  0s
        Total duration (wall): 1.2s
        Total code changes:    0 lines added, 0 lines removed
        Usage by model:
            claude-opus:  0 input, 0 output
        """

        XCTAssertThrowsError(try ClaudeCodeCLIUsageParser.parseMetrics(from: output)) { error in
            guard case let ClaudeCodeCLIUsageError.parsingFailed(message) = error else {
                return XCTFail("Expected parsingFailed, got \(error)")
            }
            XCTAssertTrue(
                message.lowercased().contains("cost summary"),
                "Message should call out the cost-summary shape, got: \(message)")
        }
    }

    // MARK: - Time zones and DST

    private static func utcDate(_ iso: String) -> Date {
        ISO8601DateFormatter().date(from: iso)!
    }

    /// The CLI prints the reset in the zone it names. A Mac in another zone
    /// must not re-read "11am" as its own 11am.
    func testResetHonorsTheZoneTheCLIStates() throws {
        var regionCalendar = Calendar(identifier: .gregorian)
        regionCalendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))

        let metrics = try ClaudeCodeCLIUsageParser.parseMetrics(
            from: "Current week (all models): 48% used · resets Nov 6 at 11am (Europe/Paris)",
            now: Self.utcDate("2026-11-01T07:52:00Z"),
            regionCalendar: regionCalendar)

        // 11:00 CET is 10:00 UTC.
        XCTAssertEqual(metrics.weeklyLimit?.resetTime, Self.utcDate("2026-11-06T10:00:00Z"))
    }

    /// EU clocks went back on 2026-10-25. A weekly reset read the day before,
    /// still in summer time, falls after the change and must use winter time
    /// (UTC+1), not the UTC+2 offset in force when it was read.
    func testResetAfterEUFallBackUsesWinterOffset() throws {
        var regionCalendar = Calendar(identifier: .gregorian)
        regionCalendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/Paris"))

        let metrics = try ClaudeCodeCLIUsageParser.parseMetrics(
            from: """
            Current session: 10% used · resets Oct 24 at 3pm (Europe/Paris)
            Current week (all models): 30% used · resets Oct 30 at 11am (Europe/Paris)
            """,
            now: Self.utcDate("2026-10-24T09:00:00Z"),
            regionCalendar: regionCalendar)

        XCTAssertEqual(metrics.sessionLimit?.resetTime, Self.utcDate("2026-10-24T13:00:00Z"))
        XCTAssertEqual(metrics.weeklyLimit?.resetTime, Self.utcDate("2026-10-30T10:00:00Z"))
    }

    /// Claude Code adds the year when the reset falls in another one. Captured
    /// 2026-12-29 from Claude Code 2.1.358.
    func testParsesResetThatStatesItsYear() throws {
        let metrics = try ClaudeCodeCLIUsageParser.parseMetrics(
            from: """
            Current session: 10% used · resets Jan 1, 2027 at 12:30am (Europe/Malta)
            Current week (all models): 45% used · day 4 of 7 · resets Jan 1, 2027 at 9pm (Europe/Malta)
            Current week (Fable): 0% used · resets Jan 1, 2027 at 9pm (Europe/Malta)
            """,
            now: Self.utcDate("2026-12-28T23:16:00Z"))

        XCTAssertEqual(metrics.sessionLimit?.resetTime, Self.utcDate("2026-12-31T23:30:00Z"))
        XCTAssertEqual(metrics.weeklyLimit?.resetTime, Self.utcDate("2027-01-01T20:00:00Z"))
        XCTAssertEqual(metrics.codeReviewLimit?.resetTime, Self.utcDate("2027-01-01T20:00:00Z"))
    }

    /// A stated year is exact: a reset read shortly after it passed is not
    /// pushed a year ahead, unlike a guessed year.
    func testStatedYearIsNeverRolledForward() throws {
        let metrics = try ClaudeCodeCLIUsageParser.parseMetrics(
            from: "Current week (all models): 45% used · resets Dec 30, 2026 at 9pm (Europe/Malta)",
            now: Self.utcDate("2027-01-02T12:00:00Z"))

        XCTAssertEqual(metrics.weeklyLimit?.resetTime, Self.utcDate("2026-12-30T20:00:00Z"))
    }

    func testUnknownZoneFallsBackToRegionZone() throws {
        var regionCalendar = Calendar(identifier: .gregorian)
        regionCalendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/Paris"))

        let metrics = try ClaudeCodeCLIUsageParser.parseMetrics(
            from: "Current week (all models): 30% used · resets Nov 6 at 11am (Not/AZone)",
            now: Self.utcDate("2026-11-01T07:52:00Z"),
            regionCalendar: regionCalendar)

        XCTAssertEqual(metrics.weeklyLimit?.resetTime, Self.utcDate("2026-11-06T10:00:00Z"))
    }
}
