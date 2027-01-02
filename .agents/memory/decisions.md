---
last_verified: 2026-12-21
status: active
---

# Decisions

Live ADRs only.

## Muse and Muse Code are two providers

**Accepted 2026-12-29 (#768).** Meta sells the Muse app plan and Muse Code separately, so `.museApp` ("Muse") sits next to `.museCode` ("Muse Code", whose short name was "Muse" until now). The CLI token is `muse-app`; `muse` stays a substring filter that matches both. Muse has no public usage API and its app's sign-in is unreadable, so MeterBar uses the muse.ai browser session. **Changed 2027-01-02:** Connect Muse copies it from the browser on a click (`muse.ai` cookies only), because pasting a `Cookie` header was too clumsy; pasting stays as the fallback. This is an exception for Muse: Claude Platform still takes a pasted cookie. Accepted cost: the site's request id changes with its deploys, so this provider will need occasional repairs. Rejected: folding it into Muse Code (different limits) and guessing a percentage when the site gives none.

## Provider names are product names

**Accepted 2026-12-29.** A provider is shown by its product's own name, without the company in front: "Codex", "Antigravity", "GLM Coding Plan". The company stays only when it is part of the product's name (GitHub Copilot) or when one entry covers several products (xAI: Grok and Cursor). `ServiceType.displayName` and `shortName` are the only source. Claude Platform has no shorter form, because "Claude" is Claude Code. Raw values, CLI tokens and public-profile wire identities did not change; only labels did, including `displayName` in CLI JSON.

## Antigravity reads `agy` print mode, not Google's backend

**Accepted 2026-11-30.** Antigravity was on hold (no machine-readable quota API) and Gemini CLI is out (Google forbids third-party reuse of its OAuth). Google still documents only the interactive `/usage` panel, but the CLI has a headless print mode (`agy -p /usage --output-format json`, agy 1.1.11+), so MeterBar runs the user's own CLI and reads that output. No credential is read, no Google endpoint is called. Rejected: the app or `agy` local language server (agy 1.2.2+ needs a CSRF token third parties cannot get) and Antigravity's OAuth client against `cloudcode-pa.googleapis.com` (reported to risk account suspension). The output has no published schema, so any other shape is parse drift. The shape was captured live on 2026-12-03 with agy 1.5.23 (`command.data.groups`, snake_case buckets); see `providers.md`.

**Logo (2026-12-03).** The icon is Google's official one-colour Antigravity mark, copied verbatim (path unchanged) from the press assets on antigravity.google (`/assets/image/brand/antigravity-icon__one-color.svg`). Only the viewBox was cropped square around the mark so the template image does not stretch; the widget PNGs (24/48/72 px) are rendered from that SVG. Both render as template images, so only the shape shows, not the brand colours.

## Grok, Grok Bot and Cursor are one xAI provider

**Accepted 2026-10-18.** x.ai/pricing (checked 2026-10-18) sells one set of tiers (Free, Plus $8, Premium $30, Super $100, Ultra $200) whose AI usage is "a pool shared across Grok and Cursor", refreshed weekly. Separate Grok, Grok Bot and Cursor providers would show one allowance three times, so they are merged into `ServiceType.xai` (display name "xAI", official x.ai mark).

- **One weekly gauge.** `XAIUsageMerger` folds the Grok CLI billing read and the Cursor dashboard read: weekly/session Grok-first, on-demand spend Cursor-first, additional limits unioned. A Cursor read of the same weekly pool takes priority only when it is newer than Grok by more than the shared freshness threshold; a legacy monthly pool never replaces that weekly gauge. The merged timestamp is the oldest retained quota reading, so another source cannot make stale quota appear fresh. Legacy Cursor accounts keep their monthly pools ("Cursor Models" / "Other Models") and on-demand spend as extra rows; a lone monthly Cursor quota is demoted to an extra row when Grok has a weekly gauge. The separate "Grok Bot" card and `.grokBot` special-casing are gone.
- **Both data sources stay.** Grok CLI ACP billing (multi-account via `GROK_HOME` profiles) and the Cursor session-JWT usage read. The default profile's card merges both; custom Grok profiles are Grok-only. Health is quiet while either source is connected.
- **Old data keeps decoding.** `ServiceType(rawValue:)` maps the retired "Grok" and "Cursor" values to `.xai`, and `MetricsCodec` folds collisions through the merger, so caches, visibility, menu-bar prefs, widget config, routing policy, quota-event settings, the usage ledger, cost summaries and iCloud snapshots survive. A legacy `default` quota-event selection still maps to the default Grok profile UUID.
- **CLI.** Canonical token `xai`; `--provider grok` and `--provider cursor` stay as aliases (`ServiceType.legacyCLIIdentifiers`). JSON `provider` now says `xAI`: a breaking change for scripts that matched `Grok` or `Cursor`, recorded in `docs/cli-json-schema.md`.
- **Status.** `status.x.ai` (SpaceXAI) is the sole source; Cursor's Statuspage row was dropped.
- **Logo.** The official x.ai header symbol, copied verbatim from the live site on 2026-10-18 (the official asset zip returned Cloudflare 403). Swap in the exact file if one is obtained.
- **Live evidence is source-specific.** Cursor plan/sand endpoints and actual service parsing were verified on 2026-10-21 UTC against a unified Ultra weekly account. The two server reset timestamps agree. This does not claim a fresh successful direct Grok ACP response; historical source receipts and integration limits remain in `providers.md`.

## The workload router recommends; it never executes

**Accepted 2026-09-29** (epic #513, Phase 1). `WorkloadRouter` in `MeterBarShared` is a pure function from a task policy, cached quota snapshots, provider health, and an injected `now` to a `RoutingDecision`. The app and `meterbar route` both call it, so identical inputs give identical decisions. It has no clock, disk, network, credential, or subprocess access by construction (`RouteCLITests` scans its sources for the forbidden APIs), and it never sees a prompt: the task is named explicitly by the caller.

Choices that are easy to reverse but should not drift by accident:

- **No provider preference in the shipped policies.** Which vendor suits which work is an opinion that ages with every model release, and a default would quietly steer people. Defaults differ by model tier, minimum headroom, pace tolerance, and whether estimated totals are eligible. Preference order is the user's.
- **Exhausted means rejected, even with paid overage on.** The router routes within included quota; `extraUsage: on` is not headroom. Billable spillover is never a silent recommendation.
- **Data problems and known restrictions are different exit codes** (12 vs 11), as in `guard`. A capability, enablement, policy or quota restriction yields 11 even when other candidates have missing data; only all-data rejections or no candidates yield 12.
- **The policy file stores only overrides.** Built-ins with no entry use the shipped default, so better defaults reach everyone who never customised. A file from a newer schema is never interpreted or overwritten; a read-only caller (the CLI) never rewrites a migrated file.
- **Free text is gated.** Account and task names pass `RoutingLabel`; anything shaped like an email or a path is replaced, so `route --json` cannot leak either whatever a user typed.
- **Every tracked provider supports routing (2026-12-18, supersedes the four-provider rule).** The old exclusion was structural (provider-wide, no account identity), and the router already handles `accountID == nil`, so `ServiceType.supportsWorkloadRouting` is true for all ten. Account-less providers are one provider-wide candidate; they are enabled only when a readable configuration shows them visible, and Muse Code/Antigravity also need the recorded opt-in (`ProviderEnablement.explicitOptInServices`). A nil or unreadable configuration keeps them disabled; cached snapshots cannot enable them. The router rejects a snapshot with no depleting session/weekly window (balance-only `.remainder`/`.unlimited`) as `no_quota_window`, and `RoutingCostClass` is metered for currency-valued providers (OpenRouter, Copilot, Claude Platform). `provider_unsupported` stays as a reserved wire code for a future provider. Known caveat: Antigravity routes on its primary pool only: Gemini, or the first readable group when Gemini is missing.
- **`ServiceType.cliIdentifier` moved into `MeterBarShared`** so the decision contract and every CLI document share one provider token mapping.
- **Policy saves preserve unreadable entries and dangling links.** Only confirmed absence permits creation. Explicit saves may replace readable malformed JSON, while future schemas remain protected. A malformed non-null deficit field falls back to the task default; only explicit null clears the cap.

Execution (`meterbar run`), routing over HTTP, and routing over MCP remain outside the recommendation contract.

**Extension evaluation 2026-10-22** (epic #513): retain recommendation-only delivery. `meterbar route --json` already supplies a versioned decision to shell and agent consumers without access to prompts or execution credentials. An execution adapter would additionally need a verified per-provider account-selection contract, explicit invocation preview, cancellation and exit propagation, and an approved product gate; a recommendation is not authorization to launch a paid workload. No execution adapters are enabled by this release.

The existing authenticated `meterbar serve` exposes cached usage and cost, not routing. A routing HTTP endpoint would need task validation and privacy parity with the CLI while preserving its no-refresh/no-write contract. MCP would add a second transport and lifecycle without improving the current CLI integration. Neither transport is needed to complete recommendation-only routing; retain the CLI as the integration surface and require a concrete consumer and separate approval before adding either endpoint.

## Public profile is the one opt-in exception to "no backend"

**Accepted 2026-09-29** (issue #594; Vincent chose Vercel, live sync, and windows + plan + 30-day receipt). MeterBar has no server and this stays true by default. A public page needs hosted storage, so turning on **Public profile** is the single, off-by-default, user-initiated path where the app talks to a MeterBar host. Nothing is sent until the toggle is on, and turning it off deletes the server copy.

**The site is not in this repo.** meterbar.dev is `VincentShipsIt/landings` (`apps/meterbardev`, Next.js 16 on Vercel; CI owns deploys). This repo owns the app client and the wire contract (`docs/public-profile-contract.md`). The page, the API and the OG images are built there against that contract.

**There is no "MeterBar ID" to key on.** The only identity today is the per-install iCloud `deviceID`, which is also the name of the private CloudKit zone and is re-minted on hardware clones. Publishing it would tie a public URL to private data and could not be reset on its own. So a profile has its own identity, minted on first opt-in: a random 10-character `slug` (Crockford base32, the URL: `meterbar.dev/u/<slug>`) and a random 256-bit `publishKey` kept in the Keychain. The server stores only SHA-256(publishKey). First write claims the slug; every later write and the delete must present the key. **Reset** = delete on the server, then mint a fresh slug and key, so the old URL dies and the new one is unlinkable to it.

**Published (allowlist, never a blocklist):** per provider the display name, the plan label, and each quota window's label, used percent, reset time and pace; plus the 30-day receipt (token total, session count, top three models, the 7-day daily token series). Never: account names or ids, emails, handles, paths, project or session names, credentials, or device names. Multiple accounts of one provider are told apart by an ordinal ("Claude Code 2"), not by name. The plan label passes a character allowlist so an account string cannot ride in through it. History beyond the 7-day series is not published in v1.

**Live while published, throttled.** Publish on opt-in, then after a refresh at most every 15 minutes and only when the document changed (unchanged content still refreshes once an hour). The server expires a profile 7 days after its last write, so a lost Keychain key or a Mac that never comes back cannot leave data up indefinitely. Toggle-off sends DELETE at once; if that fails the app keeps a pending-delete flag and retries until the server confirms. The toggle turns off locally either way.

**Storage and cost.** Upstash Redis on the Vercel Marketplace: one JSON value per slug with a 7-day TTL. The 2026-09-30 ownership/cache repair removes cross-request page/card caching so deletion and storage expiry take effect on the next request; only reads within one server render are deduplicated. Budget for page/card reads as well as writes. The original free-tier estimates assumed ISR and are superseded. Verify the Vercel project/team and Upstash account, region, plan and billing limits before provisioning; those remain Vincent's separate infrastructure decision.

**Copy that must change with it.** "No account, no server, no telemetry" appears in the README privacy section and in landings' `products/meterbar.ts`. Both gain "unless you turn on Public profile", in the same PR that ships the feature.

## The Share page is a gallery, and both cards are one design

**Accepted 2026-09-09.** Share shows every card at once — the 30-day token receipt plus one live limits card per provider — packed by `ProviderMasonryLayout`. The provider picker is gone: a menu that showed one account at a time made "which of my accounts is worth posting" a navigation problem, and the two caption sections were orphaned from the cards they described.

A tile is the card and nothing else. No `DashboardTile` around it (a card around a card), no title row (the artwork prints the provider in its own masthead), no inline caption. Exports appear on hover as one glass capsule of icon buttons in the card's bottom-right corner, built the way `MenuBarView` builds its overlay pair — plain buttons inside a single `.glassEffect(in: .capsule)` group, not `.buttonStyle(.glass)` per button, which produces separate pills that read as six controls instead of one toolbar. Dimmed rather than removed, so they stay in the accessibility tree, and repeated as a right-click context menu where the same actions are named. No scrim: dimming a card to reach its export controls hides the very thing you are deciding whether to post. The caption opens as an editable sheet. Printed inline, six captions were eighteen monospaced lines nobody read; editable, the sheet stops pretending the generated wording is the wording you will post.

Columns come from `ShareGalleryLayout`: at least `minimumTileWidth` (420) per column, at most two. A third column only fits on a very wide window and buys the row nothing — the cards are 16:9, so a narrower column is just a smaller card, and reading the card is what the page is for. Masonry rather than `LazyVGrid` because a tile's height follows its card.

The card masthead carries no "Updated 4 sec ago". On artwork posted the moment it is exported, a relative timestamp only ever reads "seconds ago", and it is wrong by the time anyone else sees it. `updatedText` survives on the content model for the caption sheet, which is answering a different question.

The cards themselves are now one design (`SocialCardChrome.swift`): one flat near-black surface, one masthead, one footer, one severity ramp. The receipt's purple gradient, blurred orbs, diagonal hatch, sparkles and rotated sticker are gone — a gallery makes a second visual language impossible to miss.

Both cards head themselves with `MeterBarBrandMark`, the app icon's own three meter bars redrawn in SwiftUI, replacing the stand-in SF Symbols (`chart.bar.xaxis` in a white circle; `gauge.with.needle.fill`) that appeared nowhere else in the product. Card severity now spends the icon's green / amber / red (`MeterBarBrand`) instead of a second unrelated ramp. The mark is drawn rather than loaded from `AppIcon` because `ImageRenderer` rasterizes the preview at 3x its laid-out size and a bitmap would resample twice; `SocialCardBrandTests` pins the fills and colors to the icon so it cannot drift.

Typography stays SF (Rounded for display, Mono for the terminal-ish lines). MeterBar bundles no custom face and a licensed brand font is not worth an app-size and licensing cost for two exported bitmaps.

Two rules follow from the card drawing a filled bar under every row. A quota row drops its used-percent when it has a pace label — the bar already says how much is used, and the words were crowding out the two facts the bar cannot show, pace and reset. An estimated row has no pace, so it keeps the number rather than being left with a bare countdown; a currency row keeps its "$… spent" because an absolute amount is not something a bar encodes.

A sub-pool card names the account it is carved out of ("Grok Bot on Cursor", before the xAI merge), in the masthead and in the caption. Before the xAI merge, Cursor Ultra's Grok Bot entitlement was branded Grok and titled "Grok Bot", so the gallery showed it next to a real Grok account: same mark, near-identical name, routinely the opposite status. In the app that ambiguity survives because the cards sit in a page you already understand; posted as a standalone image nothing says which Grok is out.

Page content caps at `UsageDashboardView.maximumContentWidth` (1280) and centres, on the shell rather than per page. An uncapped page on an ultrawide is not more room: a quota bar stretched to 1800pt makes 7% left indistinguishable from 4%, because the eye cannot judge a ratio across that distance. Pages doing their own column math take `contentViewportWidth`, not the raw viewport, or they deal columns for a width they are never given. The gallery does not answer ultrawide by adding columns: these cards are fixed-aspect artwork authored at 1200x675 whose row text is 18pt at export scale, so a third column pushes it below legibility — the cap keeps cards at a readable size and leaves the margin empty on purpose.

## Agent memory lives in `.agents/memory/`

**Accepted 2026-08-12.** Replaces `.agents/SYSTEM/` and `.agents/docs/`. `MEMORY.md` is the session-start index. GitHub issues hold delivery state. Session logs stay local and gitignored.

## `MeterBarShared` is the wire-format source of truth

**Accepted 2026-07-02.** `ServiceType`, `UsageLimit`, `UsageMetrics`, `UsageStatus`, pricing, and widget planners live in `Packages/MeterBarShared`. App, widget, and CLI import it. Do not re-fork those types.

## Malformed JWT is not expired

**Accepted.** `OAuthTokenExpiry.isExpired(jwt:)` returns `false` when the token cannot be parsed. The server 401 is the source of truth. Treating malformed as expired would lock out real Codex setups whose token is not a standard JWT.

## App is not sandboxed

**Accepted.** The app must read other tools’ credential/log files and spawn CLIs. Widget is sandboxed. This is why there is no Mac App Store build.

## Debug must not shadow release

**Accepted.** Debug bundle id `dev.meterbar.app.debug`, product name `MeterBar Dev`. Same app group as release. Local runs cannot overwrite the notarized install.

## CI and releases use Xcode 26.6

**Accepted 2026-08-25.** CI, nightly, and stable signed releases select Xcode 26.6 explicitly. The GitHub-built v1.8.41 artifact from Xcode 26.2 reproduced the same launch `EXC_BAD_ACCESS` on both the MacBook Pro and Mac Studio, while the Xcode 26.6 Studio build remained running. `verify-release-workflow-contract.sh` rejects toolchain drift between validation and distribution workflows.

## The Xcode pin lives in one file

**Accepted 2026-08-26.** `.github/actions/select-xcode/action.yml` holds the version; workflows say `uses: ./.github/actions/select-xcode` and never name a toolchain path. Bumping is a one-line edit to that action's `default`, not the five-workflow, six-literal sweep the 26.2 → 26.6 bump required. The action fails loudly when the version is absent from the runner image, and exports `DEVELOPER_DIR` so later steps — including the `xcodebuild test` inside `check-coverage.sh` — cannot fall back to the image default. `verify-release-workflow-contract.sh` rejects any workflow that pins Xcode itself, and any job that runs `xcodebuild`, directly or through a script, without the action.

## CloudKit zone change tokens stay in memory

**Accepted 2026-09-02.** `CloudKitUsageRepository.zoneStates` (PR #515) caches each zone's `CKServerChangeToken` *and* the records that token is a delta against, for the life of the process. It is not persisted to `group.dev.meterbar.app`, and one full resync per launch is accepted.

The token alone cannot be persisted. `fetchSnapshot()` rebuilds the whole snapshot from `records(in:)`, so a restored token with no restored records would return an incomplete snapshot — every other Mac's history missing until it happened to change. Persisting means archiving every device's `CKRecord`s, including other Macs' `quotaSnapshots` blobs, into a second on-disk copy of data CloudKit already owns.

The waste it would remove is small. `ICloudUsageAggregationCoordinator` floors syncs at `minimumInterval: 15 * 60`, so a running process syncs up to 96 times a day; relaunches are roughly daily (login, plus Sparkle — 15 releases shipped in August 2026). The in-process cache already turns ~96 full fetches a day into one full fetch and ~95 deltas. Persisting would remove that last one, and it would remove it least often in the case that motivates it: after a long gap between launches, the stored token is the most likely to come back `.changeTokenExpired` and force the full resync anyway.

Against that it buys a new invalidation surface — archive schema drift, a corrupt archive, and an iCloud account switch that reuses the same zone name because `deviceID` is per-install in `UserDefaults.standard`. Revisit if retention pruning (#518) stops bounding a zone: a steady-state zone should hold at most `retentionDayCount` days x provider count records, so more than ~450 records in one zone across five providers means the prune is not running and the full resync is no longer cheap.

## One Xcode project builds everything

**Accepted 2026-12-21 (#745).** `MeterBar.xcodeproj` builds the app, widget, `meterbar` CLI and tests. The root `Package.swift`, `MeterBarCLI/Package.swift` and the Swift build parity check are gone: two build systems compiled the same sources with different settings, so tests could pass on code that differed from what shipped. `swift test` at the root no longer works; use `xcodebuild test`.

- **The app is a thin host over a static library.** `MeterBarCore` (module `MeterBar`) compiles everything under `MeterBar/`. The app target (module `MeterBarHost`) compiles only `MeterBarHost.swift` (entry point) and `SparkleUpdateDriver.swift`. App, CLI and tests link the same library target. Static, because the CLI must run from `Contents/Helpers/` with no framework beside it. The CLI uses the app's own types instead of copies: a drifted copy (an `Int` against a `Double`) once emptied all CLI output.
- **Sparkle stays in the host.** The library sees only a driver protocol, so Sparkle cannot reach the CLI or the tests.
- **`-force_load` for our libraries.** A static archive otherwise drops members nothing references by symbol, and coverage would lose files no test calls.
- **The libraries do not link `MeterBarShared`.** They depend on it for build order only (`PBXTargetDependency` with a `productRef`). Listing it in `packageProductDependencies` archives its objects into the library, and every consumer then fails with duplicate symbols. Each final binary links it itself.
- **One setting for language semantics.** `Config/AppCode.xcconfig` gives the app, both libraries and the tests Swift 5 mode, `MainActor` default isolation and the same upcoming features. Tests that assume another isolation would check code that does not ship. The CLI is deliberately outside it: nonisolated by default, as before. Its deployment target matches the app because it ships inside it.
- **`MeterBarWidgetContent` is one file.** `WidgetLocalization.swift` is its own library so tests can call it without linking the widget extension.
- **Resource membership is explicit.** New files under `MeterBar/` default into the library, and a static library cannot carry resources, so a new resource must be added to the project's exception sets or it is silently missing. The tests also carry the provider logos as loose SVGs: when they were absent, lookups fell back to SF Symbols and a share card shipped a terminal glyph instead of the Codex mark. `scripts/verify-build-identities.sh` checks the shared settings, Sparkle isolation and resource membership.
- **Coverage is off in `MeterBar.xctestplan`, on only in `check-coverage.sh`.** The app and the tests share a scheme, and Xcode instruments every build of a scheme that collects coverage, Release included: that grew the app binary by 44%. The scheme's own `codeCoverageEnabled = "NO"` did not stop it. `sign-and-verify-release.sh` rejects instrumented binaries.
- **String extraction no longer reaches the app catalog.** Xcode syncs new strings into a catalog per target, and the strings live in the library while `Localizable.xcstrings` belongs to the app. Add keys by hand; the localization contract tests catch omissions.

Rejected: keeping SwiftPM for tests behind a parity check (it compares settings, not the compiled code), a dynamic framework (the CLI would need it at run time), and tests hosted in the app (they would launch it, with its Keychain and menu bar side effects).

## Singletons for services

**Accepted 2025-12-29, still in force.** `UsageDataManager.shared` and peer services. A DI refactor is not scheduled.

## Availability-biased cache

**Accepted.** Fetch failures keep the last good metrics. Blanking the UI on a transport error is worse than showing slightly stale numbers with health dimming.

## Cost scan is the visible window only

**Accepted 2026-08-13.** Quota APIs do not replace 30-day per-model spend. The local scan lists files by mtime (`cutoff - 36h`) and publishes period totals only. Lifetime is kept on `CostSummary` for cache decode and is no longer filled or shown. Codex `logs_2.sqlite` is not opened for the default scan. The Costs page shows listed file count and bytes while a refresh runs.

## Unreadable logs never lower a total

**Accepted 2026-12-21 (#724).** A log folder or transcript the cost scan cannot list, check, or stat puts its provider in `CostScanSession.incompletelyListedProviders`. That is separate from `deferredProviders` ("more bytes to read"): the scan still completes and no extra slice runs, because another slice cannot open a locked folder.

- The provider keeps its rows from the last completed scan of the same window (`CostSummary.IncompleteListing.totals == .lastComplete`). They stay frozen, new readable usage included, until every folder can be read again.
- With no complete total to keep, the readable part is shown as `.partial`. It is never published to iCloud and never becomes a later scan's fallback.
- The Usage page names the affected providers. A background refresh retries at most every 15 minutes unless new transcripts appear.

## One Usage page, one `UsageReport`

**Accepted 2026-09-29 (#593).** Costs and Optimize were one cached dataset drawn four ways. The dashboard has a single **Usage** page (`DashboardSection.usage`); every figure on it (headline strip, chart, breakdown table, insights, data-quality notes) is cut from one `UsageReport` for the selected window, so no KPI can read the full scan while the picker says 7 days. Accumulation is `Double` (`TokenComposition`), not saturating `Int`.

- No 0-100 optimization score or letter grade. It blended four heuristics and hid which one moved; each signal is its own insight row with the number it came from.
- Cache reuse is `read / (read + write)` over only the providers that report cache writes with authoritative rows. Codex and Grok write `cacheCreation: 0`, so folding them in pinned the tile at 100%. Cache-read share of all tokens is the provider-neutral headline.
- The chart cannot stack **cost** by token type: cost is one number per row and Grok's is CLI-reported, so a split would invent prices.
- Origins exist only as a scan-period rollup (no per-day split). The table flags them when the window is narrower; the origin-concentration insight is suppressed then.
- "What To Use Next" is quota data and lives at the top of Limits. Overview keeps its one-line tile.
- The routing UI planned in epic #513 (phase 2) extends the Usage page's side column (`UsageColumnsLayout`).

## A documented `--provider` token selects exactly one provider

**Accepted 2026-10-15.** `CLIProviderFilter` matched `--provider` as a substring of a provider's raw value or display name. That held while no name contained another's token, but "Claude Platform" contains `claude`, so `meterbar usage --provider claude` would have returned both. A needle that is a `cliIdentifier` now matches only that provider; anything else keeps the case-insensitive substring match (`platform`, `glm`, `z.ai`). Token meaning is part of the CLI contract in `docs/cli-json-schema.md`.

## The popover shows donuts, the hover shows the bars and charts

**Accepted 2026-10-18, amended by the owner 2026-10-22. Superseded 2026-11-01 for the popover by "The popover is a grid of tiles" below; the hover rules still hold.** The popover card draws every measured quota window as a `QuotaDonut` (ring of what is left, short title underneath), all on one row. Claude model windows such as Fable come first, followed by Session and Weekly together; this changes display order only. Reset countdowns stay in each hover detail row and honor the countdown/clock preference through `LimitRow.resetTimeFormat`; only credits, estimates and currency windows, which a ring cannot honestly show, stay `LimitRow` bars under the donuts, and the card carries no disclosure chevron (the whole card is the control). The hover detail panel draws, per Session and Weekly window, its `LimitRow(.detail)` bar and the annotated `RunwayView` under it (outlook headline, time axis, Now marker, shortfall zone), one shared `RunwayLegend`, then the seven-day strip. Limits that cannot be projected (estimated, no window, credits, model and review windows, an exhausted window) stay `LimitRow(.detail)` bars in the hover.

- The provider header carries a status chip only when the connection needs attention (`authNotice`: login required, stale, needs attention, not connected). A working provider shows no "Healthy", "Tight" or "Critical" word; the bar already says that. Terminal compact cards keep their own `ProviderCardStatusLabel`.
- Axis ticks are hourly for windows of a day or less and local midnights for longer ones, thinned to `RunwayContent.maxTicks`.
- The chart is two points joined by a line (average burn since the window opened), not a sampled history. Do not draw it as one.
- Setup issues attach to the matching provider/account card (`PopoverOverviewPanel.attachingIssues`), which shows a short status and opens the full checks in its hover. There is no separate setup checklist duplicating the provider.

## The hover is a stack of free-standing glass cards

**Accepted 2026-10-20, amended by the owner 2026-10-21.** Each hover block has its own glass card: readiness issues when present, quota windows or the blocking reset counter, the seven-day strip, and a compact Extra usage row last. The provider header stays on the source card and is not repeated in the hover. `MenuBarProviderDetailContent.cards(...)` defines the order; the shared `RunwayLegend` appears under the last runway card. Cards keep their normal glass bounds. Replacement content appears immediately; only dismissal uses a short opacity transition. The per-card gooey path and content masks were removed because they left glass remnants and distorted hover rendering. The owner rejected the background connector too; all gooey effects are removed. There is no translated or scaled card, shared glass container, or shell behind the cards. The popover uses separate surfaces for provider cards and Session Wake.

The hover is a column in the popover window (`MenuBarView`). Opening a hover reserves a transparent canvas to the left at the screen-height ceiling; switching details never resizes the native window. The provider column stays pinned at its original position. Window frame changes are immediate, never interpolated. The hover takes its natural height, aligns with its source card, and moves up only enough to remain on screen. `MenuBarPopoverGeometry.cardGap` supplies the 6pt gaps within and between columns. `MeterBarMenuDetailPanel.present` is no longer called.

Connection failures (failed readiness, login required, needs attention, or not connected) share one first “Needs attention” card. Hovering it shows all affected providers together, including account identity and recovery actions. Exhausted quota and staleness warnings remain in the ordinary provider list. Status-page hover details use the same separate `HoverCardSurface` cards and 6pt gaps, with no outer shell, repeated header, or nested card surfaces. Status-page dots, the compact Stay Awake button, and dashboard/refresh actions share one 30pt footer row. The gap below the provider list is 6pt; there is no separate Stay Awake card. The whole provider column owns hover, including gaps between cards, so crossing a gap keeps details open. Hover ownership is keyed by both source and detail identity so a delayed exit cannot close a replacement hover; clicking an already open source keeps it open. Terminal summaries also report hover: entering an exhausted or no-data card dismisses the previous provider’s details.

**Hover sizing amended 2026-10-22.** Usage, error and status hovers share `HoverColumnViewport`, which measures content inside one scroll view and grows to its natural height within the available screen space. The main popover’s 760pt ceiling does not limit hovers. Scroll only when content exceeds the screen boundary, keeping the last footer reachable. Scroll feedback follows real scroll phases, not hover geometry changes; the main popover retains its own slim thumb. Do not repeatedly mutate an enclosing AppKit scroll view to hide its scrollers.

## The popover is a grid of tiles

**Accepted 2026-11-01 (owner picked the Tiles direction). Superseded 2026-12-11 for the popover layout by "The popover is a row of vials, on the user's theme" below; right-click and floating tiles still hold.** The popover leads with one wide hero tile for the tightest provider, then a two-column grid of compact tiles. Every number names its direction ("52% left", "48% used"); a bare percentage is never shown. Stay Awake and provider status are control tiles; the bottom pills are gone, replaced by a text line (freshness, refresh, open dashboard). Right-click on a tile offers "Add to desktop as widget…" and "Float on screen". macOS cannot place a widget itself, so the first shows a guide to the Tiles widget; floating tiles are always-on-top panels keyed by `ProviderSnapshot.stableKey` (survives account renames), capped at 6, and restored on launch only where a connected screen can reach them. A blocked provider with a banked reset keeps its full card. Hover still opens the detail panel with the bars and runway chart.

## The popover is a row of vials, on the user's theme

**Accepted 2026-12-11 (owner picked the Fill direction from three HTML prototypes and asked for themes).** Each account is a vial whose fill is the share left, with a dashed marker where even pace would put the level now (`FillVialContent`). `FillVialLayout` deals them: one to three accounts get large vials, four to six share one row, and past six the exhausted accounts leave the row for a "Refilling" strip of chips (countdown and refill clock) so the popover stops growing. Measured vials lead lowest share first; refilling ones follow soonest back first; balances and status-only accounts are chips. **Amended 2026-12-17.** Dim exhausted accounts and show the countdown once inside the vial. Keep banked resets out of the overview and hover preview. Selecting a vial or chip reveals credits in the detail column. A blocked account with credits uses the existing status card there so eligible accounts keep their confirmation flow.

Stay awake, Status, Refresh and Dashboard are four identical pills pinned under the providers (`PopoverActionPills`, `MenuBarPopoverGeometry.chromeHeight` = their height). Extra usage stays a per-provider row in the hover, not a global pill.

Glass is gone from the popover, hover cards and floating tiles. `AppThemeStore` holds an appearance (system, light, dark; applied through `NSApp.appearance`) and a palette (indigo by default, graphite, ocean, forest, rose), each with a light and a dark set whose contrast floors are tested. `meterBarThemed()` resolves the palette and injects `meterBarThemeTokens`; `DashboardTile`, `HoverCardSurface`, the popover shell and `MeterBarDetailBackground` paint palette colours when it is set. Provider accents stay provider colours.

## Keychain-stored Claude accounts stay ineligible for automatic fallback

**Recorded 2026-11-04, re-tested and corrected 2026-12-21 (issue #681). Not yet reviewed by the owner.** `AccountCredentialSwitcher.eligibility` keeps returning ineligible for Claude accounts whose login is in the macOS Keychain and for mixed Keychain/file layouts. Two approaches were evaluated: swapping the Keychain secrets, and pointing Claude Code at another item without touching a secret. The first is unsafe. The second works, but only through a variable Claude Code does not document.

Swapping the secrets is rejected:

- **It needs a second copy of both refresh tokens.** Rolling back after a crash means the journal must hold both previous secrets before step one, in a plaintext file (rejected for CLIProxyAPI for the same reason) or in a new MeterBar-owned Keychain item. Either breaks the rule that MeterBar does not copy or store tokens it does not already store. The `RENAME_SWAP` model never reads credential bytes.
- **No compare-and-swap.** `SecItemUpdate` has no precondition, and a running `claude` rotates its refresh token and writes the item itself. A write that lands between MeterBar's read and update is lost, which can log the account out. A test that interrupts each MeterBar step cannot cover another process's write.

Pointing Claude Code at another item is not shipped. The `env` block of the user `settings.json` can redirect the lookup, and one file can be replaced atomically, so a crash leaves only the old or the new pointer. Tested on Claude Code 2.1.353 with a fake `security`, made-up tokens and a local fake API:

| Variable in user settings | New `claude` process | Session already running | Rollback of a running session |
|---|---|---|---|
| `CLAUDE_CONFIG_DIR` (documented) | Uses the other account, and moves settings, history and plugins with it | Next request uses the other account | None found: neither removing the variable nor setting it to `""` in the original file brought it back |
| `CLAUDE_SECURESTORAGE_CONFIG_DIR` (undocumented) | Uses the other account, keeps settings and history | Next request uses the other account | Works by setting it to `""`; removing it does not |

- The documented variable fails the safety bar: after a rollback, running sessions stay on the fallback account while new ones use the primary.
- The other variable is absent from Claude Code's environment-variable, settings and authentication docs, so any CLI update could drop or change it. An automatic feature should not decide which account gets billed on that basis.
- Untested: a session refreshing its token while the pointer changes. If it writes the rotated token to the newly selected item, both logins are damaged. The token endpoint could not be faked, so this needs an answer before any pointer switch ships.
- A pointer switch would also make MeterBar edit a settings file that the user and Claude Code both write, and sessions started with their own `CLAUDE_CONFIG_DIR` would ignore it.

Two claims in the 2026-11-04 version were wrong. It said nothing but a per-process variable can point the CLI at a different item; user settings can. It also gave the item's access list trusting the `claude` binary as a blocker; the CLI goes through the `security` tool, so that is not the reason.

Revisit if Claude Code documents `CLAUDE_SECURESTORAGE_CONFIG_DIR` or another way to select an account without moving the config directory, and the refresh case is settled. Until then the supported route is file-backed profiles, which the ineligibility message already tells the user. Also rejected: `CLAUDE_CODE_OAUTH_TOKEN` in settings (a plaintext token copy), `launchctl setenv`/shell-profile edits (do not reach running terminals and edit the user's environment), a request proxy (see CLIProxyAPI evaluation).

## Claude Platform spend is persisted as USD deltas

**Accepted 2026-12-18 (#718).** The old stance "balance and spend figures are not persisted" is narrowed. `ClaudePlatformService` now publishes the month-to-date spend counter (only that, never the credit balance) as a `.usd` usage observation, and `ProviderUsageLedger` accumulates its deltas exactly as it does for OpenRouter and Copilot. What is stored is a per-day dollar amount keyed by provider, with no organization id or name, so the privacy stance (no account identifiers, no secrets) is unchanged. Balances, the support note and expiry stay in memory. `SimpleUsageProviding.latestUsageObservation` no longer has a default: every provider declares what it publishes, and the ones with nothing to publish (Kimi, Z.ai, Muse, Antigravity) return `nil` with a reason. Claude Platform spend can overlap Claude Code's log-estimated cost when Claude Code runs on an API key; there is no precedent for de-duplicating separate providers, so both rows show.

## The README feature matrix is a contract

**Accepted 2026-12-19 (#719).** The README lists every `ServiceType` against every feature, and `ProviderFeatureMatrixTests` fails when a cell and the code disagree, when a provider or column is missing, or when a "No" has no reason. Expected values come from the capability declarations or from what a surface renders, never from a list in the test. Where no declaration existed, an exhaustive `ServiceType` switch was added (`usageCostSource`, `syncsQuotaToICloud`), so a new case does not compile until it answers.

Why: features shipped for one provider and were forgotten for the others, and the docs drifted without anyone noticing. A new provider now has to implement each row or record why it cannot. A new provider-dependent feature adds a column. Rejected: generating the table into the README (an unreviewed diff can hide a lost feature, and reasons are prose) and a separate provider registry file (a second source of truth).

## Model prices are data in the repository, refreshed from `master`

**Accepted 2026-12-21 (#735).** Prices, including dated schedules, live in `Packages/MeterBarShared/Sources/MeterBarShared/Resources/model-pricing.json` (schema version, `asOf` day, models). The file is embedded in the app and the CLI and is the offline fallback. Before a cost scan, at most once a day, the app downloads the same file from `raw.githubusercontent.com` on `master`: no identifier, no sign-in, no redirects, 10-second timeout, ETag. The switch in Settings → Costs is on by default; no existing setting turned off background network use. The CLI makes no request and reads the app's cached copy.

- **The path and the schema are a contract with released apps.** Moving the file strands them, and a merge that changes it reaches users within a day, without a release. A breaking format needs a new file, not a new version in this one.
- **What is accepted:** the known schema version, no older than the bundled `asOf` and at most one day ahead of the clock (`asOf` is a UTC day, and reviewers can be ahead of UTC), every bundled model still present, every rate finite, not negative and within 10× of the bundled one. One bad rate rejects the whole file. The last valid copy stays in use, and a cached copy is validated again on load.
- **A price change invalidates cost totals.** Scan caches and the stored summary carry the price revision they were computed with.
- **Review:** `model-pricing-check.yml` compares the file with LiteLLM's list every week and opens a pull request. It never pushes to `master` or merges. A test fails when `asOf` is too old.
- **Unknown is shown as unknown.** A model without its own price is estimated at the provider default and named in `estimatedModels`. A Cursor request count without a limit has no gauge; the guessed 500-request total is gone.

Why: a hardcoded table is wrong from the day a provider changes a price until the user installs a release. Rejected: a backend of our own (cost, uptime and a server that sees every install, for one static file) and fetching LiteLLM's list at runtime (a third party could change users' cost figures with no review, the file is far larger, and its model names and dated prices do not match ours).

## Crash and hang diagnostics are local-only MetricKit

**Accepted 2026-12-21 (#736).** The old stance "no crash reporting, intentional until someone asks" is replaced. `CrashDiagnosticsController` subscribes to `MXMetricManager` at launch (behind the `DiagnosticPayloadSource` seam, so tests inject payloads) and `CrashDiagnosticsStore` keeps the latest ten `MXDiagnosticPayload` JSON documents (crashes, hangs, CPU and disk-write exceptions) in `Application Support/MeterBar/Diagnostics`, owner-only, at most 256 KB each (an oversized payload loses its call stacks first, then is skipped), deduplicated by content hash. Settings > About > Diagnostics offers **Copy diagnostics** and **Clear**.

- Nothing is sent anywhere. No SDK, no third party, no network. The only exit is the user's own paste.
- Payloads are stored raw and scrubbed at copy time (`DiagnosticsScrubber`): home paths, user and host names, emails and credential-like strings are replaced, and the report says to read it before posting. Scrubbing at copy time means a better scrubber also protects payloads stored by an older build.
- The OS decides when payloads arrive, usually the next launch after the event, so a crash cannot be summoned for a manual test; the pipeline is tested with recorded payload shapes through the fake source.
- Rejected: Sentry/Crashlytics-style upload (contradicts the no-telemetry promise and needs a backend and a consent flow), and writing our own signal handler (unsafe, and MetricKit already symbolicates what matters).
- Revisit if payloads prove too thin to debug from, or if an opt-in upload is ever requested; that would need its own ADR and README change.
