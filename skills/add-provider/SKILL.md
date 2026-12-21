---
name: add-provider
description: Plan or implement a MeterBar provider integration with verified source contracts, safe credentials, offline fixtures, and app/widget/CLI parity. Use for adding a provider or auditing a provider addition; does not authorize a new provider, credential access, or unsupported integrations.
---

# Add a MeterBar provider

Deliver a provider whose supported account shapes, quota meaning and failure states agree across MeterBar's surfaces. A provider service that fetches successfully is only one part of this outcome.

## Establish the contract before code

Read `AGENTS.md`, `.agents/memory/MEMORY.md`, `providers.md`, `conventions.md` and the complete issue contract. Provider additions need explicit task authorization; the repository's default deferral still applies. For a decision-complete issue, implement its settled choices and escalate gaps rather than redesigning the feature.

Research the provider's **first-party documentation, official client/plugin source and API schema first**. Record source URLs, revision/API version, verification date, auth scopes, request/response shape, account coverage, quota/reset units, pagination bounds and rate limits on the issue. Distinguish a documented public API from a first-party internal endpoint. A provider marketing plan is not proof of an API allowance.

Compare the relevant [CodexBar integration](https://github.com/steipete/CodexBar) as a secondary implementation witness after establishing the first-party contract. Note disagreements and fixture coverage; do not copy its credentials, assume its endpoint is supported, or treat its denominator/reset assumptions as evidence. If only an unofficial endpoint exists, state the maintenance risk and resolve feasibility in the issue before implementation.

Produce a support matrix for personal/managed/organization plans, documented quota, usage-only, unsupported account shape, missing permission, missing/expired/rejected credentials and malformed/drifted payloads. If no denominator is documented, report usage-only or unavailable with an authored reason. Never invent a cap from pricing, CLI/TUI prose or another account's entitlement. Unsupported optional integrations must be explicit capability decisions, not placeholders promising future support.

Set the credential/storage boundary now: approved credential source and precedence, provider-owned login/refresh, minimum scopes, allowed hosts, non-secret settings needed by CLI, and fields permitted in shared cache. Keep secrets in Keychain or read-only provider-owned storage; never write tokens, raw bodies or billing detail to fixtures, logs, diagnostics, errors or app-group state. Don't scan unrelated credentials or initiate login/refresh to prove feasibility. Credential-gated live probes require existing authorization and an available test account; record absence honestly.

## Choose a current implementation lane

Search open issues/PRs before claiming the surface. Record owned paths on the issue and work in your own checkout or worktree outside the repository; preserve active work. Before adding a pattern, read three comparable service/parser/settings implementations on the chosen base and their tests. Pick the closest match; their credential and account models differ, so copy only the applicable seam:

- One user-entered key: `ZaiCodingPlanService`, `OpenRouterService`, with `ProviderAPIKeyStore`, `SingleKeyProviderSettingsSection` and `ProviderSharedSettings` (non-secret choices shared with the CLI).
- Another tool's sign-in, read-only: `KimiCodeService`, `MuseCodeService`.
- An official CLI that reports usage: `GrokCLIUsageService`, `AntigravityService`.
- A dollar counter or budget: `GitHubCopilotService`, `ClaudePlatformService`.

Lessons those integrations already paid for:

- Another tool's sign-in file is read-only. Never send an expired token, and never refresh it on the tool's behalf. Never reuse another CLI's OAuth token where the provider documents a token of its own.
- An authentication failure can arrive inside an HTTP 200 envelope. Check the envelope before parsing.
- Choose hosts and regions from a closed list, never from free text.
- Keep an unknown unit or cadence neutral, and omit a limit that has no cap. Only a budget proven to apply to this account becomes a bar.

Resolve consequential support and authentication choices before writing code.

## Implement and prove parity

Use [the parity map](references/parity.md) during implementation and again before delivery. Every row ends in one of two states:

- **Implemented**, with evidence. A generic path that already covers the provider counts once a focused assertion proves it.
- **Excluded**, with the reason. The reason names what the provider lacks, such as no documented endpoint, no local log or no account identity. "Not done yet" is not a reason; finish it, or get the gap agreed on the issue.

Nothing is left blank or silently skipped. Usage and cost history, pricing, routing, sharing, public profile, iCloud sync, `meterbar cost`, `serve` and multi-account are mandatory rows, the same as the app, widget, CLI, diagnostics, settings and notifications.

Features with a matrix column are recorded in the [README feature matrix](../../README.md#provider-feature-matrix): add the provider's row to each table and a numbered note for each "No". `ProviderFeatureMatrixTests` compares it with the code and fails on a missing provider, a wrong cell or an unexplained "No". Put the outcome and evidence of every other parity row in the PR description, and the source-level reason in `.agents/memory/providers.md`. If the provider brings a feature the matrix does not have, add a column and fill it for every provider.

Keep parsing pure and fixture-tested. Tolerate optional fields and documented numeric variants, reject unreadable shapes as parse drift, leave unknown cadence neutral, and omit uncapped/invalid limits. Maintain last-good metrics on refresh failure; distinguish auth rejection from parsing, transient transport and unsupported accounts. Disabled providers must perform no credential reads or network requests. New providers are opt-in, including existing installations whose stored hidden-provider set predates the new case.

Use `ServiceSupport` transport/isolation patterns and injectable dependencies. Apply `@Published` state on the main actor; do I/O/parsing off it. Preserve shared cache encoding/date strategy and stable CLI JSON tokens. Additional quota windows must survive generic row planning rather than disappearing behind a primary-window assumption. Safe errors and parse health must explain drift without including provider text.

Build redacted, deterministic fixtures from the first-party schema or authorized captures; label documented/synthetic versus live-captured provenance. Cover complete, missing, null, numeric-string, unknown enum/unit, invalid denominator/nonfinite values, malformed JSON, empty/unreadable payloads, reset boundaries, credential expiry, auth/envelope errors, rate limits, pagination and foreign-account/unit filtering as applicable. Service tests assert host/headers/request bounds, secret redaction, disabled-provider behavior and stale-cache preservation. Fixtures cannot prove live account entitlement.

## Verify and report delivery gates

Run tests on a machine with full Xcode; Command Line Tools lack XCTest. Never replace XCTest, SwiftUI or the toolchain with shims to turn an unavailable verification gate into a pass.

Use the repository's installed format/lint tools without reformatting unrelated files. Review `.swiftformat`, `.swiftlint.yml`, `Config/AppCode.xcconfig` and `.github/workflows/ci.yml` for current commands/toolchain. Run:

```sh
swiftformat --lint <changed Swift paths>
swiftlint lint --strict --quiet
xcodebuild test -project MeterBar.xcodeproj -scheme MeterBar \
  -only-testing:MeterBarTests/<affected test class>
xcodebuild -project MeterBar.xcodeproj -scheme MeterBarCLI build
xcodebuild -project MeterBar.xcodeproj -scheme MeterBar -configuration Debug \
  -destination 'generic/platform=macOS' CODE_SIGN_IDENTITY='-' \
  CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO build
xcodebuild -project MeterBar.xcodeproj -scheme MeterBar -configuration Release \
  -destination 'generic/platform=macOS' ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO \
  CODE_SIGN_IDENTITY='-' CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO build
```

The Xcode scheme builds the real app and widget extension; confirm both in build output. Run `scripts/verify-build-identities.sh`, `scripts/test-cli-json-smoke.sh` and `scripts/verify-cli-json-smoke.sh <built CLI>` as relevant. Exercise provider-filtered usage/refresh/doctor JSON with isolated test state and safe credentials; do not refresh a real account as an unapproved smoke test. Report tool absence, license failures, skipped live tests and unavailable accounts as blockers/limitations. CI's real tests, coverage and builds remain mandatory at the final head.

After focused verification, commit intended files only, push a scoped ready PR and attach it to the chat. Record the exact head SHA, local verification, required CI at that SHA, the parity rows with their exclusions, and remaining blockers. Recheck required CI after any fix. Done requires the repository's merge/deployment evidence; publishing a PR does not authorize an independent merge, release or install.
