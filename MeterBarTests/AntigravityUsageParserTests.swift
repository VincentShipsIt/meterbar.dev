import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// `live` is a real `agy -p /usage --output-format json` capture (agy 1.5.23,
/// 2026-12-03; it carries no account data, so it is kept as printed). The other
/// fixtures are synthetic variations of the documented quota-summary shape and
/// pin the leniency the reader keeps for older or drifted output.
final class AntigravityUsageParserTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private static let live = #"""
    {"conversation_id":"","status":"SUCCESS","response":"Gemini Models\tWeekly Limit Remaining\t99%\t2026-12-08T20:23:58Z\nGemini Models\tFive Hour Limit Remaining\t96%\t2026-12-03T14:04:02Z\nClaude and GPT models\tWeekly Limit Remaining\t100%\t1970-01-01T00:00:00Z\nClaude and GPT models\tFive Hour Limit Remaining\t100%\t1970-01-01T00:00:00Z\n","duration_seconds":0,"num_turns":0,"usage":{"input_tokens":0,"output_tokens":0,"thinking_tokens":0,"cache_read_tokens":0,"total_tokens":0},"command":{"name":"usage","data":{"description":"Within each group, models share a weekly limit and a 5-hour limit. Quota is consumed proportionally to the cost of the tokens. Thus, limits will last longer with shorter tasks or using more cost-effective models. The 5-hour limit smooths out aggregate demand to fairly distribute global capacity across all users, while your weekly limit is tied directly to your individual tier.","groups":[{"name":"Gemini Models","description":"Models within this group: Gemini 4 Neon, Gemini 4 Carbon, Gemini 4 Hydrogen, Orchestrator (Neon), Orchestrator (Carbon), Orchestrator (Argon)","buckets":[{"id":"gemini-weekly","name":"Weekly Limit Remaining","description":"You have used some of your weekly limit, it will fully refresh in 5 days, 7 hours.","window":"weekly","remaining_fraction":0.9871214628219604,"reset_time":"2026-12-08T20:23:58Z"},{"id":"gemini-5h","name":"Five Hour Limit Remaining","description":"You have used some of your 5-hour limit, it will fully refresh in 1 hour, 8 minutes.","window":"5h","remaining_fraction":0.9581775069236755,"reset_time":"2026-12-03T14:04:02Z"}]},{"name":"Claude and GPT models","description":"Models within this group: Claude Opus 5.5, Claude Sonnet 5.5","buckets":[{"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},{"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}
    """#

    private static let complete = #"""
    {
      "groups": [
        {
          "displayName": "Gemini Models",
          "buckets": [
            {
              "bucketId": "gemini-5h",
              "displayName": "Gemini 5-hour",
              "remaining": { "remainingFraction": 0.8 },
              "resetTime": "2026-12-01T10:00:00Z"
            },
            {
              "bucketId": "gemini-weekly",
              "displayName": "Gemini weekly",
              "remaining": { "remainingFraction": 0.55 },
              "resetTime": "2026-12-05T00:00:00.000Z"
            }
          ]
        },
        {
          "displayName": "Claude and GPT models",
          "buckets": [
            {
              "bucketId": "claude-gpt-5h",
              "remaining": { "remainingFraction": 0.25 },
              "resetTime": 1800003600
            },
            {
              "bucketId": "claude-gpt-weekly",
              "remaining": { "remainingFraction": 1 },
              "resetTime": "1800500000"
            }
          ]
        }
      ],
      "account": { "email": "person@example.com" }
    }
    """#

    private func parse(_ json: String) throws -> [AntigravityGroupReading] {
        try AntigravityUsageParser.parse(Data(json.utf8))
    }

    func testCompletePayloadMapsGeminiToSessionAndWeeklyAndTheRestToLabelledRows() throws {
        let groups = try parse(Self.complete)
        let metrics = AntigravityUsageParser.metrics(from: groups, now: now)

        XCTAssertEqual(metrics.service, .antigravity)
        let session = try XCTUnwrap(metrics.sessionLimit)
        XCTAssertEqual(session.used, 20, accuracy: 0.001)
        XCTAssertEqual(session.total, 100)
        XCTAssertEqual(session.windowSeconds, 5 * 3_600)
        XCTAssertEqual(session.periodKind, .session)
        XCTAssertEqual(session.resetTime, ISO8601DateFormatter().date(from: "2026-12-01T10:00:00Z"))

        let weekly = try XCTUnwrap(metrics.weeklyLimit)
        XCTAssertEqual(weekly.used, 45, accuracy: 0.001)
        XCTAssertEqual(weekly.windowSeconds, 7 * 24 * 3_600)
        XCTAssertEqual(weekly.periodKind, .weekly)
        XCTAssertNotNil(weekly.resetTime)

        XCTAssertEqual(metrics.additionalLimits.map(\.label), [
            AntigravityCopy.claudeGPTSessionLabel,
            AntigravityCopy.claudeGPTWeeklyLabel,
        ])
        XCTAssertEqual(metrics.additionalLimits[0].used, 75, accuracy: 0.001)
        XCTAssertEqual(metrics.additionalLimits[0].resetTime, Date(timeIntervalSince1970: 1_800_003_600))
        XCTAssertEqual(metrics.additionalLimits[1].used, 0, accuracy: 0.001)
        XCTAssertEqual(metrics.additionalLimits[1].resetTime, Date(timeIntervalSince1970: 1_800_500_000))
        XCTAssertEqual(metrics.lastUpdated, now)
    }

    func testLiveCaptureMapsToSessionWeeklyAndTheClaudeGPTRows() throws {
        let groups = try parse(Self.live)
        let metrics = AntigravityUsageParser.metrics(from: groups, now: now)

        let session = try XCTUnwrap(metrics.sessionLimit)
        XCTAssertEqual(session.used, 4.182, accuracy: 0.001)
        XCTAssertEqual(session.periodKind, .session)
        XCTAssertEqual(session.windowSeconds, 5 * 3_600)
        XCTAssertEqual(session.resetTime, ISO8601DateFormatter().date(from: "2026-12-03T14:04:02Z"))

        let weekly = try XCTUnwrap(metrics.weeklyLimit)
        XCTAssertEqual(weekly.used, 1.288, accuracy: 0.001)
        XCTAssertEqual(weekly.periodKind, .weekly)
        XCTAssertEqual(weekly.resetTime, ISO8601DateFormatter().date(from: "2026-12-08T20:23:58Z"))

        XCTAssertEqual(metrics.additionalLimits.map(\.label), [
            AntigravityCopy.claudeGPTSessionLabel,
            AntigravityCopy.claudeGPTWeeklyLabel,
        ])
        // A group nobody has used reports an epoch-zero reset: that is "no
        // reset yet", never a date in 1970.
        for limit in metrics.additionalLimits {
            XCTAssertEqual(limit.used, 0, accuracy: 0.001)
            XCTAssertNil(limit.resetTime)
        }
    }

    func testEpochZeroISOResetIsNoReset() throws {
        let groups = try parse(#"""
        {"groups":[{"displayName":"Gemini Models","buckets":[
          {"bucketId":"gemini-5h","remaining":{"remainingFraction":1},"resetTime":"1970-01-01T00:00:00Z"}
        ]}]}
        """#)
        XCTAssertNil(groups.first?.fiveHour?.resetTime)
    }

    func testAccountDetailsNeverReachTheMetrics() throws {
        let groups = try parse(Self.complete)
        let metrics = AntigravityUsageParser.metrics(from: groups, now: now)
        let encoded = try String(decoding: JSONEncoder().encode(metrics), as: UTF8.self)
        XCTAssertFalse(encoded.contains("person@example.com"))
    }

    func testGroupsMayArriveInsideAnEnvelopeObjectOrAnEmbeddedJSONString() throws {
        let inner = #"{"groups":[{"displayName":"Gemini Models","buckets":[{"bucketId":"gemini-5h","remainingFraction":0.9}]}]}"#
        let escaped = inner.replacingOccurrences(of: "\"", with: "\\\"")

        for json in [
            #"{"response":\#(inner)}"#,
            #"{"result":{"data":\#(inner)}}"#,
            "{\"type\":\"result\",\"result\":\"\(escaped)\"}",
        ] {
            let groups = try parse(json)
            XCTAssertEqual(groups.first?.name, "Gemini Models", json)
            XCTAssertEqual(groups.first?.fiveHour?.usedPercent ?? -1, 10, accuracy: 0.001, json)
        }
    }

    func testTheMostConstrainedBucketSpeaksForItsGroup() throws {
        let groups = try parse(#"""
        {"groups":[{"displayName":"Gemini Models","buckets":[
          {"bucketId":"gemini-3-pro-5h","remaining":{"remainingFraction":0.6}},
          {"bucketId":"gemini-5h","remaining":{"remainingFraction":0.9}},
          {"bucketId":"gemini-3-flash-5h","remaining":{"remainingFraction":0.2}}
        ]}]}
        """#)
        XCTAssertEqual(groups.first?.fiveHour?.usedPercent ?? -1, 80, accuracy: 0.001)
        XCTAssertNil(groups.first?.weekly)
    }

    func testWindowCadenceComesFromTheExplicitWindowThenTheIdentifierThenTheName() throws {
        let groups = try parse(#"""
        {"groups":[{"displayName":"Gemini Models","buckets":[
          {"window":"WEEKLY","bucketId":"opaque-1","remaining":{"remainingFraction":0.5}},
          {"bucketId":"gemini_5h","remaining":{"remainingFraction":0.7}},
          {"bucketId":"opaque-2","displayName":"Five-hour limit","remaining":{"remainingFraction":0.4}}
        ]}]}
        """#)
        XCTAssertEqual(groups.first?.weekly?.usedPercent ?? -1, 50, accuracy: 0.001)
        XCTAssertEqual(groups.first?.fiveHour?.usedPercent ?? -1, 60, accuracy: 0.001)
    }

    func testUnidentifiableCadenceIsDroppedNotGuessed() throws {
        let groups = try parse(#"""
        {"groups":[{"displayName":"Gemini Models","buckets":[
          {"bucketId":"monthly-pool","remaining":{"remainingFraction":0.5}},
          {"bucketId":"gemini-weekly","remaining":{"remainingFraction":0.5}}
        ]}]}
        """#)
        XCTAssertNil(groups.first?.fiveHour)
        XCTAssertNotNil(groups.first?.weekly)
    }

    func testCadenceMarkersMatchWholeTokensOnly() throws {
        let groups = try parse(#"""
        {"groups":[{"displayName":"Gemini Models","buckets":[
          {"bucketId":"gemini-15h","remaining":{"remainingFraction":0.5}},
          {"bucketId":"gemini-17d","remaining":{"remainingFraction":0.5}},
          {"bucketId":"gemini-5h","remaining":{"remainingFraction":0.8}},
          {"bucketId":"gemini-7d","remaining":{"remainingFraction":0.9}}
        ]}]}
        """#)
        XCTAssertEqual(groups.first?.fiveHour?.usedPercent ?? -1, 20, accuracy: 0.001)
        XCTAssertEqual(groups.first?.weekly?.usedPercent ?? -1, 10, accuracy: 0.001)
        XCTAssertThrowsError(try parse(#"""
        {"groups":[{"displayName":"Gemini Models","buckets":[
          {"bucketId":"gemini-15h","remaining":{"remainingFraction":0.5}},
          {"bucketId":"gemini-17d","remaining":{"remainingFraction":0.5}}
        ]}]}
        """#))
    }

    func testResetOnlyBucketIsNeverShownAsExhausted() throws {
        let groups = try parse(#"""
        {"groups":[{"displayName":"Gemini Models","buckets":[
          {"bucketId":"gemini-5h","resetTime":"2026-12-01T10:00:00Z"},
          {"bucketId":"gemini-weekly","remaining":{"remainingFraction":0.5}}
        ]}]}
        """#)
        XCTAssertNil(groups.first?.fiveHour)
        XCTAssertEqual(groups.first?.weekly?.usedPercent ?? -1, 50, accuracy: 0.001)
    }

    func testInvalidFractionsAreRejectedPerBucket() throws {
        for fraction in ["-0.1", "1.5", "\"NaN\"", "null", "true", "\"abc\""] {
            let json = """
            {"groups":[{"displayName":"Gemini Models","buckets":[
              {"bucketId":"gemini-5h","remaining":{"remainingFraction":\(fraction)}},
              {"bucketId":"gemini-weekly","remaining":{"remainingFraction":0.5}}
            ]}]}
            """
            let groups = try parse(json)
            XCTAssertNil(groups.first?.fiveHour, fraction)
            XCTAssertNotNil(groups.first?.weekly, fraction)
        }
    }

    func testNumericStringFractionIsAccepted() throws {
        let groups = try parse(#"{"groups":[{"displayName":"G","buckets":[{"bucketId":"x-5h","remainingFraction":"0.25"}]}]}"#)
        XCTAssertEqual(groups.first?.fiveHour?.usedPercent ?? -1, 75, accuracy: 0.001)
    }

    func testExhaustedAndFullBucketsKeepTheirEdges() throws {
        let groups = try parse(#"""
        {"groups":[{"displayName":"Gemini Models","buckets":[
          {"bucketId":"gemini-5h","remaining":{"remainingFraction":0}},
          {"bucketId":"gemini-weekly","remaining":{"remainingFraction":1}}
        ]}]}
        """#)
        let metrics = AntigravityUsageParser.metrics(from: groups, now: now)
        XCTAssertTrue(try XCTUnwrap(metrics.sessionLimit).isAtLimit)
        XCTAssertEqual(try XCTUnwrap(metrics.weeklyLimit).used, 0, accuracy: 0.001)
    }

    func testUnreadableResetDropsOnlyTheReset() throws {
        for reset in ["\"not-a-date\"", "-5", "0", "1e20", "null", "{}"] {
            let json = """
            {"groups":[{"displayName":"Gemini Models","buckets":[
              {"bucketId":"gemini-5h","remaining":{"remainingFraction":0.5},"resetTime":\(reset)}
            ]}]}
            """
            let window = try XCTUnwrap(parse(json).first?.fiveHour, reset)
            XCTAssertNil(window.resetTime, reset)
            XCTAssertEqual(window.usedPercent, 50, accuracy: 0.001, reset)
        }
    }

    func testWithoutAGeminiGroupTheFirstGroupFillsTheSlotsAndOthersAreNamedAfterThemselves() throws {
        let groups = try parse(#"""
        {"groups":[
          {"displayName":"Alpha Models","buckets":[{"bucketId":"a-5h","remaining":{"remainingFraction":0.5}}]},
          {"displayName":"Beta Models","buckets":[{"bucketId":"b-weekly","remaining":{"remainingFraction":0.5}}]}
        ]}
        """#)
        let metrics = AntigravityUsageParser.metrics(from: groups, now: now)
        XCTAssertNotNil(metrics.sessionLimit)
        XCTAssertNil(metrics.weeklyLimit)
        XCTAssertEqual(metrics.additionalLimits.map(\.label), ["Beta Models weekly"])
    }

    func testStarterAccountWithOnlyWeeklyWindowsHasNoSessionBar() throws {
        let groups = try parse(#"""
        {"groups":[{"displayName":"Gemini Models","buckets":[
          {"bucketId":"gemini-weekly","remaining":{"remainingFraction":0.9}}
        ]}]}
        """#)
        let metrics = AntigravityUsageParser.metrics(from: groups, now: now)
        XCTAssertNil(metrics.sessionLimit)
        XCTAssertEqual(try XCTUnwrap(metrics.weeklyLimit).used, 10, accuracy: 0.001)
    }

    func testSkipsBannerAndLogLinesAroundTheJSON() throws {
        let json = #"{"groups":[{"displayName":"Gemini {beta} Models","buckets":["#
            + #"{"bucketId":"gemini-5h","remaining":{"remainingFraction":0.5}}]}]}"#
        let wrapped = [
            "Update available: agy 1.2.0\n" + json,
            "[info] loading {profile}\n" + json,
            "warning: unmatched { in config\n" + json,
            "a quote \" then {x\n" + json,
            #"{"level":"info","msg":"starting"}"# + "\n" + json,
            json + "\nDone in 1.2s {ok}\n"
        ]
        for output in wrapped {
            let groups = try parse(output)
            XCTAssertEqual(groups.map(\.name), ["Gemini {beta} Models"], output)
            XCTAssertEqual(groups.first?.fiveHour?.usedPercent ?? -1, 50, accuracy: 0.001, output)
        }
    }

    func testManyUnbalancedBracesStayBounded() {
        let noise = String(repeating: "{ ", count: 20_000)
        XCTAssertThrowsError(try parse(noise))
    }

    func testDriftedShapesThrowAParsingError() {
        let drifted = [
            "",
            "not json",
            "[]",
            "{}",
            #"{"groups":"unrecognized-shape"}"#,
            #"{"groups":[]}"#,
            "banner\n{\"groups\":[]}",
            #"{"groups":[{"displayName":"Gemini Models"}]}"#,
            #"{"groups":[{"displayName":"Gemini Models","buckets":[]}]}"#,
            #"{"groups":[{"displayName":"Gemini Models","buckets":[{"bucketId":"opaque","remaining":{"remainingFraction":0.5}}]}]}"#,
            #"{"groups":[{"buckets":[{"bucketId":"gemini-5h","remaining":{"remainingFraction":0.5}}]}]}"#,
            #"{"response":{"response":{"response":{"response":{"response":{"groups":[]}}}}}}"#,
        ]
        for json in drifted {
            XCTAssertThrowsError(try parse(json), json) { error in
                guard case ServiceError.parsingError = error else {
                    return XCTFail("expected a parsing error for \(json), got \(error)")
                }
            }
        }
    }

    func testReportedFailureReadsANonSuccessStatusAndItsMessage() {
        let json = #"{"status":"ERROR","response":"Not signed in","command":{"name":"usage"}}"#
        XCTAssertEqual(AntigravityUsageParser.reportedFailure(in: Data(json.utf8)), "ERROR Not signed in")
        XCTAssertEqual(
            AntigravityUsageParser.reportedFailure(in: Data(#"{"status":"signed_out"}"#.utf8)),
            "signed_out"
        )
    }

    func testReportedFailureIgnoresSuccessAndDocumentsWithoutAStatus() {
        XCTAssertNil(AntigravityUsageParser.reportedFailure(in: Data(Self.live.utf8)))
        XCTAssertNil(AntigravityUsageParser.reportedFailure(in: Data(#"{"status":"success"}"#.utf8)))
        XCTAssertNil(AntigravityUsageParser.reportedFailure(in: Data(#"{"loginMethod":"oauth"}"#.utf8)))
        XCTAssertNil(AntigravityUsageParser.reportedFailure(in: Data("not json".utf8)))
    }
}
