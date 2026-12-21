import Foundation
import MeterBarShared
import os
import SQLite3

/// The Codex CLI SQLite log source: reads `token_count` rows from the CLI's
/// log database and parses the flat `key=value` log bodies.
extension CodexCostScanner {
    // Cached regexes. The scan parses tens of thousands of log lines, so
    // allocating an NSRegularExpression per call was a measurable hot-path
    // cost. Date parsing shares the cached FlexibleISO8601 formatters.
    nonisolated private static let logValueRegexes: [String: NSRegularExpression] = {
        let keys = [
            "event.timestamp", "input_token_count", "output_token_count",
            "cached_token_count", "reasoning_token_count", "conversation.id",
            "thread.id", "model", "slug", "originator"
        ]
        var result: [String: NSRegularExpression] = [:]
        for key in keys {
            let pattern = Self.logValuePattern(for: key)
            if let regex = try? NSRegularExpression(pattern: pattern) {
                result[key] = regex
            }
        }
        return result
    }()

    /// A key=value pattern anchored so a longer key ending in the requested
    /// key cannot match first (issue #539): unanchored, `input_token_count`
    /// matched inside `cached_input_token_count`, feeding a cache-read count
    /// through the full input rate instead of the cache-read rate. The
    /// leading negative lookbehind rejects a match whose preceding character
    /// is a word character or `.`, which is exactly the boundary Codex's
    /// flat `key=value key=value` bodies never put in front of a real key.
    nonisolated private static func logValuePattern(for key: String) -> String {
        #"(?<![\w.])"# + NSRegularExpression.escapedPattern(for: key) + #"=([^\s}]+)"#
    }

    nonisolated static func scanSQLiteLogs(
        database: URL,
        since cutoffDate: Date,
        windows: inout ScanWindows<CostScanWindowContext>
    ) {
        guard FileManager.default.fileExists(atPath: database.path) else { return }

        var db: OpaquePointer?
        // SQLite hands back a handle even for most open failures, so the close
        // has to be armed before the status check or the failure path leaks it.
        let openResult = sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(db) }
        guard openResult == SQLITE_OK else { return }

        // `logs_2.sqlite` now stores the complete Codex diagnostic stream, not
        // just the old OpenTelemetry cost rows. Restricting the indexed time
        // range and producer target avoids reading arbitrary prompt/tool bodies
        // merely because they happen to contain one of the parser's key names.
        // Recent SQLite rows are enough here: rollouts above own lifetime
        // history, while this fallback covers a current session before its
        // rollout is visible.
        let sql = """
            SELECT feedback_log_body
                FROM logs
            WHERE ts >= ?
              AND target = 'codex_otel.trace_safe'
              AND (
                    feedback_log_body LIKE '%input_token_count=%'
                 OR feedback_log_body LIKE '%output_token_count=%'
                 OR feedback_log_body LIKE '%cached_token_count=%'
                 OR feedback_log_body LIKE '%reasoning_token_count=%'
              )
              AND feedback_log_body LIKE '%event.timestamp=%'
            ORDER BY ts ASC, ts_nanos ASC, id ASC
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(cutoffDate.timeIntervalSince1970.rounded(.down)))
        let calendar = Calendar.current

        while sqlite3_step(statement) == SQLITE_ROW {
            guard let bodyPointer = sqlite3_column_text(statement, 0) else { continue }
            let body = String(cString: bodyPointer)
            guard let timestamp = Self.logDate(in: body) else { continue }

            let usage: [String: Any] = [
                "input_tokens": Self.logInt("input_token_count", in: body),
                "output_tokens": Self.logInt("output_token_count", in: body),
                "cached_input_tokens": Self.logInt("cached_token_count", in: body),
                "reasoning_output_tokens": Self.logInt("reasoning_token_count", in: body)
            ]
            let sessionID = Self.logValue("conversation.id", in: body)
                ?? Self.logValue("thread.id", in: body)
                ?? "codex"
            guard let event = Self.makeUsageEvent(
                usage,
                timestamp: timestamp,
                sessionID: sessionID,
                attribution: CodexUsageAttribution(
                    modelName: Self.logValue("model", in: body) ?? Self.logValue("slug", in: body),
                    originName: Self.logValue("originator", in: body) ?? "Codex CLI",
                    // The flat SQLite log format carries no cwd/path field at
                    // all (issue #270) — always the explicit unknown bucket,
                    // never a guess.
                    projectID: CostProjectAttribution.unknownProjectID
                )
            ) else { continue }
            // Same `eventKeys` set the rollouts filled, so a turn recorded in
            // both places is still billed once.
            Self.apply(event, windows: &windows, calendar: calendar)
        }
    }

    /// Internal (not private) so the flat-log parsers can be unit-tested.
    nonisolated static func logDate(in text: String) -> Date? {
        guard let value = Self.logValue("event.timestamp", in: text) else { return nil }
        return FlexibleISO8601.date(from: value)
    }

    nonisolated static func logInt(_ key: String, in text: String) -> Int {
        guard let value = Self.logValue(key, in: text) else { return 0 }
        return Int(value) ?? 0
    }

    nonisolated static func logValue(_ key: String, in text: String) -> String? {
        let regex: NSRegularExpression
        if let cached = Self.logValueRegexes[key] {
            regex = cached
        } else {
            let pattern = Self.logValuePattern(for: key)
            guard let built = try? NSRegularExpression(pattern: pattern) else { return nil }
            regex = built
        }

        guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[range]).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }
}
