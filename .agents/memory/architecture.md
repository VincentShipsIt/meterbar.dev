---
last_verified: 2026-12-21
status: active
---

# Architecture

What is implemented. Not a roadmap.

## Surfaces

- **Menu bar app** — `@main` SwiftUI `App` + `NSApplicationDelegateAdaptor`. Manual `NSStatusItem` + `NSPopover` (`MenuBarView`), not `MenuBarExtra`. Right-click native menu. `LSUIElement = true`; Dock icon via `DockVisibilityStore`.
- **Dashboard window** — `UsageDashboardView` and split section files under `MeterBar/Views/`. The Usage page is `DashboardUsageSection`; its numbers come from `UsageReport` (`Models/UsageReport.swift`) and its columns from `UsageColumnsLayout`.
- **Settings** — `SettingsView` + `MeterBar/Views/Settings/*`.
- **Widgets** — `UsageWidget` (small/medium/large) and `BurnDownWidget` (small/medium). Both read `WidgetPreferences`. Burn-down uses `WidgetBurnDownPlanner` on `UsageLimit.pace()`.
- **CLI** — `meterbar` in `MeterBar.app/Contents/Helpers/`. Public JSON is versioned in `docs/cli-json-schema.md`.

First launch: `FirstRunOnboardingStore` offers launch-at-login once via `SMAppService`.

## Layout

```text
MeterBar/                 app (App, Models, Services, SessionWake, Views, Resources)
MeterBarWidget/           Usage + Burn Down widgets
MeterBarCLI/              meterbar command-line tool
MeterBarTests/            XCTest (unit test bundle, no host app)
Config/                   xcconfig shared by app code and tests
Packages/MeterBarShared/  canonical models, pricing, widget planners, metrics codec
scripts/                  coverage, screenshot, icon generators
.github/workflows/        ci.yml, release.yml, update-homebrew.yml, secret-scan.yml
.agents/memory/           agent source of truth
docs/                     user/maintainer contracts
```

## Build system

`MeterBar.xcodeproj` builds everything. File-system-synchronized groups, `MACOSX_DEPLOYMENT_TARGET = 26.0`, Swift 5 language mode.

| Target | Builds | Sources |
|---|---|---|
| `MeterBarCore` | static library, module `MeterBar` | all of `MeterBar/` except the two host files and the resources |
| `MeterBar` | the app, module `MeterBarHost` | `App/MeterBarHost.swift` (`@main`), `App/SparkleUpdateDriver.swift`, resources |
| `MeterBarWidgetExtension` | the widgets | `MeterBarWidget/` |
| `MeterBarWidgetContent` | static library | `MeterBarWidget/WidgetLocalization.swift`, so tests can call it |
| `MeterBarCLI` | `meterbar` | `MeterBarCLI/`, linking `MeterBarCore` |
| `MeterBarTests` | unit test bundle | `MeterBarTests/`, linking both libraries |

- A new Swift file under `MeterBar/` joins `MeterBarCore` by itself. A new **resource** needs the `MeterBar` target ticked (logos: `MeterBarTests` too); `scripts/verify-build-identities.sh` fails until it is.
- `Config/AppCode.xcconfig` sets the Swift mode and MainActor default isolation for app code and tests. The CLI and the widget extension are not MainActor-isolated by default.
- Only the app target links Sparkle, through `SoftwareUpdateDriver`. Release scripts copy a universal `meterbar` into the app bundle.
- Why: [decisions.md](decisions.md).

## Shared data contract

App, widget, and CLI decode `ServiceType` / `UsageLimit` / `UsageMetrics` from `Packages/MeterBarShared`. App-group file `cached_usage_metrics.json` via `SharedDataStore` / `SharedMetricsStore`. Date encoding is the **default** `JSONEncoder` strategy (seconds since reference date). Do not change it. Locked by `CachedMetricsContractTests` and `CachedMetricsReplicaContractTests`.

`UsageMetrics.modelLimitLabel` is additive optional. Older payloads decode as `nil`.

Quota ingress validates numeric windows through `QuotaReading` / `QuotaWindow`. Measured zero, estimates, and unavailable data are different states. An invalid blocking window remains marked unavailable after copying; the router rejects it and the legacy cache omits that provider entry rather than making an older reader infer availability from its healthy sibling. Valid cache fields and date encoding remain unchanged.

