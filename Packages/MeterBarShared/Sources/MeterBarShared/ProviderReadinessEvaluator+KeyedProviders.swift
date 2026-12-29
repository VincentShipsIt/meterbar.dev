import Foundation

// Evaluators for the credential-backed providers: API keys, tokens and session cookies.

extension ProviderReadinessEvaluator {
    // MARK: GitHub Copilot

    public static func githubCopilot(_ input: GitHubCopilotReadinessInput) -> ProviderReadiness {
        let installed = ReadinessCheck(
            id: ReadinessCheckID.installed,
            title: "App required",
            level: .pass,
            detail: "No local Copilot app or CLI is read; only GitHub's documented billing API is used."
        )

        let configured = input.hasToken && input.hasUsername
            && (input.scope == .personal || input.hasOrganization)
        let auth: ReadinessCheck
        if configured {
            auth = ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: "Token and account",
                level: .pass,
                detail: "A fine-grained token and the billing account are configured (\(input.scope.displayName))."
            )
        } else {
            let missing = [
                input.hasToken ? nil : "token",
                input.hasUsername ? nil : "GitHub username",
                input.scope == .organization && !input.hasOrganization ? "organization" : nil
            ].compactMap { $0 }.joined(separator: ", ")
            auth = ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: "Token and account",
                level: .fail,
                detail: "Missing: \(missing).",
                recovery: "Add a fine-grained token with the Plan (user) read permission and your GitHub "
                    + "username in MeterBar Settings."
            )
        }

        let data: ReadinessCheck
        switch (configured, input.support) {
        case (false, _):
            data = ReadinessCheck(
                id: ReadinessCheckID.data,
                title: "Usage readable",
                level: .warn,
                detail: "Usage becomes readable once a token and account are configured."
            )
        case (true, nil):
            data = ReadinessCheck(
                id: ReadinessCheckID.data,
                title: "Usage readable",
                level: .warn,
                detail: "The account has not been checked yet.",
                recovery: "Run `meterbar refresh`, or refresh in the app."
            )
        case let (true, support?) where support.isQuota:
            data = ReadinessCheck(
                id: ReadinessCheckID.data,
                title: "Usage readable",
                level: .pass,
                detail: support.message
            )
        case let (true, support?):
            data = ReadinessCheck(
                id: ReadinessCheckID.data,
                title: "Usage readable",
                level: .warn,
                detail: support.message,
                recovery: "MeterBar does not guess an allowance for this account shape."
            )
        }
        return ProviderReadiness(
            provider: .githubCopilot,
            checks: [installed, auth, data, refreshCheck(input.refreshError)]
        )
    }

    // MARK: Claude Platform

    public static func claudePlatform(_ input: ClaudePlatformReadinessInput) -> ProviderReadiness {
        let installed = ReadinessCheck(
            id: ReadinessCheckID.installed,
            title: "App required",
            level: .pass,
            detail: "No local app or CLI is read; only the Claude Console billing endpoints are used."
        )
        let auth = ReadinessCheck(
            id: ReadinessCheckID.auth,
            title: "Console session",
            level: input.hasSessionKey ? .pass : .fail,
            detail: input.hasSessionKey
                ? "A platform.claude.com session cookie is configured."
                : "The platform.claude.com session cookie is missing.",
            recovery: input.hasSessionKey
                ? nil
                : "Paste the Cookie header from a signed-in platform.claude.com request in MeterBar Settings."
        )
        let data: ReadinessCheck
        switch (input.hasSessionKey, input.support) {
        case (false, _):
            data = ReadinessCheck(
                id: ReadinessCheckID.data,
                title: "Credit readable",
                level: .warn,
                detail: "API credit becomes readable once a Console session is configured."
            )
        case (true, nil):
            data = ReadinessCheck(
                id: ReadinessCheckID.data,
                title: "Credit readable",
                level: .warn,
                detail: "The account has not been checked yet.",
                recovery: "Run `meterbar refresh`, or refresh in the app."
            )
        case let (true, support?) where support.isReadable:
            data = ReadinessCheck(
                id: ReadinessCheckID.data,
                title: "Credit readable",
                level: .pass,
                detail: support.message
            )
        case let (true, support?):
            data = ReadinessCheck(
                id: ReadinessCheckID.data,
                title: "Credit readable",
                level: .warn,
                detail: support.message,
                recovery: "MeterBar does not guess a balance for this account shape."
            )
        }
        return ProviderReadiness(
            provider: .claudePlatform,
            checks: [installed, auth, data, refreshCheck(input.refreshError)]
        )
    }

    // MARK: Muse

    public static func museApp(_ input: MuseAppReadinessInput) -> ProviderReadiness {
        let installed = ReadinessCheck(
            id: ReadinessCheckID.installed,
            title: "App required",
            level: .pass,
            detail: "The Muse app is not read; only muse.ai is used."
        )
        let hasSession = input.hasCookie && !input.isRejected
        let auth = ReadinessCheck(
            id: ReadinessCheckID.auth,
            title: "muse.ai session",
            level: hasSession ? .pass : .fail,
            detail: hasSession
                ? "A muse.ai session cookie is configured."
                : input.hasCookie ? "The muse.ai session has expired." : "The muse.ai session cookie is missing.",
            recovery: hasSession
                ? nil
                : "Paste the Cookie header from a signed-in muse.ai request in MeterBar Settings."
        )
        let data: ReadinessCheck
        switch (hasSession, input.support) {
        case (false, _):
            data = ReadinessCheck(
                id: ReadinessCheckID.data,
                title: "Usage readable",
                level: .warn,
                detail: "Weekly usage becomes readable once a muse.ai session is configured."
            )
        case (true, nil):
            data = ReadinessCheck(
                id: ReadinessCheckID.data,
                title: "Usage readable",
                level: .warn,
                detail: "The account has not been checked yet.",
                recovery: "Run `meterbar refresh`, or refresh in the app."
            )
        case let (true, support?):
            data = ReadinessCheck(
                id: ReadinessCheckID.data,
                title: "Usage readable",
                level: support.isReadable ? .pass : .warn,
                detail: support.message
            )
        }
        return ProviderReadiness(
            provider: .museApp,
            checks: [installed, auth, data, refreshCheck(input.refreshError)]
        )
    }

    // MARK: Z.ai Coding Plan

    public static func zaiCodingPlan(_ input: ZaiCodingPlanReadinessInput) -> ProviderReadiness {
        let installed = ReadinessCheck(
            id: ReadinessCheckID.installed,
            title: "App required",
            level: .pass,
            detail: "No local Z.ai app or CLI is required."
        )
        let auth = ReadinessCheck(
            id: ReadinessCheckID.auth,
            title: "API key",
            level: input.hasAPIKey ? .pass : .fail,
            detail: input.hasAPIKey ? "Coding Plan API key is configured." : "Coding Plan API key is missing.",
            recovery: input.hasAPIKey ? nil : "Add your GLM Coding Plan API key in MeterBar Settings."
        )
        let data = ReadinessCheck(
            id: ReadinessCheckID.data,
            title: "Usage readable",
            level: input.hasAPIKey ? .pass : .warn,
            detail: input.hasAPIKey
                ? "Quota windows can be fetched from \(input.region.host)."
                : "Usage becomes readable after a Coding Plan API key is configured."
        )
        return ProviderReadiness(
            provider: .zaiCodingPlan,
            checks: [installed, auth, data, refreshCheck(input.refreshError)]
        )
    }

    // MARK: Kimi Code

    public static func kimiCode(_ input: KimiCodeReadinessInput) -> ProviderReadiness {
        let oauthUsable = input.credential == .ready
        let usable = oauthUsable || input.hasAPIKey

        let installed = ReadinessCheck(
            id: ReadinessCheckID.installed,
            title: "Sign-in source",
            level: input.credential == .notFound && !input.hasAPIKey ? .fail : .pass,
            detail: kimiSourceDetail(input),
            recovery: input.credential == .notFound && !input.hasAPIKey
                ? "Sign in with Kimi Code (`/login`), or add an API key in MeterBar Settings."
                : nil
        )

        let auth: ReadinessCheck
        if usable {
            auth = ReadinessCheck(
                id: ReadinessCheckID.auth,
                title: "Credentials",
                level: .pass,
                detail: oauthUsable
                    ? "Kimi Code sign-in is readable."
                    : "Kimi Code API key is configured."
            )
        } else {
            switch input.credential {
            case .expired:
                auth = ReadinessCheck(
                    id: ReadinessCheckID.auth,
                    title: "Credentials",
                    level: .fail,
                    detail: "The Kimi Code sign-in has expired.",
                    recovery: "Open Kimi Code and run `/login`, or add an API key in MeterBar Settings."
                )
            case .unreadable:
                auth = ReadinessCheck(
                    id: ReadinessCheckID.auth,
                    title: "Credentials",
                    level: .fail,
                    detail: "The Kimi Code credential file could not be read.",
                    recovery: "Run `/login` in Kimi Code to write a fresh credential."
                )
            case .notFound, .ready:
                auth = ReadinessCheck(
                    id: ReadinessCheckID.auth,
                    title: "Credentials",
                    level: .fail,
                    detail: "No Kimi Code sign-in or API key was found.",
                    recovery: "Sign in with Kimi Code (`/login`), or add an API key in MeterBar Settings."
                )
            }
        }

        let data = ReadinessCheck(
            id: ReadinessCheckID.data,
            title: "Usage readable",
            level: usable ? .pass : .warn,
            detail: usable
                ? "The 5-hour and weekly windows can be fetched from Kimi Code."
                : "Usage becomes readable once Kimi Code is signed in or an API key is set."
        )
        return ProviderReadiness(
            provider: .kimiCode,
            checks: [installed, auth, data, refreshCheck(input.refreshError)]
        )
    }

    private static func kimiSourceDetail(_ input: KimiCodeReadinessInput) -> String {
        switch (input.credential, input.hasAPIKey) {
        case (.notFound, false):
            return "No Kimi Code credential was found on this Mac."
        case (.notFound, true):
            return "Using an API key; no local Kimi Code sign-in is required."
        case (.ready, _):
            return "Kimi Code's official OAuth credential was found."
        case (.expired, _):
            return "Kimi Code's OAuth credential was found but has expired."
        case (.unreadable, _):
            return "A Kimi Code credential file exists but is not readable."
        }
    }
}
