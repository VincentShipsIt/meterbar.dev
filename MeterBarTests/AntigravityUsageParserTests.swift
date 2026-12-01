import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// Fixtures here are documented/synthetic: the quota-summary shape the
/// community integrations read, not a live `agy -p /usage` capture. A real
/// payload must be added before the shape is treated as verified.
final class AntigravityUsageParserTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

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
}
