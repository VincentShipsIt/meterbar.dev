import Foundation
import MeterBarShared

/// The `agy` version gate. An `agy` older than print mode would read `/usage`
/// as an ordinary prompt, so the version is established before it is sent.
nonisolated enum AntigravityCLIVersion {
    /// A whole line: an update notice or a log line that merely mentions a
    /// version is not this binary's answer.
    private static let versionLine = try? NSRegularExpression(
        pattern: #"^(?:(?:agy|antigravity(?:[\s-]+cli)?)\s+)?(?:version\s+)?"# +
            #"v?(\d{1,6}\.\d{1,6}\.\d{1,6})(?:[-+][\w.]+)?(?:\s*\(.*\))?$"#,
        options: [.caseInsensitive]
    )

    /// True only for a clean exit naming `minimum` or newer. When several lines
    /// qualify, the lowest wins.
    static func isSupported(
        _ output: AntigravityProcessOutput,
        minimum: String = AntigravityCopy.minimumVersion
    ) -> Bool {
        guard output.termination == .exited(0) else { return false }
        let stdout = text(output.stdout)
        let answer = stdout.isEmpty ? text(output.stderr) : stdout
        let reported = answer
            .split(whereSeparator: \.isNewline)
            .compactMap { version(onLine: $0.trimmingCharacters(in: .whitespaces)) }
        guard let installed = reported.min(by: { $0.lexicographicallyPrecedes($1) }) else { return false }
        return !installed.lexicographicallyPrecedes(components(of: minimum))
    }

    private static func text(_ data: Data) -> String {
        // Lossy on purpose: the slice can end inside a character.
        // swiftlint:disable:next optional_data_string_conversion
        String(decoding: data.prefix(4_096), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func version(onLine line: String) -> [Int]? {
        let range = NSRange(line.startIndex..., in: line)
        guard let match = versionLine?.firstMatch(in: line, range: range),
              let number = Range(match.range(at: 1), in: line) else { return nil }
        return components(of: String(line[number]))
    }

    private static func components(of version: String) -> [Int] {
        version.split(separator: ".").compactMap { Int($0) }
    }
}
