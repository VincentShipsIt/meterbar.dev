import Foundation

/// The text a user pastes into a GitHub issue: a short header, then each
/// stored payload scrubbed, newest first.
///
/// The report is English on purpose. It goes to a maintainer, not to the
/// person who copied it, and it reads like a log; the Settings pane around it
/// is what is localized.
nonisolated enum CrashDiagnosticsReport {
    struct Environment: Sendable {
        var appVersion: String
        var osVersion: String
        var now: @Sendable () -> Date
    }

    /// GitHub rejects an issue or comment body past 65,536 characters. Stay
    /// under it with room for the person's own description.
    static let maximumCharacters = 60000

    /// `payloads` newest first. Returns nil when there is nothing to report.
    static func make(
        payloads: [StoredDiagnosticPayload],
        scrubber: DiagnosticsScrubber,
        environment: Environment
    ) -> String? {
        guard !payloads.isEmpty else {
            return nil
        }

        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withInternetDateTime]

        var sections: [String] = []
        for (index, payload) in payloads.enumerated() {
            sections.append("""
            ### Payload \(index + 1) of \(payloads.count), received \(stamp.string(from: payload.receivedAt))

            ```json
            \(scrubber.scrubPayload(payload.data))
            ```
            """)
        }

        func header(omitted: Int) -> String {
            var lines = [
                "## MeterBar diagnostics",
                "",
                "- App: \(environment.appVersion)",
                "- macOS: \(environment.osVersion)",
                "- Generated: \(stamp.string(from: environment.now()))",
                "- Source: MetricKit diagnostics collected on this Mac. Nothing was uploaded.",
                "- Home paths, user and host names, email addresses and credential-like values were removed locally. "
                    + "Read it before you post it.",
            ]
            if omitted > 0 {
                lines.append("- \(omitted) older payload\(omitted == 1 ? "" : "s") left out to fit a GitHub issue.")
            }
            return lines.joined(separator: "\n")
        }

        // Newest payloads first; stop before the body outgrows an issue. The
        // newest one is always included, even alone past the limit, because a
        // report without it would be empty.
        var kept: [String] = []
        var length = header(omitted: payloads.count).count
        for section in sections {
            let cost = section.count + 2
            if !kept.isEmpty, length + cost > maximumCharacters {
                break
            }
            kept.append(section)
            length += cost
        }
        let omitted = sections.count - kept.count
        return ([header(omitted: omitted)] + kept).joined(separator: "\n\n") + "\n"
    }
}