`UsageCache` stores only `ProviderAccount` keys, with explicit account or provider-wide scope. Account UUIDs cannot collide across providers. Its provider/account maps are display projections, not fallback lookups. `MetricsCodec` validates the provider key against the payload, tolerates individual bad account pairs, and resolves duplicate account snapshots by freshness.

CLI `--json` is a separate version-1 DTO with ISO-8601 dates (`docs/cli-json-schema.md`).

## Orchestration

- `UsageDataManager` (`@MainActor`, `ObservableObject`) — provider refresh and the main-actor owner of `UsageCache` / account-scoped `refreshFailures`, UserDefaults cache, app-group mirror, `ProviderParseHealthStore`, non-overlapping timer (default 10 min; Adaptive 1–30 min; wake catch-up). Cross-process lock shared with `meterbar refresh`.
- Services are `.shared` singletons. New services follow that until a DI refactor (not planned).
- Single-account providers (the Cursor source of xAI, Kimi Code, Z.ai, GitHub Copilot) are one table, `UsageDataManager.simpleProviders`, behind `SimpleUsageProviding`; a new one is a table entry, a `ServiceType` case, and its exhaustive-switch arms. Their cards come from `ServiceType.simpleProviderCases` in `ProviderSnapshotBuilder` (access in `Input.simpleProviderAccess`, errors in `LastErrors.simpleProviders`); their Keychain key goes through `ProviderAPIKeyStore`; their Settings panel wraps `SingleKeyProviderSettingsSection`. Opt-in providers (`ServiceType.isOptInByDefault`) stay hidden until `ProviderVisibilityStore` sees their own preference key. Providers with no verified status page set `hasStatusPage = false`. CLI-visible provider settings (Z.ai region, Copilot account and classification token) live in `ProviderSharedSettings`, an app-group JSON file; credentials never do.
- Quota parsing: `CursorUsageParser` owns Cursor response DTOs and pure mapping with an injected clock; credential/network access stays in `CursorLocalService`. Every provider crosses the same shared quota validation seam.
- Cost: `CostTracker` + provider scanners. Cache `~/Library/Application Support/MeterBar/cost-summary-v2.json`. Pricing from `MeterBarShared.ModelPricing`. API token counters use saturating `TokenCount`; scanner/CLI folds use `SafeAccumulate`, including finite non-negative USD sums.
- Workload routing (#513 Phase 1): `WorkloadRouter` + policy/decision contracts in `Packages/MeterBarShared/.../Routing/`; `RoutingCandidateAssembler`, `RoutingPolicyStore` (`routing-policies.json` in the App Group container), and `WorkloadRouteCLI` in `MeterBar/Routing/`; `meterbar route` in `MeterBarCLI/Sources/Route.swift`. Recommendation only. See [decisions.md](decisions.md).
- Session Wake: `SessionWakeController` + signed `meterbar wake-agent` via `SMAppService.agent`. Debug without the injected CLI uses the in-process fallback.
- Quota events: `QuotaEventService` + coordinator. Off by default. Contract: `docs/quota-event-webhooks.md`.
- Public profile (#594): opt-in, off by default. `PublicProfileStore` (opt-in state, identity, publish/unpublish/reset through one serial chain), `PublicProfileClient` (PUT/DELETE to meterbar.dev, no redirects), `PublicProfileDocument` (allowlisted payload), `PublicProfileCoordinator` (throttled sync after refreshes). Panel at the top of the Share page. Contract: `docs/public-profile-contract.md`.
- Updates: `SoftwareUpdateController` (Sparkle 2). Automatic checks default off until consent.

## Observability

`AppLog` (`os.Logger`) categories: app, usage, cost, network, storage. No crash reporting service and no analytics. Local-only MetricKit diagnostics: see `decisions.md`.

## Risks that are still true

- **R1** unofficial provider APIs — see [providers.md](providers.md)
- **R5** model prices are checked by hand: `model-pricing.json` ships in the app and refreshes daily from `master`, but it is only as current as its last reviewed edit — see [decisions.md](decisions.md)
- **R8** remaining 1k-line files: `UsageDataManager`, `CodexCostScanner`, `WidgetSettingsView`, `ProviderSettingsView`

R2 (unsigned distribution), R4 (forked models) and R6 (three build systems) are **done**.
