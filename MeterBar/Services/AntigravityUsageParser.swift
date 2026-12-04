import Foundation
import MeterBarShared

/// One quota window of one Antigravity model group, already reduced to what
/// MeterBar may keep: a used percent, a cadence, and a reset.
struct AntigravityWindowReading: Equatable {
    enum Cadence: Equatable {
        case fiveHour
        case weekly

        var seconds: TimeInterval {
            switch self {
            case .fiveHour: return 5 * 3_600
            case .weekly: return 7 * 24 * 3_600
            }
        }

        var periodKind: UsageLimit.PeriodKind {
            switch self {
            case .fiveHour: return .session
            case .weekly: return .weekly
            }
        }
    }

    var cadence: Cadence
    /// 0...100, derived from the group's `remainingFraction`.
    var usedPercent: Double
    var resetTime: Date?
}

/// A model group (for example "Gemini Models") and the windows it reported.
struct AntigravityGroupReading: Equatable {
    var name: String
    var fiveHour: AntigravityWindowReading?
    var weekly: AntigravityWindowReading?
}

/// Maps the `agy -p /usage --output-format json` document onto quota windows.
///
/// Antigravity publishes no schema for this output. The shape was captured
/// live from agy 1.5.23: `command.data.groups[].buckets[]`, each bucket with
/// `window` (`5h` / `weekly`), `remaining_fraction` and `reset_time`. The
/// older documented shape (`groups` at the root, `remaining.remainingFraction`,
/// `resetTime`) is still read. The reader is deliberately lenient about the
/// envelope (the groups may sit at the root or under `command` / `response` /
/// `result` / `data` / `quota`, as an object or as an embedded JSON string) and strict about the numbers: a fraction outside 0...1
/// is dropped, a reset-only bucket is never shown as exhausted, and nothing is
/// invented when a cadence cannot be identified.
///
/// Only group names, bucket identifiers, fractions and reset times are read.
/// Every other field — accounts, e-mail addresses, model lists — is discarded
/// and never copied into the result, a log, or an error.
nonisolated enum AntigravityUsageParser {
    static let maximumEnvelopeDepth = 4
    /// Larger than any real reset and still an exact integer in a `Double`.
    static let maximumResetSeconds: Double = 64_092_211_200
    /// Opening braces tried when the output is not one JSON document, so noise
    /// cannot make the scan quadratic.
    static let maximumScanCandidates = 64

    private static let envelopeKeys = ["command", "response", "result", "data", "quota", "usage"]

    static func parse(_ data: Data) throws -> [AntigravityGroupReading] {
        for document in jsonDocuments(in: data) {
            guard let rawGroups = findGroups(in: document, depth: 0) else { continue }
            let groups = rawGroups.compactMap(group(from:))
            if !groups.isEmpty { return groups }
        }
        throw ServiceError.parsingError(nil)
    }

    /// The status and message of an object that reports a `status` other than
    /// SUCCESS, or nil. Meant for classifying a failure the CLI described
    /// itself; the text is read once and never stored.
    static func reportedFailure(in data: Data) -> String? {
        for case let document as [String: Any] in jsonDocuments(in: data) {
            guard let status = trimmed(document["status"]), status.uppercased() != "SUCCESS" else { continue }
            let detail = ["response", "error", "message"].compactMap { trimmed(document[$0]) }
            return ([status] + detail).joined(separator: " ")
        }
        return nil
    }

    // MARK: - Documents

    /// The whole output when it is JSON, otherwise every top-level object found
    /// between banner or log lines.
    static func jsonDocuments(in data: Data) -> [Any] {
        if let root = try? JSONSerialization.jsonObject(with: data) { return [root] }
        let bytes = [UInt8](data)
        var documents: [Any] = []
        var candidates = 0
        var index = 0
        while index < bytes.count, candidates < maximumScanCandidates {
            guard bytes[index] == UInt8(ascii: "{") else {
                index += 1
                continue
            }
            candidates += 1
            if let end = closingBrace(from: index, in: bytes),
               let object = try? JSONSerialization.jsonObject(with: Data(bytes[index...end])) {
                documents.append(object)
                index = end + 1
            } else {
                index += 1
            }
        }
        return documents
    }

    /// The brace closing the one at `start`, ignoring braces inside strings.
    private static func closingBrace(from start: Int, in bytes: [UInt8]) -> Int? {
        var depth = 0
        var inString = false
        var index = start
        while index < bytes.count {
            let byte = bytes[index]
            if inString {
                if byte == UInt8(ascii: "\\") {
                    index += 1
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
            } else if byte == UInt8(ascii: "\"") {
                inString = true
            } else if byte == UInt8(ascii: "{") {
                depth += 1
            } else if byte == UInt8(ascii: "}") {
                depth -= 1
                if depth == 0 { return index }
            }
            index += 1
        }
        return nil
    }

    /// Reads the groups into shared metrics. The Gemini group (or, failing
    /// that, the first group) fills the session and weekly slots; every other
    /// window rides as a labelled additional row.
    static func metrics(from groups: [AntigravityGroupReading], now: Date) -> UsageMetrics {
        let primaryIndex = groups.firstIndex { isGemini($0.name) } ?? 0
        let primary = groups[primaryIndex]
        var additional: [UsageLimit] = []
        for (index, group) in groups.enumerated() where index != primaryIndex {
            for window in [group.fiveHour, group.weekly].compactMap({ $0 }) {
                additional.append(limit(from: window, label: label(for: group.name, cadence: window.cadence)))
            }
        }
        return UsageMetrics(
            service: .antigravity,
            sessionLimit: primary.fiveHour.map { limit(from: $0, label: nil) },
            weeklyLimit: primary.weekly.map { limit(from: $0, label: nil) },
            additionalLimits: additional,
            lastUpdated: now
        )
    }

    // MARK: - Envelope

    private static func findGroups(in value: Any, depth: Int) -> [[String: Any]]? {
        guard depth <= maximumEnvelopeDepth else { return nil }
        if let text = value as? String {
            guard let data = text.data(using: .utf8),
                  let inner = try? JSONSerialization.jsonObject(with: data) else { return nil }
            return findGroups(in: inner, depth: depth + 1)
        }
        guard let object = value as? [String: Any] else { return nil }
        if let groups = object["groups"] as? [Any] {
            let objects = groups.compactMap { $0 as? [String: Any] }
            return objects.isEmpty ? nil : objects
        }
        for key in envelopeKeys {
            if let nested = object[key], let found = findGroups(in: nested, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    // MARK: - Groups and buckets

    private static func group(from object: [String: Any]) -> AntigravityGroupReading? {
        guard let name = trimmed(object["displayName"]) ?? trimmed(object["name"]),
              let buckets = object["buckets"] as? [Any] else {
            return nil
        }
        var fiveHour: AntigravityWindowReading?
        var weekly: AntigravityWindowReading?
        for case let bucket as [String: Any] in buckets {
            guard let cadence = cadence(of: bucket),
                  let used = usedPercent(of: bucket) else { continue }
            let reading = AntigravityWindowReading(
                cadence: cadence,
                usedPercent: used,
                resetTime: resetDate(
                    bucket["reset_time"] ?? bucket["resetTime"] ?? bucket["resets_at"] ?? bucket["resetsAt"]
                )
            )
            // The most constrained bucket speaks for its group: a group's
            // models share the window, and the lowest remainder blocks them.
            switch cadence {
            case .fiveHour:
                if fiveHour.map({ reading.usedPercent > $0.usedPercent }) ?? true { fiveHour = reading }
            case .weekly:
                if weekly.map({ reading.usedPercent > $0.usedPercent }) ?? true { weekly = reading }
            }
        }
        guard fiveHour != nil || weekly != nil else { return nil }
        return AntigravityGroupReading(name: name, fiveHour: fiveHour, weekly: weekly)
    }

    /// An explicit `window` wins, then the bucket identifier, then its display
    /// name. Anything that names neither cadence is dropped: a window length is
    /// never guessed.
    private static func cadence(of bucket: [String: Any]) -> AntigravityWindowReading.Cadence? {
        let candidates = [bucket["window"], bucket["bucketId"], bucket["displayName"]]
            .compactMap { trimmed($0)?.lowercased() }
        for candidate in candidates {
            if let cadence = cadence(from: candidate) { return cadence }
        }
        return nil
    }

    /// Whole-token match: `gemini-5h` is five-hour, `15h` and `17d` are not.
    private static func cadence(from text: String) -> AntigravityWindowReading.Cadence? {
        let flat = "-" + text.replacingOccurrences(of: "_", with: "-").replacingOccurrences(of: " ", with: "-") + "-"
        let fiveHourMarkers = ["5h", "5hr", "5-h", "5-hr", "5-hour", "5-hours", "five-hour", "fivehour", "session"]
        let weeklyMarkers = ["weekly", "7d", "7-day", "7-days", "week"]
        if fiveHourMarkers.contains(where: { flat.contains("-\($0)-") }) { return .fiveHour }
        if weeklyMarkers.contains(where: { flat.contains("-\($0)-") }) { return .weekly }
        return nil
    }

    /// `remaining_fraction` (agy 1.5.23), `remaining.remainingFraction`, or a
    /// bare `remainingFraction`. A reset-only
    /// bucket has neither and is skipped rather than shown as exhausted.
    private static func usedPercent(of bucket: [String: Any]) -> Double? {
        let remaining = bucket["remaining_fraction"]
            ?? (bucket["remaining"] as? [String: Any])?["remainingFraction"]
            ?? bucket["remainingFraction"]
        guard let fraction = finiteNumber(remaining), fraction >= 0, fraction <= 1 else { return nil }
        return ((1 - fraction) * 100 * 1_000).rounded() / 1_000
    }

    // MARK: - Mapping

    private static func limit(from window: AntigravityWindowReading, label: String?) -> UsageLimit {
        UsageLimit(
            used: window.usedPercent,
            total: 100,
            resetTime: window.resetTime,
            windowSeconds: window.cadence.seconds,
            periodKind: window.cadence.periodKind,
            label: label
        )
    }

    private static func isGemini(_ name: String) -> Bool {
        name.lowercased().contains("gemini")
    }

    private static func label(for group: String, cadence: AntigravityWindowReading.Cadence) -> String {
        let lowered = group.lowercased()
        if lowered.contains("claude") || lowered.contains("gpt") {
            switch cadence {
            case .fiveHour: return AntigravityCopy.claudeGPTSessionLabel
            case .weekly: return AntigravityCopy.claudeGPTWeeklyLabel
            }
        }
        switch cadence {
        case .fiveHour: return "\(group) 5-hour"
        case .weekly: return "\(group) weekly"
        }
    }

    // MARK: - Scalars

    private static func trimmed(_ value: Any?) -> String? {
        guard let raw = value as? String else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private static func finiteNumber(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber:
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let result = number.doubleValue
            return result.isFinite ? result : nil
        case let string as String:
            guard let result = Double(string.trimmingCharacters(in: .whitespacesAndNewlines)),
                  result.isFinite else { return nil }
            return result
        default:
            return nil
        }
    }

    /// An unused group reports the epoch (`1970-01-01T00:00:00Z`) for "no
    /// reset yet": that is no reset, not a date in 1970.
    private static func reset(_ date: Date) -> Date? {
        date.timeIntervalSince1970 > 0 ? date : nil
    }

    /// ISO 8601 (with or without fractional seconds) is preferred; a numeric
    /// epoch in seconds is the fallback. An unreadable reset drops only the
    /// reset, never the percentage.
    private static func resetDate(_ value: Any?) -> Date? {
        if let text = trimmed(value) {
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: text) { return reset(date) }
            let plain = ISO8601DateFormatter()
            plain.formatOptions = [.withInternetDateTime]
            if let date = plain.date(from: text) { return reset(date) }
        }
        guard let seconds = finiteNumber(value), seconds > 0, seconds <= maximumResetSeconds else {
            return nil
        }
        return Date(timeIntervalSince1970: seconds)
    }
}
