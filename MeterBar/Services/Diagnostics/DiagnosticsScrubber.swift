import Foundation

// MARK: - DiagnosticsIdentity

/// What identifies this Mac and its owner. Injected so the scrubber's tests can
/// prove it against a made-up person instead of whoever runs them.
nonisolated struct DiagnosticsIdentity: Equatable, Sendable {
    static var current: DiagnosticsIdentity {
        var names = Host.current().names
        names.append(ProcessInfo.processInfo.hostName)
        names.append(contentsOf: names.compactMap { $0.split(separator: ".").first.map(String.init) })
        return DiagnosticsIdentity(
            homeDirectory: NSHomeDirectory(),
            userName: NSUserName(),
            fullName: NSFullUserName(),
            hostNames: Array(Set(names))
        )
    }

    var homeDirectory: String
    var userName: String
    var fullName: String
    var hostNames: [String]
}

// MARK: - DiagnosticsScrubber

/// Removes personal and credential-like data from diagnostics text before it
/// leaves the app on the pasteboard.
///
/// MetricKit payloads are Apple's own format and mostly hold addresses, binary
/// names and UUIDs, which stay. The free-text fields (termination reasons,
/// paths, messages) can carry anything the process touched, so every string in
/// the payload, keys included, goes through the same rules:
///
/// 1. the owner's home directory, user name, full name and host names;
/// 2. any other `/Users/<name>` path and any `.local` Bonjour host name;
/// 3. email addresses;
/// 4. credentials: `Bearer` values, well-known token prefixes, JWTs,
///    `key = value` pairs whose key names a secret, and long high-entropy blobs.
///
/// Scrubbing is idempotent, and replacements never contain a quote or
/// backslash, so a scrubbed JSON string stays valid JSON.
nonisolated struct DiagnosticsScrubber: Sendable {
    // MARK: Lifecycle

    init(identity: DiagnosticsIdentity = .current) {
        self.identity = identity
    }

    // MARK: Internal

    static let redacted = "<redacted>"
    static let userPlaceholder = "<user>"
    static let hostPlaceholder = "<host>"
    static let emailPlaceholder = "<email>"

    let identity: DiagnosticsIdentity

    /// Scrubs one payload. A JSON payload is parsed, every string scrubbed and
    /// the result printed with sorted keys, so the same payload always yields
    /// the same report. Anything else is scrubbed as plain text.
    func scrubPayload(_ data: Data) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return scrub(Self.text(of: data))
        }
        let cleaned = scrubValue(object)
        guard JSONSerialization.isValidJSONObject(cleaned),
              let printed = try? JSONSerialization.data(
                  withJSONObject: cleaned,
                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              )
        else {
            return scrub(Self.text(of: data))
        }
        return Self.text(of: printed)
    }

    func scrub(_ text: String) -> String {
        var result = text
        result = replaceIdentity(in: result)
        result = Self.replace(Self.bonjourHost, in: result, with: Self.hostPlaceholder)
        result = Self.email.stringByReplacingMatches(
            in: result, options: [], range: result.fullRange, withTemplate: Self.emailPlaceholder
        )
        return redactCredentials(in: result)
    }

    // MARK: Private

    private static let userPath = regex(#"/Users/(?!<user>)[^/\s"'\\:;,]+"#)
    private static let bonjourHost = regex(#"\b[A-Za-z0-9][A-Za-z0-9-]*\.local\b"#, [.caseInsensitive])
    private static let email = regex(#"[A-Za-z0-9._%+\-]+@[A-Za-z0-9\-]+(?:\.[A-Za-z0-9\-]+)+"#)

    /// Well-known token shapes. Each needs enough characters after its prefix
    /// that ordinary words and symbols never match.
    private static let tokenShapes: [NSRegularExpression] = [
        regex(#"\bBearer\s+[A-Za-z0-9._~+/=\-]{8,}"#, [.caseInsensitive]),
        regex(#"\bBasic\s+[A-Za-z0-9+/=]{12,}"#),
        regex(#"\bey[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}"#),
        regex(#"\b(?:sk|pk|rk|xai|gsk|key)-[A-Za-z0-9_\-]{12,}"#),
        regex(#"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}"#),
        regex(#"\bgithub_pat_[A-Za-z0-9_]{20,}"#),
        regex(#"\b(?:xox[abprs]|AKIA|ASIA|AIza)[A-Za-z0-9\-_]{12,}"#),
    ]

    private static let credentialNames =
        #"(?:api[_\-]?key|apikey|secret|token|passw(?:or)?d|passwd|authorization|cookie|credential|"#
            + #"session[_\-]?key|private[_\-]?key)"#

    /// A JSON key that names a credential, so its value goes whatever it looks like.
    private static let credentialKey = regex(credentialNames, [.caseInsensitive])

    /// `api_key = value`, `"password": "value"`, `Cookie: value`. The key stays
    /// so a maintainer can see a secret was present; the value goes.
    private static let secretAssignment = regex(
        #"(?i)(\b[\w.\-]*"#
            + credentialNames
            + #"[\w.\-]*"?\s*[=:]\s*)"#
            // A quoted value is redacted whole, spaces and escaped quotes
            // included, or to the end of the line if the quote never closes;
            // an unquoted one runs to the next separator.
            + #"(?:(")(?:\\.|[^"\\\n])++\\?(?:"|(?=\n|\z))"#
            + #"|(')(?:\\.|[^'\\\n])++\\?(?:'|(?=\n|\z))"#
            + #"|(["']?)[^\s"',;&]{3,})"#
    )

    /// 40+ characters of base64/hex-looking text. Whether it is a secret is
    /// decided by `looksLikeSecret`, so UUIDs, hex addresses and mangled Swift
    /// symbols are left alone.
    private static let longBlob = regex(#"[A-Za-z0-9+/_$]{40,}={0,2}"#)

    private static func replace(_ pattern: NSRegularExpression, in text: String, with template: String) -> String {
        pattern.stringByReplacingMatches(in: text, options: [], range: text.fullRange, withTemplate: template)
    }

    private static func text(of data: Data) -> String {
        String(bytes: data, encoding: .utf8) ?? ""
    }

    private static func regex(_ pattern: String, _ options: NSRegularExpression.Options = []) -> NSRegularExpression {
        do {
            return try NSRegularExpression(pattern: pattern, options: options)
        } catch {
            preconditionFailure("Invalid diagnostics scrubber pattern \(pattern): \(error)")
        }
    }

    private static func looksLikeSecret(_ candidate: Substring) -> Bool {
        // Swift symbols are long, mixed-case and contain digits too, and a
        // symbolicated frame is exactly what a maintainer needs.
        if candidate.hasPrefix("$s") || candidate.hasPrefix("_$s") || candidate.hasPrefix("$S") {
            return false
        }
        let hasUpper = candidate.contains { $0.isUppercase }
        let hasLower = candidate.contains { $0.isLowercase }
        let hasDigit = candidate.contains { $0.isNumber }
        // Pure hex is a digest or an address; keep fixed-width ones that are
        // not 64-char-secret-shaped by requiring mixed character classes, with
        // one exception: 64+ hex characters is a key-length value.
        let isHex = candidate.allSatisfy(\.isHexDigit)
        if isHex {
            return candidate.count >= 64
        }
        return (hasUpper || hasLower) && (hasDigit || (hasUpper && hasLower))
    }

    private func scrubValue(_ value: Any) -> Any {
        switch value {
        case let string as String:
            return scrub(string)
        case let array as [Any]:
            return array.map(scrubValue)
        case let dictionary as [String: Any]:
            var cleaned: [String: Any] = [:]
            for (key, inner) in dictionary {
                // Two keys can collapse onto one scrubbed name; keep both values
                // rather than silently dropping one.
                var name = scrub(key)
                while cleaned[name] != nil { name += "'" }
                let namesCredential = Self.credentialKey.firstMatch(in: key, range: key.fullRange) != nil
                cleaned[name] = namesCredential && !(inner is NSNull) ? Self.redacted : scrubValue(inner)
            }
            return cleaned
        default:
            return value
        }
    }

    private func replaceIdentity(in text: String) -> String {
        var result = text
        let home = identity.homeDirectory
        if home.count > 1, home != "/" {
            // Only at a path boundary: `/Users/jane` must not match in `/Users/janedoe`.
            let escaped = NSRegularExpression.escapedPattern(for: home)
            let pattern = Self.regex(escaped + #"(?![\p{L}\p{N}_\-]|\.[\p{L}\p{N}])"#)
            result = Self.replace(pattern, in: result, with: "~")
        }
        // Before the account name, which would leave `-doe` behind in `/Users/jane-doe`.
        result = Self.replace(Self.userPath, in: result, with: "/Users/\(Self.userPlaceholder)")
        // Whole words only: a host named `Mac` must not rewrite `refreshMacUsage`.
        for host in identity.hostNames where host.count >= 3 {
            result = replacingWord(host, in: result, with: Self.hostPlaceholder)
        }
        if identity.fullName.count >= 3 {
            result = result.replacingOccurrences(of: identity.fullName, with: Self.userPlaceholder)
        }
        // A two-letter account name would shred ordinary words, and the path
        // rule already catches it wherever it appears as a directory.
        if identity.userName.count >= 3 {
            result = replacingWord(identity.userName, in: result, with: Self.userPlaceholder)
        }
        return result
    }

    private func replacingWord(_ word: String, in text: String, with placeholder: String) -> String {
        let escaped = NSRegularExpression.escapedPattern(for: word)
        let pattern = Self.regex("(?<![A-Za-z0-9])\(escaped)(?![A-Za-z0-9])", [.caseInsensitive])
        return Self.replace(pattern, in: text, with: NSRegularExpression.escapedTemplate(for: placeholder))
    }

    private func redactCredentials(in text: String) -> String {
        var result = text
        for shape in Self.tokenShapes {
            result = Self.replace(shape, in: result, with: Self.redacted)
        }
        result = Self.replace(Self.secretAssignment, in: result, with: "$1$2$3$4\(Self.redacted)$2$3")
        return redactBlobs(in: result)
    }

    private func redactBlobs(in text: String) -> String {
        let matches = Self.longBlob.matches(in: text, options: [], range: text.fullRange)
        guard !matches.isEmpty else {
            return text
        }
        var result = text
        // Back to front so earlier ranges stay valid while later ones change length.
        for match in matches.reversed() {
            guard let range = Range(match.range, in: result), Self.looksLikeSecret(result[range]) else {
                continue
            }
            result.replaceSubrange(range, with: Self.redacted)
        }
        return result
    }
}

private extension String {
    nonisolated var fullRange: NSRange { NSRange(startIndex..., in: self) }
}
