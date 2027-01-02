<p align="center">
  <img src="docs/logo.svg" alt="MeterBar" width="128" height="128">
</p>

<h1 align="center">MeterBar</h1>

<p align="center">
  <strong>Track your AI coding assistant usage limits from the menu bar</strong>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Platform-macOS%2026+-black?logo=apple" alt="macOS 26+">
  <img src="https://img.shields.io/badge/Swift-5-orange?logo=swift" alt="Swift 5">
  <img src="https://img.shields.io/badge/SwiftUI-blue?logo=swift" alt="SwiftUI">
  <img src="https://img.shields.io/badge/License-MIT-green" alt="MIT License">
</p>

---

> MeterBar ships outside the Mac App Store. The app is not sandboxed — it must read other tools’ local logs and credentials. Install with Homebrew or download a notarized build from [Releases](https://github.com/VincentShipsIt/meterbar.dev/releases).

A lightweight macOS menu bar app that monitors Claude Code, Codex CLI, xAI (Grok and Cursor),
OpenRouter, Kimi Code, Z.ai, GitHub Copilot, Muse Code, Muse, Antigravity, and Claude Console API credit at a glance — then tells you which provider still has
headroom, warns you before you hit a wall, and can resume your blocked sessions
by itself once a limit resets.

## Screenshots

<p align="center">
  <img
    src="https://meterbar.dev/product/overview.png"
    alt="MeterBar overview window tracking Codex, Claude, and Cursor usage limits"
    width="800"
  >
</p>

Screenshot generation and the separate website-asset publishing step are documented in [the screenshot guide](docs/readme-screenshots.md).

## Features

### Monitoring

- **Menu Bar App**: Quick access to usage data from your menu bar
- **Per-Account Menu Bar Items**: Give up to 4 Claude Code, Codex, xAI or OpenRouter accounts their own status item, or use one merged item with an in-menu account switcher (Settings → General → Menu Bar Accounts)
- **Multi-Service Support**: Track Claude Code, Codex CLI, xAI (Grok and Cursor in one card), OpenRouter, Kimi Code, GLM Coding Plan, GitHub Copilot, Muse Code, Muse (the muse.ai app plan), Antigravity, and Claude Platform (Console API credit)
- **Provider Status**: Service-health monitoring for every provider that publishes a status page, so you can tell a provider outage apart from your own exhausted quota
- **Widget Support**: macOS widget for at-a-glance monitoring
- **Zero Configuration for CLI Providers**: Reuses local CLI sign-ins without password entry
- **Real-time Updates**: Background refresh defaults to 10 minutes, with an opt-in 1–30 minute
  adaptive cadence and prompt catch-up after wake
- **Private Multi-Mac Sync**: Opt in to combine daily usage, estimated cost, and shared quota state
  across your Macs through your private iCloud database
- **Pace-aware Bars**: Usage bars show quota left with an expected-pace marker and burn-rate projection
- **Color-coded Status**: Green (healthy), Orange (tight), Red (critical/exhausted)

### Automation

- **Session Wake**: Watch one Claude or Codex account and automatically resume its blocked sessions, one at a time, once the limit resets — the watcher keeps running after MeterBar quits ([details](#session-wake))
- **Fallback accounts**: Optionally use the ordered Claude Code or Codex account list as a failover chain when the live account's primary quota is exhausted. MeterBar restores the preferred account after reset.
- **Pre-limit Alerts**: Two configurable thresholds — an early heads-up as a quota tightens, and a stronger alert as it runs out ([details](#alerts))
- **Event Integrations**: Run a local command or POST quota transitions to a webhook ([details](#event-integrations))

### Cost and optimization

- **Local Cost Scan**: 30-day token spend computed from local session logs — nothing is uploaded unless you turn on the opt-in public profile
- **Provider-reported Spend**: Daily spend for OpenRouter, GitHub Copilot and Claude Platform, built from the dollar totals those providers report
- **Usage Tab**: One reporting window over tokens and spend: a headline strip, a time series stackable by provider, token type or model, a breakdown by model, origin, project or provider with each row's input/output/cache mix, and an insights column that says what to trim and how far to trust the numbers
- **What To Use Next**: At the top of Limits, ranks which provider has the most headroom right now
- **Display Currency**: Keep USD as the default or choose EUR with daily ECB reference rates and an offline cache (Settings → Costs)

### Scripting

- **CLI Tool**: `meterbar usage`, `meterbar cost` and `meterbar route`, with a versioned `--json` schema ([details](#cli-tool))
- **Local HTTP Endpoint**: `meterbar serve` exposes the same cached data read-only over loopback ([details](#http-endpoint))

## Supported Services

| Service | Auth Method | Metrics Tracked |
|---------|-------------|-----------------|
| **Claude Code** | Keychain OAuth token (`/api/oauth/usage`); CLI `/usage` fallback | 5h session, 7-day all models, 7-day Sonnet |
| **Codex CLI** | OAuth token from `codex login` | 5h limit, weekly limit, code review |
| **OpenRouter** | User-provided API key stored in Keychain | Account credits, spend, per-key limits |
| **xAI** | Cached `grok login` session (official CLI) plus Cursor's local database. One card, one weekly gauge | Shared weekly pool, reset time, extra credits; legacy Cursor accounts add their monthly pools and on-demand spend as extra rows |
| **Kimi Code** | Kimi Code's own sign-in file (read-only), or an API key stored in Keychain. Off until you enable it in Settings → Providers | 5-hour and weekly windows, monthly windows when the plan reports them, booster-wallet balance |
| **GLM Coding Plan** | Coding Plan API key stored in Keychain; you choose the international (`api.z.ai`) or mainland (`open.bigmodel.cn`) region. Off until you enable it in Settings → Providers | 5-hour and weekly credit windows, monthly MCP tool allowance, and a peak / off-peak indicator |
| **GitHub Copilot** | Fine-grained token stored in Keychain, read through GitHub's documented billing API. Off until you enable it in Settings → Providers | A monthly budget bar **only** for organization-managed licences with a user-level budget (needs the billing role). Personal and legacy plans show their usage state — GitHub documents no allowance for them, so MeterBar does not guess one |
| **Muse Code** | Read-only Muse CLI sign-in (`muse login`). Off until you enable it in Settings → Providers. MeterBar asks `muse usage --json` (Muse CLI 1.5.5 or later) and needs no Keychain access then. With an older CLI, or if that fails, Connect may ask for Keychain access — choose Always Allow | Session and weekly windows when the account reports them. An idle 5-hour window is not shown as 0% |
| **Muse** | The plan behind the Muse app and muse.ai, which is separate from Muse Code. Sign in at `muse.ai` in your browser, then click **Connect Muse** in Settings → Providers. MeterBar copies the `muse.ai` cookies, and only those, from Chromium browsers or Firefox (read with [SweetCookieKit](https://github.com/steipete/SweetCookieKit)), keeps them in Keychain and sends them to `muse.ai` alone. macOS asks for the browser's Keychain key, and on macOS 27 the browser may also have to be turned on under MeterBar in Privacy & Security → Files & Folders. Safari is not supported; pasting the `Cookie` header still works. The Muse app's own sign-in is not touched. Off until you enable it. When the site rejects the session, MeterBar reads the same browser profile again without a prompt, and asks you to reconnect only if that fails | The weekly limit and its reset, plus purchased additional tokens while any are left. Reads what the site's own settings page reads, which is not a documented API, so a change to the site can stop it until MeterBar is updated |
| **Antigravity** | The installed `agy` CLI (Antigravity 1.1.11 or later). MeterBar checks `agy --version` first and sends nothing else to an older one, then runs `agy -p /usage --output-format json` at most every two minutes (a failure you can fix, such as not being signed in, is not held back, so the next refresh sees the fix); `agy` keeps its own sign-in and MeterBar never reads an Antigravity credential or calls a Google endpoint. Off until you enable it in Settings → Providers. If `agy` is missing, the **Install** button there opens Terminal with Google's installer (`~/.local/bin`, no sudo), which runs only after you press Return | The Gemini group's 5-hour and weekly windows, plus the Claude and GPT group's windows as labelled rows. The output is not a published schema: when no group can be read at all, the card shows a read failure rather than a guess. A group or window MeterBar cannot identify is left out, never guessed, while the readable ones still show |
| **Claude Platform** | Your Claude Console session: paste the `Cookie` header from a signed-in `platform.claude.com` request in Settings → Providers. MeterBar keeps only the `sessionKey` value in Keychain and sends it to `platform.claude.com` alone; no browser cookie store is read. An `sk-ant` API key cannot read billing, so it is not used. Off until you enable it. The cookie expires periodically and MeterBar asks for a fresh one when the Console rejects it | The API credit for your Console API organization: the monthly API credit a Max or Team plan includes (soonest-expiring grant, as a dollar bar), purchased credit, other grants, and month-to-date spend. Credit grants expire rather than reset, so no reset countdown is shown. Reads the Console's own billing endpoints, which are not a documented API |

### Provider feature matrix

What MeterBar supports for each provider. Numbers in brackets point to the notes below the tables.

<!-- provider-feature-matrix:start -->
<!-- Checked against the code by ProviderFeatureMatrixTests. Every "No" needs a note. -->

#### Tracking

| Provider | Quota gauge | Extra usage | Usage history | Cost figure | Status page |
|---|---|---|---|---|---|
| **Claude Code** | Windows | Yes | Local logs | Price table | Yes |
| **Codex** | Windows | No (1) | Local logs | Price table | Yes |
| **xAI** | Windows | Yes | Local logs | Provider-reported | Yes |
| **OpenRouter** | Dollars | No (1) | Spend ledger (2) | Provider-reported | Yes |
| **Kimi Code** | Windows | Yes | No (3) | No (3) | No (4) |
| **GLM Coding Plan** | Windows | No (1) | No (5) | No (5) | No (4) |
| **GitHub Copilot** | Dollars | No (1) | Spend ledger (6) | Provider-reported | Yes |
| **Muse Code** | Windows | No (1) | Local logs | Price table (7) | No (4) |
| **Muse** | Windows | No (25) | No (24) | No (24) | No (4) |
| **Claude Platform** | Dollars | No (1) | Spend ledger (8) | Provider-reported | No (9) |
| **Antigravity** | Windows | No (1) | Local logs | Price table (7) | No (4) |

#### Accounts and automation

| Provider | Multi-account | Account fallback | Routing | Reset redemption | Session Wake | Guard profile | Alerts | Event integrations |
|---|---|---|---|---|---|---|---|---|
| **Claude Code** | Yes | Yes | Yes | No (10) | Yes | Yes | Per account | Per account |
| **Codex** | Yes | Yes | Yes | Yes | Yes | Yes | Per account | Per account |
| **xAI** | Yes | No (11) | Yes | Yes | No (12) | Yes | Per account | Per account |
| **OpenRouter** | Yes | No (11) | Yes (13) | No (14) | No (12) | No (15) | Per account | Per account |
| **Kimi Code** | No (16) | No (11) | Yes | No (14) | No (12) | No (15) | Provider-wide | Provider-wide |
| **GLM Coding Plan** | No (16) | No (11) | Yes | No (14) | No (12) | No (15) | Provider-wide | Provider-wide |
| **GitHub Copilot** | No (16) | No (11) | Yes (13) | No (14) | No (12) | No (15) | Provider-wide | Provider-wide |
| **Muse Code** | No (16) | No (11) | Yes | No (14) | No (12) | No (15) | Provider-wide | Provider-wide |
| **Muse** | No (16) | No (11) | Yes | No (14) | No (12) | No (15) | Provider-wide | Provider-wide |
| **Claude Platform** | No (16) | No (11) | Yes (13) | No (14) | No (12) | No (15) | Provider-wide | Provider-wide |
| **Antigravity** | No (16) | No (11) | Yes (17) | No (14) | No (12) | No (15) | Provider-wide | Provider-wide |

#### Surfaces and sharing

| Provider | App and menu bar | Widget | `usage`, `doctor`, `serve /usage` | `cost`, `serve /cost` | Token receipt | Limits card | Public profile | iCloud sync |
|---|---|---|---|---|---|---|---|---|
| **Claude Code** | Yes | Yes | Yes | Yes | Yes | Yes | Windows and tokens | Usage and quota |
| **Codex** | Yes | Yes | Yes | Yes | Yes | Yes | Windows and tokens | Usage and quota |
| **xAI** | Yes | Yes | Yes | Yes | Yes | Yes | Windows and tokens | Usage and quota (18) |
| **OpenRouter** | Yes | Yes | Yes | Yes | No (19) | Yes | No (20) | Usage (21) |
| **Kimi Code** | Yes | Yes | Yes | No (22) | No (22) | Yes | Windows | No (23) |
| **GLM Coding Plan** | Yes | Yes | Yes | No (22) | No (22) | Yes | Windows | No (23) |
| **GitHub Copilot** | Yes | Yes | Yes | Yes | No (19) | Yes | No (20) | Usage (21) |
| **Muse Code** | Yes | Yes | Yes | Yes | Yes | Yes | Windows and tokens | Usage (21) |
| **Muse** | Yes | Yes | Yes | No (22) | No (22) | Yes | Windows | No (23) |
| **Claude Platform** | Yes | Yes | Yes | Yes | No (19) | Yes | No (20) | Usage (21) |
| **Antigravity** | Yes | Yes | Yes | Yes | Yes | Yes | Windows and tokens | Usage (21) |

#### Notes

1. MeterBar reads no separate overage allowance or wallet from this source.
2. History starts with MeterBar's first reading: OpenRouter reports a running total, which cannot be backfilled.
3. Kimi Code has no supported local token log, and its usage API reports current windows, not past usage.
4. No verified first-party status page covers this product.
5. Z.ai's model-usage and tool-usage endpoints publish no schema, units or time zone, so MeterBar does not read them, and there is no local token log.
6. History starts with MeterBar's first reading and only builds up for accounts with a GitHub budget. Copilot has no supported local token log.
7. Tokens from a model with no verified price are counted but not priced.
8. Organization-wide API spend. It can overlap Claude Code's estimated cost when Claude Code runs on an API key; MeterBar does not de-duplicate the two.
9. `status.claude.com` does not cover Console billing, so it is not shown for this provider.
10. Banked resets are displayed; MeterBar cannot redeem them.
11. Only Claude Code and Codex CLI sign-ins can be switched on disk. MeterBar never switches any other provider.
12. Waking needs a CLI session MeterBar can resume. Only the Claude Code and Codex runtimes are supported.
13. Routed as metered usage, and only while a session or weekly limit is reported. A balance alone is rejected with `no_quota_window`.
14. The provider offers no banked reset that MeterBar can redeem.
15. No separate CLI profile directory to select; `meterbar guard` still checks the provider's quota.
16. One sign-in or key at a time.
17. Ranked on one group: Gemini, or the first readable group when Gemini is missing. Any other group is displayed but not routed on.
18. Quota windows sync only when a Cursor sign-in supplies the account identity.
19. Reports dollar amounts only. The receipt shows tokens, which come from local logs.
20. The public page shows quota windows and tokens, never account balances or provider-reported spend.
21. Daily usage syncs; quota windows stay on this Mac because MeterBar reads no account identity that two Macs could match.
22. No usage history, so there are no tokens or costs to show.
23. No usage history to sync, and MeterBar reads no account identity that two Macs could match for the quota windows.
24. muse.ai reports only the current week's percentage, not past usage or a price, and the Muse app keeps no local token log MeterBar can read.
25. Purchased additional tokens are shown as their own row. muse.ai reports no pay-as-you-go extra usage.

<!-- provider-feature-matrix:end -->

## Installation

### Agent Install Prompt

Paste this into your local coding agent to have it install MeterBar for you:

```text
Install MeterBar on this Mac. First verify this is macOS 26 or newer and that Homebrew is available. Install with: brew tap VincentShipsIt/tap && brew install --cask VincentShipsIt/tap/meterbar. If Homebrew is missing, ask before installing Homebrew. After installing, verify /Applications/MeterBar.app exists and that the meterbar CLI is linked, then open MeterBar. Do not ask me for API keys or paste secrets; for usage data, tell me to run claude login, codex login, and log into Cursor if I want those providers tracked.
```

### Homebrew (Recommended)

```bash
brew tap VincentShipsIt/tap
brew install --cask VincentShipsIt/tap/meterbar
```

To update:
```bash
brew upgrade --cask VincentShipsIt/tap/meterbar
```

Homebrew installations continue to update through Homebrew. Direct-download builds from v1.7.1 onward can also use **Settings → General → Software Update**. Automatic checks are disabled until you explicitly opt in; **Check Now** always performs a one-time manual check.

### Manual Download

Download the latest release from [meterbar.dev](https://meterbar.dev).

Releases after v1.6.1 are Developer ID signed and notarized, so direct downloads open without Gatekeeper warnings. For v1.6.1 and earlier (ad-hoc signed only), right-click and select "Open" the first time, or run `xattr -cr /Applications/MeterBar.app`.

Starting with v1.7.1, direct-download releases include Sparkle 2 and consume an EdDSA-signed `appcast.xml` published with each GitHub Release. Older versions without Sparkle cannot discover v1.7.1 automatically and must be upgraded once manually.

Maintainer setup and release verification are documented in [docs/sparkle-updates.md](docs/sparkle-updates.md).

### Build from Source

Prerequisites: macOS 26+, Xcode 26+

```bash
git clone https://github.com/VincentShipsIt/meterbar.dev.git
cd meterbar.dev
open MeterBar.xcodeproj
# Build and run (Cmd+R)
```

## Setup

### Claude Code

1. Install Claude Code CLI: `npm install -g @anthropic-ai/claude-code`
2. Log in: `claude login`
3. The app reads usage from Claude Code's authenticated `/api/oauth/usage` endpoint using its Keychain login (first launch shows a one-time Keychain access prompt); if no token is available it falls back to parsing `claude /usage` output
4. Configure each Claude account in Settings with its own `CLAUDE_CONFIG_DIR`. The unscoped default account can use the global Keychain token; any explicitly scoped account uses the CLI.

### Codex CLI

1. Install Codex CLI: `npm install -g @openai/codex`
2. Log in: `codex login`
3. Select your team/workspace when prompted
4. The app automatically reads credentials from `$CODEX_HOME/auth.json` (`~/.codex/auth.json` by default)

### xAI (Grok and Cursor)

xAI tiers share one pool of AI usage across Grok and Cursor, refreshed weekly, so MeterBar shows a single xAI card. It reads two sources and merges them; either one is enough.

1. Install [Grok Build](https://x.ai/cli) and log in: `grok login`
2. Optional: install and log into Cursor IDE. MeterBar reads Cursor's local database, so Cursor accounts on legacy monthly plans keep their "Cursor Models" / "Other Models" pools and on-demand spend as extra rows on the same card. For encrypted sign-ins, choose **Connect Cursor** in xAI settings and allow access to **Cursor Safe Storage** in Keychain. Background refresh never prompts, and decrypted credentials stay in memory. See [Cursor credential access](docs/cursor-credentials.md).
3. Enable xAI under **Settings → General → Tracked Providers**
4. MeterBar asks the official Grok CLI for weekly billing over ACP; that call has not been re-verified against a live merged-plan account. Usage-limit resets are read from grok.com with the cached login token (never logged), the same way Codex reset credits work.

`meterbar usage --provider xai` selects this card. The older `--provider grok` and `--provider cursor` tokens still work as aliases; JSON output always says `xai`. Settings saved before the merge (Grok or Cursor visibility, menu bar pins, widget choices) migrate to xAI automatically.

To track more than one Grok Build account, use **Settings → Providers → xAI → Connection → Add Account**.
Name it and MeterBar creates a separate `GROK_HOME` (`~/.grok-<name>` by default, owner-only) and opens
Terminal on `grok login` for it. Claude and Codex accounts add the same way (`CLAUDE_CONFIG_DIR`,
`CODEX_HOME`). Choose a folder instead to use a profile you already set up. By hand, give each CLI login a
distinct `GROK_HOME` and add that directory:

```bash
GROK_HOME=~/.grok-work grok login
GROK_HOME=~/.grok-personal grok login
```

The existing unscoped login remains the zero-configuration default profile
(`$GROK_HOME` when already exported, otherwise `~/.grok`). Each enabled profile
gets its own card, menu-bar account, widget entry, cache snapshot, refresh
result, and diagnostics check. A failed profile does not block the others.

## Usage

1. **Launch the app** - It appears in your menu bar with the tightest quota's percent left
2. **Click the icon** - The popover shows every provider's quota windows
3. **Open the dashboard** - Full view with limits, token costs, optimization, and settings
4. **Refresh** - Click the refresh icon to update metrics

### Understanding the Display

Each quota window shows the percent **left**, a pace marker for where usage
should be at this point in the window, reset countdowns, and — when a limit is
exhausted — a countdown to when usage resumes.

### Status Colors

| Color | Meaning |
|-------|---------|
| Green | more than 25% of the quota left |
| Orange | 25% or less left - quota is tight |
| Red | 10% or less left - critical or exhausted |

### Dashboard

| Tab | What it shows |
|-----|---------------|
| **Overview** | Current health and local token history |
| **Limits** | Every tracked quota window, ranked by headroom |
| **Usage** | Where tokens and spend go, and how to trim them |
| **Status** | Provider service health |
| **Diagnostics** | Provider setup health |
| **Share** | Social card export |

### Alerts

**Settings → General → Notifications** turns on threshold alerts, with two
independently configurable levels:

- **Warn me** — the first heads-up as a quota tightens
- **Alert me** — a stronger alert as the quota runs out

Both are off until you enable notifications. Disabled providers and stale data
never notify, repeat crossings are deduplicated rather than stacked, and an
alert only claims a quota is *exhausted* when it actually is — configuring the
critical level at "10% left" produces a warning at 10%, not a false
limit-reached banner.

### Fallback accounts

Claude Code and Codex CLI can opt into automatic fallback from their provider
settings. The enabled account order is the chain: the first profile is
preferred, followed by each fallback. MeterBar identifies the live account from
the one profile mapped to the provider's canonical credential path; it never
infers the live account from list order. Missing or ambiguous mappings disable
automatic fallback until the profile layout is repaired.

MeterBar evaluates the chain only when the current refresh successfully reports
the live account's non-estimated primary window exhausted; cached data from a
failed fetch cannot trigger a switch, and it does not add another poll. For
Codex, the session window is primary when present, otherwise the provider's
weekly `primary_window` is used. Notification authorization is required before
a new automatic switch. Each successful switch posts a stable-id macOS
notification, and the live profile is marked in the menu-bar popover and
provider settings. Account-switch delivery to Event Integrations is explicitly
deferred and is not part of fallback-account acceptance; fallback switching
does not invoke the local-command or webhook lanes.
Automatic switching is available only when every enabled profile uses a
provider-owned credential file on the same volume. MeterBar exchanges those
files with macOS's atomic `RENAME_SWAP` operation, verifies the inode mapping,
and keeps a secret-free, atomically persisted recovery journal containing the
provider, account ids, paths, inode ids, and notification metadata only until
the switch notification is delivered. Startup recovery repairs interrupted
account metadata writes and retries an unacknowledged notification without
repeating the credential exchange.

After acknowledgement, a shared `completed-state.json` ledger durably retains
the provider, generation, current account UUID/location/path/inode snapshots,
and immutable path-to-authorized-UUID ownership history. A provider may
atomically replace an account's credential file; under the shared lock MeterBar
accepts the new inode only when the UUID, location, and normalized path are
unchanged. Release and debug builds use the ledger to prevent stale metadata
from repeating an exchange and to ensure a removed path cannot be reassigned to
a new account UUID. It contains neither credential bytes nor account display
names. Credential bytes are never copied into MeterBar storage or logs. Claude
Keychain and mixed
Keychain/file layouts are intentionally ineligible: Security.framework does
not provide an atomic multi-item transaction, so MeterBar refuses to risk a
partial credential exchange.

A request already in flight keeps the credential it started with and may fail;
its next CLI request uses the newly live account. The preferred profile is
restored once a later refresh observes its reset.

### Session Wake

**Settings → Automation** watches a single Claude or Codex account and, once its
limit resets, automatically resumes the sessions that limit blocked — one at a
time, not all at once. A one-time confirmation explains this the first time you
turn it on.

The watcher runs as a launch agent, so it keeps working after you quit MeterBar.
Only one watcher runs at a time across the app and the CLI; a cross-process lock
prevents two from racing each other.

## Cost Tracking

The **Usage** tab computes 30-day token spend by scanning your local Claude,
Codex, Grok, Muse Code, and Antigravity session logs. The scan is incremental and
resumable — it caches per-file results and picks up where it left off rather than
re-reading the whole corpus each time. Antigravity and
Muse Code tokens from a model with no verified price are counted but not priced; an
unrecognized Claude or Codex model is estimated at a default rate. The scan reads only
files already on your disk and uploads nothing.

OpenRouter, GitHub Copilot and Claude Platform have no local token log. They report a
running dollar total instead, so MeterBar records the increase between refreshes and
shows it as daily spend, without tokens or a model breakdown. History starts with the
first reading and cannot be backfilled. Copilot spend only builds up for accounts with a
GitHub budget. Claude Platform spend covers the whole organization, so it can overlap
Claude Code's estimated cost if you run Claude Code on an API key. Kimi Code and Z.ai
have no usage history.

Choose **USD** or **EUR** under **Settings → Costs**. USD is the default and
needs no conversion. When EUR is selected, MeterBar refreshes the official ECB
reference rate daily and keeps the last successful quote offline. The refresh
sends no usage or cost data; it only requests the ECB's public daily rate feed.

### Model prices

Estimated costs use a price list that ships with the app, so they work offline.
At most once a day, right before a cost scan, MeterBar also downloads the current
copy of [that list](Packages/MeterBarShared/Sources/MeterBarShared/Resources/model-pricing.json)
from this repository on `raw.githubusercontent.com`. The request carries no
identifier, sign-in, usage or cost data. A download that fails, or that contains
a price that looks wrong, is ignored and the last good list stays in use. Turn it
off under **Settings → Costs → Model Prices**.

A Claude, Codex or OpenAI model with no price of its own is estimated from a
similar model or its provider's default rate, and the Usage tab and
`meterbar cost --json` name those models. Antigravity and Muse Code show no cost
for a model without a price.

## CLI Tool

MeterBar includes a command-line tool for scripts and automation.

```bash
# Show current usage
meterbar usage

# JSON output for scripts
meterbar usage --json

# Filter by provider (claude, codex, xai, openrouter, kimi, zai, copilot, muse-code, muse-app, claude-platform,
# antigravity;
# grok and cursor are still accepted as aliases of xai)
meterbar usage --provider claude

# Show token costs from the app's last local scan, plus provider-reported spend
meterbar cost

# JSON output
meterbar cost --json

# Ask where a task should go: provider, account, model tier, fallbacks, and why.
# Recommendation only — reads cached usage and leaves work execution to you.
meterbar route --task implementation
```

`meterbar route` ranks every enabled provider from cached quota and health. A provider whose cache holds no usable quota window, for example one that only reports a balance, is rejected with `no_quota_window`. Antigravity is ranked on its Gemini group, or on the first readable group when Gemini is missing. Hidden providers are omitted, and a missing or unreadable configuration never enables an opt-in provider. `provider_unsupported` stays reserved in the schema; no provider returns it today. Route exits with 0 for a recommendation, 11 for a known capability, enablement, policy or quota restriction, 12 when every rejection is a data problem (or there are no candidates), and 13 for invalid input. See [the CLI JSON contract](docs/cli-json-schema.md).

`meterbar cost` reports the MeterBar app's cached 30-day scan (run one from
the app's Usage tab) together with the recorded provider-reported spend, so the CLI and the app always show the same numbers.
The [`--json` schema](docs/cli-json-schema.md) is versioned for third-party integrations.

### HTTP Endpoint

`meterbar serve` exposes the same cached data over a local HTTP endpoint, for
status bars, dashboards, and scripts that would rather poll a URL than shell out.

```bash
meterbar serve
# meterbar serve listening on http://127.0.0.1:47663
# Endpoints: GET /usage, GET /cost (Authorization: Bearer <token> required)
# Bearer token (generated, shown once): ...
```

The endpoint is **read-only** — it serves the cache and never triggers a provider
refresh or mutates state. It binds to loopback only unless you pass
`--allow-remote`, requires a bearer token on every request (generated and printed
once at startup if you do not supply `--token`), and rate-limits to 5 requests
per second per client address by default, so one noisy caller cannot starve
another.

`--allow-remote` exposes a **plaintext HTTP** listener on your network. The
bearer token and cached usage/cost data are not encrypted in transit, so use it
only on a trusted private network or place MeterBar behind a TLS-terminating
reverse proxy. Do not expose the listener directly to the public internet.

### Event Integrations

Settings → General → Event Integrations can run a literal-argv local command or
POST quota transitions to a webhook. Both lanes and every event/provider/account
scope are off until explicitly enabled. The
[versioned webhook contract](docs/quota-event-webhooks.md) documents the exact
payload, transition semantics, and outbound security boundary.

The CLI is automatically installed when using Homebrew. For manual installs, it's located at:
```
/Applications/MeterBar.app/Contents/Helpers/meterbar
```

## How It Works

MeterBar reads usage data from local CLI output, local credential stores, and provider APIs:

```
macOS Keychain           # Claude Code OAuth token (Claude Code-credentials)
claude /usage            # Claude Code usage fallback (CLI output)
~/.claude/               # Claude Code account metadata and local sessions
$CODEX_HOME/auth.json    # Codex CLI OAuth token (defaults to ~/.codex/auth.json)
~/Library/Application Support/Cursor/  # Cursor local DB (xAI card, legacy Cursor pools)
$GROK_HOME/auth.json     # Grok CLI login (xAI weekly quota via ACP; resets via grok.com)
```

It then uses the respective local source or API to fetch current usage data:
- Claude Code (primary): `https://api.anthropic.com/api/oauth/usage`, using the `Claude Code-credentials` Keychain OAuth token
- Codex: `https://chatgpt.com/backend-api/wham/usage`
- xAI (Grok source): official `grok agent` ACP `_x.ai/billing`, or `_x.ai/account/usage` on newer builds, for the weekly gauge; grok.com `ConsumerUiSvc/GetRemainingResets` for usage-limit resets
- Claude Platform (opt-in): read-only `GET`s to `platform.claude.com/api/organizations`, `…/prepaid/credits` and `…/current_spend` with the pasted `sessionKey` cookie
- Muse (opt-in): the settings page's own request to `https://muse.ai/` with the connected browser session or pasted cookie, plus the site's public script files (without the cookie) to find that request after the site changes

Claude Code usage reads the authenticated `/api/oauth/usage` endpoint — the same data Claude Code's own `/usage` screen shows — because `claude /usage` no longer renders in a headless (non-interactive) spawn. Parsing the CLI output is kept as a fallback and can be forced by turning off "Claude Code OAuth usage" in Settings.
- Explicitly scoped Claude accounts are tracked by running `claude /usage` with each account's configured `CLAUDE_CONFIG_DIR` (they have no profile-specific Keychain token of their own).
- xAI (Cursor source): Local SQLite queries

**No provider API keys are required for CLI-backed services** - the app reuses local Claude Code, Codex, and Grok sign-ins. The unscoped default Claude Code account's Keychain OAuth token is read to fetch usage (a one-time macOS Keychain prompt on first launch). Grok weekly quota still goes through the official CLI; the cached login token is used only for usage-limit resets and is never logged.

## Privacy & Security

- CLI sign-ins stay where each CLI keeps them. Keys, tokens and cookies you enter in MeterBar are stored in your macOS Keychain
- Cost figures come from session logs already on your disk and from the dollar totals some providers report; MeterBar keeps the daily amounts on this Mac, and no log content leaves the machine
- Multi-Mac sync is off by default. When enabled, it sends compact daily rollups, coarse quota
  windows/reset times, and deterministic hashes of provider account IDs to your private iCloud database.
  It never sends raw account IDs, credentials, or log content.
- Public profile is off by default. When you turn it on (Share → Public profile), MeterBar
  publishes each provider's quota windows and optional plan when its account ownership
  is unambiguous, plus your 30-day token and session totals, top models, and daily tokens
  for the last 7 days to a random `meterbar.dev/u/<id>` link, and refreshes it while it is on.
  Turning it off, or resetting the link, deletes the published copy. It never includes your name, email,
  account names, folders, project names, or credentials ([contract](docs/public-profile-contract.md)).
- By default MeterBar downloads its model price list from this public GitHub repository at most
  once a day. Like any download it shows GitHub your IP address; it sends no identifier, sign-in,
  usage or cost data. Turn it off in Settings → Costs.
- No usage data is sent beyond providers' own usage endpoints by default. An explicitly
  enabled webhook sends only the documented quota event fields to the URL the
  user configured; credentials and config paths are never included.
- `meterbar serve` is opt-in, read-only, loopback-bound by default, and token-gated.
  `--allow-remote` is plaintext HTTP; use a trusted private network or a TLS proxy.
- The main app is **not** sandboxed — it must read other tools' credential/log files
  (`~/.claude`, `~/.codex`, Cursor's local database) and run the `claude` and `grok` binaries. The
  widget extension is sandboxed. Hardened runtime is enabled for both.
- No analytics, telemetry, or crash reporting service (the opt-in public profile above is the only feature that talks to a MeterBar host)
- Crash and hang diagnostics stay on your Mac, and this feature uploads nothing (iCloud sync and webhooks are separate opt-in features described above): macOS hands MeterBar its own crash, hang and CPU/disk-exception reports through Apple's MetricKit, and the latest ten are kept in `~/Library/Application Support/MeterBar/Diagnostics` (owner-only, size-capped). They leave the machine only if you choose **Settings → About → Diagnostics → Copy diagnostics**, which puts a copy on the clipboard with home paths, user and host names, email addresses and credential-like values removed. Read it before you paste it into an issue. **Clear** deletes the stored reports
- Open source for full transparency

## Architecture

- **SwiftUI** - Modern declarative UI
- **Combine** - Reactive data flow
- **Hardened Runtime** - Enabled for app and widget (the main app is un-sandboxed by
  design so it can read local CLI credential/log files)
- **URLSession** - Native networking

## Troubleshooting

### "Not Connected" or "Not configured" for a service

Make sure you're logged into the CLI tool:
```bash
claude login   # For Claude Code
codex login    # For Codex CLI
grok login     # For xAI (Grok Build)
```

If the app still shows "Not Connected" or "Not configured", re-run the login command. MeterBar treats expired local OAuth tokens as disconnected so it does not keep making failing usage requests.

### Codex showing "Free" instead of Team

Run `codex logout && codex login` and select your team workspace when prompted.

### App can't read credentials

The app reads CLI credential files from `$CODEX_HOME/auth.json` (`~/.codex/auth.json` by default), checks for the Grok CLI login, and reads Cursor's local database. If you built from source with App Sandbox enabled, those accesses will fail — the shipped configuration keeps the main app un-sandboxed for this reason.

## Contributing

Contributions welcome! Please open an issue first to discuss changes.

## License

MIT License - see [LICENSE](LICENSE) for details.
