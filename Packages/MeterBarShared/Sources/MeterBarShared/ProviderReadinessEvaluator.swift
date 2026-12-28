import Foundation

// MARK: - Evaluator

public enum ProviderReadinessEvaluator {
    // MARK: Claude Code

    public static func claudeCode(_ input: ClaudeReadinessInput) -> ProviderReadiness {
        let installed = ReadinessCheck(
            id: ReadinessCheckID.installed,
            title: "CLI installed",
            level: input.isCLIInstalled ? .pass : .fail,
            detail: input.isCLIInstalled
                ? "Claude Code CLI found on PATH."
                : "Claude Code CLI not found on PATH.",
            recovery: input.isCLIInstalled ? nil : "Install Claude Code, then run `claude login`."
        )

        let auth = claudeAuthCheck(input)

        let dataReady = input.isCLIInstalled && auth.level == .pass
        let data = ReadinessCheck(
            id: ReadinessCheckID.data,
            title: "Usage readable",
            level: dataReady ? .pass : .warn,
            detail: dataReady
                ? "Usage is readable via the Claude CLI."
                : "Usage becomes readable once the CLI is installed and signed in."
        )

        return ProviderReadiness(
            provider: .claudeCode,
            checks: [installed, auth, data, refreshCheck(input.refreshError)]
        )
    }

    private static func claudeAuthCheck(_ input: ClaudeReadinessInput) -> ReadinessCheck {
        let loginRecovery = "Run `claude login`."

        // Direct proof beats credential inspection: usage fetches run through
        // the `claude` CLI session, so a recent success means the sign-in
        // works — regardless of whether the legacy keychain blob is readable
        // (it usually isn't for the standard CLI-login flow).
        if input.hasRecentUsageFetch {
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: "Signed in",
                level: .pass,
                detail: "Signed in — usage was recently read through the Claude CLI session."
            )
        }

