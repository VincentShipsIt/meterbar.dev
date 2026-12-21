import Foundation
@testable import MeterBar

/// Realistic MetricKit payloads for the diagnostics tests, with deliberately
/// planted personal data. The shape follows `MXDiagnosticPayload.jsonRepresentation()`:
/// `crashDiagnostics`, `hangDiagnostics`, `cpuExceptionDiagnostics`,
/// `diskWriteExceptionDiagnostics`, each entry carrying `diagnosticMetaData` and
/// a `callStackTree`.
enum CrashDiagnosticsFixtures {
    /// The machine the leaked strings pretend to come from.
    static let identity = DiagnosticsIdentity(
        homeDirectory: "/Users/janedoe",
        userName: "janedoe",
        fullName: "Jane Marie Doe",
        hostNames: ["Janes-MacBook-Pro.local", "janes-macbook-pro"]
    )

    // Fake credentials, each shaped like the real thing and none of them valid.
    static let anthropicKey = "sk-ant-api03-Zk3Qm9Xv2LpR7sTnB4wYc8HdJf6AaUe1GoIi5NrKq0Vx"
    // Assembled at runtime so secret scanners never see a token-shaped literal.
    static let githubToken = "ghp" + "_1A2b3C4d5E6f7G8h9I0jK1lM2nO3pQ4rS5tU"
    static let bearer = "Bearer 8f14e45fceea167a5a36dedd4bea2543e4b7a1c9d0f3b2a6c5d8e7f9a0b1c2d"
    static let jwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9"
        + ".eyJzdWIiOiIxMjM0NTY3ODkwIiwiZW1haWwiOiJqYW5lQGV4YW1wbGUuY29tIn0"
        + ".dBjftJeZ4CVPmB92K27uhbUJU1p1r_wW1gFWFOEjXk"
    static let email = "jane.doe@example.com"
    static let blob = "dGhpcy1pcy1hLWxvbmctcmFuZG9tLXNlY3JldC1ibG9iLXRoYXQtbG9va3MtbGlrZS1hLWtleQ"
    static let uuid = "0F3A8C52-9D14-3E7B-A1C6-5B2D84E7F901"

    /// A crash payload whose free-text fields carry every kind of leak the
    /// scrubber has to catch, next to the fields a maintainer needs.
    static func crashPayload(osVersion: String = "macOS 26.1 (25B78)") -> Data {
        let json = """
        {
          "crashDiagnostics": [
            {
              "version": "1.0.0",
              "diagnosticMetaData": {
                "appBuildVersion": "412",
                "appVersion": "1.9.0",
                "bundleIdentifier": "dev.meterbar.app",
                "deviceType": "Mac15,6",
                "exceptionCode": 1,
                "exceptionType": 1,
                "osVersion": "\(osVersion)",
                "platformArchitecture": "arm64e",
                "regionFormat": "FR",
                "signal": 11,
                "terminationReason": "Namespace SIGNAL, Code 11 Segmentation fault: 11",
                "virtualMemoryRegionInfo": "0 is not in any region. Bytes before following region: 4294967296"
              },
              "callStackTree": {
                "callStackPerThread": true,
                "callStacks": [
                  {
                    "threadAttributed": true,
                    "callStackRootFrames": [
                      {
                        "binaryUUID": "\(uuid)",
                        "offsetIntoBinaryTextSegment": 123456,
                        "sampleCount": 1,
                        "binaryName": "MeterBar",
                        "address": 4300000000,
                        "subFrames": [
                          {
                            "binaryUUID": "\(uuid)",
                            "offsetIntoBinaryTextSegment": 654321,
                            "sampleCount": 1,
                            "binaryName": "MeterBar",
                            "address": 4300400000
                          }
                        ]
                      }
                    ]
                  }
                ]
              },
              "leakyNotes": {
                "cachePath": "/Users/janedoe/Library/Application Support/MeterBar/cost-scan-claude.json",
                "tildePath": "~/Library/Application Support/MeterBar",
                "otherUserPath": "/Users/someone-else/Library/Logs/x.log",
                "shortHome": "/Users/janedoe",
                "ownerName": "Jane Marie Doe",
                "hostLine": "connection from Janes-MacBook-Pro.local port 8080 (janes-macbook-pro)",
                "mdns": "peer devbox-17.local answered",
                "account": "signed in as \(email)",
                "header": "Authorization: \(bearer)",
                "anthropic": "key=\(anthropicKey) was rejected",
                "github": "token \(githubToken)",
                "jwt": "session \(jwt)",
                "assign": "api_key = hunter2-not-a-real-key; password: correct-horse-battery",
                "cookie": "sessionKey=sk-ant-sid01-abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGH",
                "blob": "value \(blob) end"
              }
            }
          ],
          "hangDiagnostics": [
            {
              "version": "1.0.0",
              "diagnosticMetaData": {
                "appVersion": "1.9.0",
                "hangDuration": "4.2 sec",
                "osVersion": "\(osVersion)"
              },
              "callStackTree": { "callStackPerThread": false, "callStacks": [] }
            }
          ],
          "cpuExceptionDiagnostics": [],
          "diskWriteExceptionDiagnostics": [],
          "timeStampBegin": "2026-12-20 08:00:00",
          "timeStampEnd": "2026-12-21 08:00:00"
        }
        """
        return Data(json.utf8)
    }

    /// A payload whose only variation is `marker`, so a test can store many
    /// distinct ones.
    static func smallPayload(marker: Int) -> Data {
        Data("""
        {"crashDiagnostics":[{"diagnosticMetaData":{"appVersion":"1.9.0","signal":\(marker)}}],\
        "timeStampBegin":"2026-12-20 08:00:00","timeStampEnd":"2026-12-21 08:00:00"}
        """.utf8)
    }

    /// A payload past `limit` bytes because of a huge call stack, with the
    /// metadata that should survive trimming.
    static func hugeCallStackPayload(frames: Int) -> Data {
        let frame = #"{"binaryName":"MeterBar","address":4300000000,"offsetIntoBinaryTextSegment":1}"#
        let frameList = Array(repeating: frame, count: frames).joined(separator: ",")
        return Data("""
        {"hangDiagnostics":[{"diagnosticMetaData":{"appVersion":"1.9.0","hangDuration":"9.1 sec"},\
        "callStackTree":{"callStackPerThread":false,"callStacks":[{"callStackRootFrames":[\(frameList)]}]}}]}
        """.utf8)
    }
}
