import Foundation

// Evaluators for the CLI- and app-backed providers: Muse Code, Antigravity and Grok.

extension ProviderReadinessEvaluator {
    // MARK: Muse Code

    public static func museCode(_ input: MuseCodeReadinessInput) -> ProviderReadiness {
        let installed = ReadinessCheck(
            id: ReadinessCheckID.installed,
            title: "Sign-in source",
            level: input.probe == .notSignedIn || input.probe == .disabled ? .fail : .pass,
            detail: museSourceDetail(input.probe),
            recovery: input.probe == .notSignedIn ? "Run `muse login`." : nil
        )
        let auth = ReadinessCheck(
            id: ReadinessCheckID.auth,
            title: "Credentials",
            level: input.probe == .ready || input.probe == .noSubscription ? .pass : .fail,
            detail: museAuthDetail(input.probe),
            recovery: museAuthRecovery(input.probe)
        )
        let readable = input.probe == .ready
        let data = ReadinessCheck(
            id: ReadinessCheckID.data,
            title: "Usage readable",
            level: readable ? .pass : .warn,
            detail: readable
                ? "Quota is read from the Muse CLI or the Muse account endpoint when the window reports usage."
                : museDataDetail(input.probe)
        )
        return ProviderReadiness(
            provider: .museCode,
            checks: [installed, auth, data, refreshCheck(input.refreshError)]
        )
    }

    private static func museSourceDetail(_ probe: MuseCodeCredentialProbe) -> String {
        switch probe {
        case .disabled:
            return "Muse Code is off."
        case .notSignedIn:
            return MuseCodeCopy.notSignedIn
        case .unreadable:
            return MuseCodeCopy.unreadable
        case .rejectedToken:
            return MuseCodeCopy.rejectedToken
        case .ready, .noSubscription, .needsConnect, .needsKeychainAccess:
            return "Muse CLI OAuth sign-in was found."
        }
    }

    private static func museAuthDetail(_ probe: MuseCodeCredentialProbe) -> String {
        switch probe {
        case .ready:
            return "Muse Code sign-in is readable."
        case .noSubscription:
            return MuseCodeCopy.noSubscription
        case .needsKeychainAccess:
            return MuseCodeCopy.needsKeychainAccess
        case .needsConnect:
            return MuseCodeCopy.needsConnect
        case .rejectedToken:
            return MuseCodeCopy.rejectedToken
        case .unreadable:
            return MuseCodeCopy.unreadable
        case .notSignedIn:
            return MuseCodeCopy.notSignedIn
        case .disabled:
            return "Muse Code is off."
        }
    }

    private static func museAuthRecovery(_ probe: MuseCodeCredentialProbe) -> String? {
        switch probe {
        case .ready, .noSubscription:
            return nil
        case .notSignedIn, .rejectedToken, .unreadable:
            return "Run `muse login`."
        case .needsKeychainAccess, .needsConnect:
            return "Choose Connect Muse Code and select Always Allow."
        case .disabled:
            return "Turn on Muse Code in Providers settings."
        }
    }

    private static func museDataDetail(_ probe: MuseCodeCredentialProbe) -> String {
        switch probe {
        case .noSubscription:
            return MuseCodeCopy.noSubscription
        case .needsKeychainAccess:
            return MuseCodeCopy.needsKeychainAccess
        case .needsConnect:
            return MuseCodeCopy.needsConnect
        case .ready:
            return "Quota is read from the Muse CLI or the Muse account endpoint when the window reports usage."
        case .notSignedIn, .rejectedToken, .unreadable, .disabled:
            return "Usage becomes readable once Muse Code is signed in and the token can be read."
        }
    }

    // MARK: Antigravity

    public static func antigravity(_ input: AntigravityReadinessInput) -> ProviderReadiness {
        let installed = ReadinessCheck(
            id: ReadinessCheckID.installed,
            title: "Antigravity CLI",
            level: input.probe == .installed ? .pass : .fail,
            detail: antigravityInstalledDetail(input.probe),
            recovery: input.probe == .notInstalled ? "Install the Antigravity CLI (`agy`)." : nil
        )
        let (auth, data) = antigravitySignInAndData(input)
        return ProviderReadiness(
            provider: .antigravity,
            checks: [installed, auth, data, refreshCheck(input.refreshError)]
        )
    }