        if let data = input.credentialsJSON,
           let credentials = try? JSONDecoder().decode(ClaudeCredentialsFixture.self, from: data) {
            guard let accessToken = credentials.claudeAiOauth.accessToken?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !accessToken.isEmpty else {
                return ReadinessCheck(
                    id: ReadinessCheckID.auth,
                    title: "Signed in",
                    level: .fail,
                    detail: "Claude Code credentials do not contain a usable access token.",
                    recovery: loginRecovery
                )
            }

            if let expiresAt = credentials.claudeAiOauth.expiresAt,
               OAuthTokenExpiry.isExpired(unixTimestamp: expiresAt, now: input.now) {
                return ReadinessCheck(
                    id: ReadinessCheckID.auth,
                    title: "Signed in",
                    level: .fail,
                    detail: "Claude Code session has expired.",
                    recovery: loginRecovery
                )
            }

            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: "Signed in",
                level: .pass,
                detail: "Signed in to Claude Code."
            )
        }

        // No working fetch and no readable credentials. If the CLI is
        // installed this is inconclusive rather than a proven logout — the
        // CLI-login session isn't inspectable from here — so warn instead of
        // reporting a hard failure for a setup that may be perfectly healthy.
        if input.isCLIInstalled {
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: "Signed in",
                level: .warn,
                detail: "Sign-in not verified yet — no recent usage fetch and no readable credentials.",
                recovery: "Open MeterBar to trigger a refresh, or run `claude login` if usage stays empty."
            )
        }

        return ReadinessCheck(
            id: ReadinessCheckID.auth,
            title: "Signed in",
            level: .fail,
            detail: "Not signed in — no Claude Code credentials found.",
            recovery: loginRecovery
        )
    }

    // MARK: Codex CLI

    public static func codexCli(_ input: CodexReadinessInput) -> ProviderReadiness {
        // The app reads CODEX_HOME/auth.json directly and never execs `codex`, so a
        // missing binary is a soft warning rather than a hard failure.
        let installed = ReadinessCheck(
            id: ReadinessCheckID.installed,
            title: "CLI installed",
            level: input.isCLIInstalled ? .pass : .warn,
            detail: input.isCLIInstalled
                ? "Codex CLI found on PATH."
                : "Codex CLI not found on PATH (usage is still read from CODEX_HOME/auth.json).",
            recovery: input.isCLIInstalled
                ? nil
                : "Install the Codex CLI (`npm i -g @openai/codex`) to use `codex login`."
        )

        let auth = codexAuthCheck(input)

        let dataReady = input.authFileReadable && auth.level == .pass
        let data = ReadinessCheck(
            id: ReadinessCheckID.data,
            title: "Usage readable",
            level: dataReady ? .pass : .warn,
            detail: dataReady
                ? "Subscription usage is readable from CODEX_HOME/auth.json."
                : "Subscription usage requires a readable Codex OAuth login."
        )

        return ProviderReadiness(
            provider: .codexCli,
            checks: [installed, auth, data, refreshCheck(input.refreshError)]
        )
    }

    private static func codexAuthCheck(_ input: CodexReadinessInput) -> ReadinessCheck {
        let loginRecovery = "Run `codex login`."
        let title = "Signed in"

        guard input.authFileExists else {
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .fail,
                detail: "Not signed in — no CODEX_HOME/auth.json found.",
                recovery: loginRecovery
            )
        }

        guard input.authFileReadable, let data = input.authJSON else {
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .fail,
                detail: "CODEX_HOME/auth.json exists but could not be read.",
                recovery: "Check the permissions on CODEX_HOME/auth.json, then run `codex login`."
            )
        }

        guard let auth = try? JSONDecoder().decode(CodexAuthFixture.self, from: data) else {
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .fail,
                detail: "CODEX_HOME/auth.json could not be parsed.",
                recovery: loginRecovery
            )
        }

        guard let token = auth.tokens?.accessToken, !token.isEmpty else {
            if let apiKey = auth.openaiApiKey, !apiKey.isEmpty {
                return ReadinessCheck(
                    id: ReadinessCheckID.auth,
                    title: title,
                    level: .fail,
                    detail: "An OpenAI API key is present, but subscription quota requires a Codex OAuth login.",
                    recovery: loginRecovery
                )
            }
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .fail,
                detail: "Not signed in — no OAuth token in CODEX_HOME/auth.json.",
                recovery: loginRecovery
            )
        }

        if OAuthTokenExpiry.isExpired(jwt: token, now: input.now) {
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .fail,
                detail: "Codex access token has expired.",
                recovery: loginRecovery
            )
        }

        return ReadinessCheck(
            id: ReadinessCheckID.auth,
            title: title,
            level: .pass,
            detail: "Signed in to Codex."
        )
    }

    // MARK: Cursor

    public static func cursor(_ input: CursorReadinessInput) -> ProviderReadiness {
        let installed = ReadinessCheck(
            id: ReadinessCheckID.installed,
            title: "Installed",
            level: input.isInstalled ? .pass : .fail,
            detail: input.isInstalled
                ? "Cursor is installed."
                : "Cursor was not found on this Mac.",
            recovery: input.isInstalled ? nil : "Install Cursor and sign in."
        )

        let auth = cursorAuthCheck(input.database, isAppProcess: input.isAppProcess)

        let dataReadable = input.database != .notFound && input.database != .unreadable
        let data = ReadinessCheck(
            id: ReadinessCheckID.data,
            title: "Data readable",
            level: dataReadable ? .pass : .fail,
            detail: dataReadable
                ? "Cursor's local database is readable."
                : "Cursor's local database could not be read."
        )

        // Cursor's report is provider-wide and sits beside Grok's account-scoped
        // ones under xAI; the name keeps the two apart in titles and ids.
        return ProviderReadiness(
            identity: .cursorSubscription,
            checks: [installed, auth, data, refreshCheck(input.refreshError)],
            // MeterBar only refreshes a Cursor it could read, so an error means it was used.
            neverSetUp: (input.database == .notFound || input.database == .missingToken) && input.refreshError == nil
        )
    }

    private static func cursorAuthCheck(_ probe: CursorDatabaseProbe, isAppProcess: Bool) -> ReadinessCheck {
        let title = "Signed in"
        switch probe {
        case .tokenPresent:
            return ReadinessCheck(id: ReadinessCheckID.auth, title: title, level: .pass, detail: "Signed in to Cursor.")
        case .missingToken:
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .fail,
                detail: "Not signed in to Cursor.",
                recovery: "Open Cursor and sign in."
            )
        case .notFound:
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .fail,
                detail: "Cursor's local database was not found.",
                recovery: "Open Cursor and sign in."
            )
        case .unreadable:
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .fail,
                detail: "Cursor's local database could not be read.",
                recovery: "Check access to Cursor's local database, then rescan. "
                    + "If the problem persists, restart Cursor."
            )
        case .needsKeychainAccess where !isAppProcess:
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .warn,
                detail: "This command cannot read Cursor's encrypted sign-in. The MeterBar app has its own "
                    + "Keychain access.",
                recovery: "Check the Cursor connection in the app's xAI settings."
            )
        case .needsKeychainAccess:
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .fail,
                detail: "Cursor's encrypted sign-in needs Keychain access.",
                recovery: "Open xAI settings and choose Connect Cursor to allow access. "
                    + "Background refresh never prompts."
            )
        case .encryptedCredentialUnavailable:
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .fail,
                detail: "Cursor's encrypted sign-in could not be decrypted.",
                recovery: "Open Cursor and sign in again, then choose Connect Cursor in xAI settings."
            )
        case .expiredToken:
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .fail,
                detail: "Cursor's sign-in expired.",
                recovery: "Open Cursor and sign in again, then choose Connect Cursor in xAI settings."
            )
        case .invalidToken:
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .fail,
                detail: "Cursor's stored sign-in is invalid.",
                recovery: "Open Cursor and sign in again."
            )
        }
    }

    // MARK: OpenRouter

    public static func openRouter(_ input: OpenRouterReadinessInput) -> ProviderReadiness {
        let installed = ReadinessCheck(
            id: ReadinessCheckID.installed,
            title: "App required",
            level: .pass,
            detail: "No local OpenRouter app or CLI is required."
        )
        let auth = ReadinessCheck(
            id: ReadinessCheckID.auth,
            title: "API key",
            level: input.hasAPIKey ? .pass : .fail,
            detail: input.hasAPIKey ? "OpenRouter API key is configured." : "OpenRouter API key is missing.",
            recovery: input.hasAPIKey ? nil : "Add an API key in MeterBar Settings."
        )
        let data = ReadinessCheck(
            id: ReadinessCheckID.data,
            title: "Usage readable",
            level: input.hasAPIKey ? .pass : .warn,
            detail: input.hasAPIKey
                ? "Credits and per-key limits can be fetched from OpenRouter."
                : "Usage becomes readable after an API key is configured."
        )
        return ProviderReadiness(
            provider: .openRouter,
            checks: [installed, auth, data, refreshCheck(input.refreshError)]
        )
    }

    // MARK: Shared

    static func refreshCheck(_ error: String?, recovery: String? = nil) -> ReadinessCheck {
        guard let error, !error.isEmpty else {
            return ReadinessCheck(
                id: ReadinessCheckID.refresh,
                title: "Last refresh",
                level: .pass,
                detail: "No recent refresh errors."
            )
        }
        return ReadinessCheck(
            id: ReadinessCheckID.refresh,
            title: "Last refresh",
            level: .fail,
            detail: "Last refresh failed: \(error)",
            recovery: recovery
        )
    }
}

// MARK: - Minimal auth-file decoders

// Purpose-built decoders for just the fields readiness needs. The authoritative
// decoders live in the provider services (ClaudeCodeCredentials / CodexAuthFile);
// these read a couple of fields each so the pure core can be fixture-tested
// without linking the app-only models. Keep field mappings in sync if the auth
// file formats change.

struct ClaudeCredentialsFixture: Decodable {
    struct OAuth: Decodable {
        let accessToken: String?
        let expiresAt: Int64?
    }
    let claudeAiOauth: OAuth
}

struct CodexAuthFixture: Decodable {
    struct Tokens: Decodable {
        let accessToken: String?
        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
        }
    }
    let openaiApiKey: String?
    let tokens: Tokens?

    enum CodingKeys: String, CodingKey {
        case openaiApiKey = "OPENAI_API_KEY"
        case tokens
    }
}
