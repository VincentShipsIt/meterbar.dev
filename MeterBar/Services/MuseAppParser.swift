import Foundation
import MeterBarShared

/// Reads what the muse.ai settings dialog reads: the signed-in page, its script
/// chunks and the subscription server action.
///
/// Meta publishes no usage API for Muse (the app and website; Muse Code is a
/// different product). Shapes come from CodexBar's muse.ai provider (a secondary
/// witness) and from the state names in the Muse macOS app. Anything unreadable
/// is a parse failure, never 0%.
///
///     POST https://muse.ai/        Next-Action: <id>
///       0:{"a":"$@1","f":"","q":"","i":false}
///       1:{"success":true,"subscription":{
///            "tier":{"name":"Maximum"},
///            "usage":{"state":"METERED","percentUsed":3,"resetsAt":1790634838},
///            "usageRowValueLabel":"3% used (2.8B tokens left)",
///            "topupBalance":60000000,"topupTotal":80000000}}
///
/// The action id changes with every deploy of the site, so it is looked up in
/// the page's script chunks when it is missing or no longer accepted.
nonisolated enum MuseAppParser {
    struct Reading {
        let metrics: UsageMetrics
        let support: MuseAppAccountSupport
        /// Provider data such as "Maximum". Memory only.
        let planName: String?
        /// "2.8B tokens left", when the site states an amount. Memory only.
        let tokensLeft: String?
    }

    static let weeklyWindowSeconds: TimeInterval = 7 * 24 * 60 * 60
    static let topUpLabel = "Additional tokens"

    // MARK: - Subscription

    static func reading(_ data: Data, now: Date) throws -> Reading {
        guard let subscription = subscriptionRow(in: data),
              let usage = subscription["usage"] as? [String: Any] else {
            throw ServiceError.parsingError(nil)
        }
        let plan = text((subscription["tier"] as? [String: Any])?["name"], maximumLength: 40)

        // The state decides first: a default 0 next to "UNLIMITED" is not 0% used.
        let weekly: UsageLimit?
        let support: MuseAppAccountSupport
        switch usage["state"] as? String {
        case "UNLIMITED":
            (weekly, support) = (nil, .unlimited)
        case "UNKNOWN":
            (weekly, support) = (nil, .notReported)
        default:
            guard let percent = number(usage["percentUsed"]), percent >= 0 else {
                throw ServiceError.parsingError(nil)
            }
            weekly = UsageLimit(
                used: min(100, percent),
                total: 100,
                resetTime: resetDate(usage["resetsAt"], now: now),
                windowSeconds: weeklyWindowSeconds,
                periodKind: .weekly
            )
            support = .readable
        }

        return Reading(
            metrics: UsageMetrics(
                service: .museApp,
                weeklyLimit: weekly,
                additionalLimits: weekly == nil ? [] : topUp(subscription).map { [$0] } ?? [],
                lastUpdated: now
            ),
            support: support,
            planName: plan,
            tokensLeft: weekly == nil ? nil : tokensLeft(subscription["usageRowValueLabel"])
        )
    }

    /// The flight row that carries `success: true` and a subscription.
    private static func subscriptionRow(in data: Data) -> [String: Any]? {
        for line in (String(bytes: data, encoding: .utf8) ?? "").split(whereSeparator: \.isNewline) {
            guard let colon = line.firstIndex(of: ":"),
                  colon != line.startIndex,
                  line[..<colon].allSatisfy(\.isHexDigit),
                  let row = try? JSONSerialization.jsonObject(
                      with: Data(line[line.index(after: colon)...].utf8)
                  ) as? [String: Any],
                  isTrue(row["success"]),
                  let subscription = row["subscription"] as? [String: Any] else {
                continue
            }
            return subscription
        }
        return nil
    }

    /// Purchased tokens sit outside the weekly allowance and never reset. The
    /// site reports balance and total in one unit, so their ratio is the
    /// provider's own. A used-up or absent top-up is not a limit.
    private static func topUp(_ subscription: [String: Any]) -> UsageLimit? {
        guard let balance = number(subscription["topupBalance"]),
              let total = number(subscription["topupTotal"]),
              total > 0, balance > 0, balance <= total else {
            return nil
        }
        return UsageLimit(
            used: (total - balance) / total * 100,
            total: 100,
            resetTime: nil,
            label: topUpLabel
        )
    }

    /// "3% used (2.8B tokens left)" → "2.8B tokens left". Matched strictly, so
    /// no other provider text can reach the card.
    static func tokensLeft(_ value: Any?) -> String? {
        guard let label = value as? String,
              let range = label.range(
                  of: #"(?<![\d.,])\d{1,4}(\.\d{1,3})?[KMBT]? tokens left"#,
                  options: .regularExpression
              ) else {
            return nil
        }
        return String(label[range])
    }

    /// Unix seconds. A date outside a plausible weekly window is left unknown
    /// and keeps the percentage.
    private static func resetDate(_ value: Any?, now: Date) -> Date? {
        guard let seconds = number(value) else { return nil }
        let date = Date(timeIntervalSince1970: seconds)
        let distance = date.timeIntervalSince(now)
        guard distance > -weeklyWindowSeconds, distance <= weeklyWindowSeconds + 24 * 60 * 60 else { return nil }
        return date
    }

    // MARK: - Page and chunks

    /// The site renders the landing page with HTTP 200 for an expired session.
    /// The state may sit in escaped flight data.
    static func isSignedOut(page: String) -> Bool {
        page.replacingOccurrences(of: "\\", with: "")
            .contains(#""user":{"kind":"loggedOut""#)
    }

    /// Script paths in page order, without duplicates.
    static func chunkPaths(in text: String) -> [String] {
        var seen: Set<String> = []
        return matches(chunkPattern, in: text)
            .compactMap(\.first)
            .filter { seen.insert($0).inserted }
            .map { "/_next/\($0)" }
    }

    /// `createServerReference("<id>",…,"fetchSubscriptionAction")`
    static func actionID(in script: String) -> String? {
        guard script.contains("\"fetchSubscriptionAction\"") else { return nil }
        return matches(actionPattern, in: script).first?.last
    }

    /// Some deploys keep the action in a settings module that loads on demand.
    /// One script names the module in a preload call, and one (often another)
    /// lists the module's files, so both halves are collected as scripts load.
    struct SettingsModules {
        private var names: [String] = []
        private var files: [String: [String]] = [:]

        mutating func scan(_ script: String) {
            names += MuseAppParser.matches(MuseAppParser.preloadPattern, in: script).compactMap(\.last)
            for match in MuseAppParser.matches(MuseAppParser.loaderPattern, in: script) where match.count == 3 {
                files[match[1], default: []] += MuseAppParser.chunkPaths(in: match[2])
            }
        }

        /// Script paths of every module named like a settings module.
        var chunkPaths: [String] {
            var seen: Set<String> = []
            return names.flatMap { files[$0] ?? [] }.filter { seen.insert($0).inserted }
        }
    }

    private static let chunkPattern = regex(#"static/(?:immutable/)?chunks/[A-Za-z0-9_~.-]+\.js"#)
    private static let actionPattern = regex(#""([0-9a-f]{40,128})",[^"]{0,200}"fetchSubscriptionAction""#)
    private static let preloadPattern = regex(#"\.A\((\d{1,12})\)\.then\(\(\{[^}]{0,400}Settings"#)
    private static let loaderPattern = regex(
        #"[,{\[](\d{1,12}),\w+=>\{\w+\.v\(\w+=>Promise\.all\(\[([^\]]{0,20000})"#
    )

    static func isActionID(_ value: String) -> Bool {
        (40...128).contains(value.count) && value.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    // MARK: - Scalars

    private static func regex(_ pattern: String) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern)
    }

    /// Each match as its whole text followed by its capture groups.
    private static func matches(_ regex: NSRegularExpression?, in text: String) -> [[String]] {
        guard let regex else { return [] }
        let source = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: source.length)).map { match in
            (0..<match.numberOfRanges).compactMap { index in
                let range = match.range(at: index)
                return range.location == NSNotFound ? nil : source.substring(with: range)
            }
        }
    }

    /// JSON `true` only; a numeric 1 is a different shape.
    private static func isTrue(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID() && number.boolValue
    }

    /// Finite JSON numbers only; a boolean or a string is unreadable.
    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite else {
            return nil
        }
        return number.doubleValue
    }

    private static func text(_ value: Any?, maximumLength: Int) -> String? {
        guard let string = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !string.isEmpty, string.count <= maximumLength else {
            return nil
        }
        return string
    }
}

/// Validates the `Cookie` header the user copies from a signed-in muse.ai
/// request. Browsers send empty cookies too, so one pair with a value is enough.
/// A value that could break out of the header is refused.
nonisolated enum MuseAppCookie {
    private static let maximumLength = 16_384

    static func normalized(_ pasted: String) -> String? {
        var text = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("cookie:") {
            text = String(text.dropFirst("cookie:".count)).trimmingCharacters(in: .whitespaces)
        }
        guard !text.isEmpty, text.count <= maximumLength,
              text.unicodeScalars.allSatisfy({ (0x20...0x7E).contains($0.value) }) else {
            return nil
        }
        let pairs = text.split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !pairs.isEmpty, pairs.allSatisfy({ pair in
            guard let equals = pair.firstIndex(of: "=") else { return false }
            return equals != pair.startIndex && !pair[..<equals].contains(" ")
        }), pairs.contains(where: { $0.firstIndex(of: "=") != $0.index(before: $0.endIndex) }) else {
            return nil
        }
        return pairs.joined(separator: "; ")
    }
}