    /// Sign-in and usage rows. A sign-in rejection fails the setup check so the
    /// provider lands in the "Finish setup" list; any other refresh failure
    /// fails the usage row; without a reading, neither row claims a pass.
    private static func antigravitySignInAndData(
        _ input: AntigravityReadinessInput
    ) -> (auth: ReadinessCheck, data: ReadinessCheck) {
        let waiting = "Usage becomes readable once the Antigravity CLI is installed and signed in."
        let usageDetail = "Quota is read from `agy -p /usage --output-format json`, "
            + "which needs agy \(AntigravityCopy.minimumVersion) or later."
        func auth(_ level: ReadinessLevel, _ detail: String, _ recovery: String? = nil) -> ReadinessCheck {
            ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: "Sign-in",
                level: level,
                detail: detail,
                recovery: recovery
            )
        }
        func data(_ level: ReadinessLevel, _ detail: String, _ recovery: String? = nil) -> ReadinessCheck {
            ReadinessCheck(
                id: ReadinessCheckID.data,
                title: "Usage readable",
                level: level,
                detail: detail,
                recovery: recovery
            )
        }

        guard input.probe == .installed else {
            return (
                auth(.warn, "Sign-in is checked once the Antigravity CLI is installed."),
                data(.warn, waiting)
            )
        }
        if let error = input.refreshError, !error.isEmpty {
            if error.lowercased().contains("not authenticated") {
                return (
                    auth(.fail, AntigravityCopy.notSignedIn, "Run `agy` once to sign in, then refresh."),
                    data(.warn, waiting)
                )
            }
            let unconfirmed = auth(.warn, "Sign-in is not confirmed: the last `agy` run did not return usage.")
            // A slow run is retried, not set up again.
            if error.lowercased().contains("timed out") {
                return (
                    unconfirmed,
                    data(.warn, "The last `agy` run timed out. MeterBar will retry on the next refresh.")
                )
            }
            return (
                unconfirmed,
                data(
                    .fail,
                    "Usage could not be read. " + usageDetail,
                    "Run `agy -p /usage --output-format json` in a terminal to see what it reports "
                        + "(agy \(AntigravityCopy.minimumVersion) or later is required), then refresh."
                )
            )
        }
        guard input.hasUsage else {
            return (
                auth(
                    .warn,
                    "Sign-in is confirmed by the first successful refresh. "
                        + "MeterBar never reads Antigravity credentials."
                ),
                data(.warn, usageDetail)
            )
        }
        return (
            auth(.pass, "MeterBar never reads Antigravity credentials. `agy` uses its own sign-in."),
            data(.pass, usageDetail)
        )
    }

    private static func antigravityInstalledDetail(_ probe: AntigravityCLIProbe) -> String {
        switch probe {
        case .disabled: return "Antigravity is off."
        case .notInstalled: return AntigravityCopy.notInstalled
        case .installed: return "The Antigravity CLI (`agy`) was found."
        }
    }

    // MARK: Grok

    /// Grok is read by driving a subprocess, so "installed and signed in" is not
    /// the whole story: the agent can start and still refuse, hang, or answer in
    /// a shape MeterBar cannot read. The last refresh failure therefore feeds the
    /// setup checks too, so the row that is actually wrong is the row that
    /// carries the advice.
    public static func grok(_ input: GrokReadinessInput) -> ProviderReadiness {
        let failure = input.refreshError.flatMap(GrokRefreshFailure.init(message:))
        return ProviderReadiness(
            identity: .provider(.xai),
            checks: [
                grokInstalledCheck(input, failure: failure),
                grokAuthCheck(input, failure: failure),
                grokDataCheck(input, failure: failure),
                refreshCheck(input.refreshError, recovery: failure?.recovery)
            ],
            // Like Cursor: installed but never signed in is not a choice to use it.
            neverSetUp: input.brokenCLILink == nil && !input.authFileExists
        )
    }

    private static func grokInstalledCheck(
        _ input: GrokReadinessInput,
        failure: GrokRefreshFailure?
    ) -> ReadinessCheck {
        let title = "CLI installed"
        if !input.isCLIInstalled, let link = input.brokenCLILink {
            return ReadinessCheck(
                id: ReadinessCheckID.installed,
                title: title,
                level: .fail,
                detail: "The Grok Build install is broken: \(link) points to a file that no longer exists.",
                recovery: "Reinstall Grok Build."
            )
        }
        guard input.isCLIInstalled else {
            return ReadinessCheck(
                id: ReadinessCheckID.installed,
                title: title,
                level: .fail,
                detail: "Grok Build CLI not found on PATH or in the usual install directories.",
                // Everyone who reaches this row while signed in has already
                // installed Grok Build — the binary just landed somewhere
                // launchd's PATH cannot see. Lead with "install it" for the
                // genuinely-missing case, but name the link that fixes the
                // custom-directory one rather than making them guess. (#586)
                recovery: "Install Grok Build, then run `grok login`. "
                    + "Already installed elsewhere? Link it: "
                    + "`ln -s <path>/grok ~/.local/bin/grok`."
            )
        }

        // Found on PATH but unusable as an agent: report it here rather than
        // letting a bare "installed ✓" sit above a failing usage row.
        switch failure {
        case .agentStartFailed:
            return ReadinessCheck(
                id: ReadinessCheckID.installed,
                title: title,
                level: .fail,
                detail: "Grok Build CLI was found, but the agent could not be started.",
                recovery: failure?.recovery
            )
        case .unsupportedVersion:
            return ReadinessCheck(
                id: ReadinessCheckID.installed,
                title: title,
                level: .fail,
                detail: "This Grok Build version does not support the billing request MeterBar uses.",
                recovery: failure?.recovery
            )
        default:
            return ReadinessCheck(
                id: ReadinessCheckID.installed,
                title: title,
                level: .pass,
                detail: "Grok Build CLI found on PATH."
            )
        }
    }

    private static func grokAuthCheck(
        _ input: GrokReadinessInput,
        failure: GrokRefreshFailure?
    ) -> ReadinessCheck {
        let title = "Signed in"
        let loginRecovery = "Run `grok login`."

        guard input.authFileReadable else {
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .fail,
                detail: input.authFileExists
                    ? "Grok Build cached login exists but could not be read."
                    : "Not signed in — no Grok Build cached login found.",
                recovery: loginRecovery
            )
        }

        // The cached login file is present, but the agent itself rejected it —
        // the file's existence is only ever a hint, never proof of a session.
        if failure == .notSignedIn {
            return ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: title,
                level: .fail,
                detail: "Grok Build rejected the cached login.",
                recovery: loginRecovery
            )
        }

        return ReadinessCheck(
            id: ReadinessCheckID.auth,
            title: title,
            level: .pass,
            detail: "A readable Grok Build cached login is available."
        )
    }

    private static func grokDataCheck(
        _ input: GrokReadinessInput,
        failure: GrokRefreshFailure?
    ) -> ReadinessCheck {
        let title = "Usage readable"
        guard input.isCLIInstalled, input.authFileReadable else {
            return ReadinessCheck(
                id: ReadinessCheckID.data,
                title: title,
                level: .warn,
                detail: "Usage becomes readable once Grok Build is installed and signed in."
            )
        }

        switch failure {
        case .unparseableResponse:
            return ReadinessCheck(
                id: ReadinessCheckID.data,
                title: title,
                level: .fail,
                detail: "Grok Build answered in a format MeterBar could not read.",
                recovery: failure?.recovery
            )
        case .agentTimedOut:
            return ReadinessCheck(
                id: ReadinessCheckID.data,
                title: title,
                level: .warn,
                detail: "Grok Build did not answer the billing request in time.",
                recovery: failure?.recovery
            )
        case .agentStartFailed, .unsupportedVersion, .notSignedIn, .requestFailed:
            return ReadinessCheck(
                id: ReadinessCheckID.data,
                title: title,
                level: .warn,
                detail: "Usage could not be read on the last refresh.",
                recovery: failure?.recovery
            )
        case nil:
            return ReadinessCheck(
                id: ReadinessCheckID.data,
                title: title,
                level: .pass,
                detail: "Session and weekly usage are readable through the Grok Build ACP billing method."
            )
        }
    }
}
