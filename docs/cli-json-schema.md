# MeterBar CLI JSON schema

`meterbar usage --json`, `meterbar cost --json`, `meterbar refresh --json`,
`meterbar guard --json`, and `meterbar route --json` emit stable, versioned JSON for menu bars, shell prompts,
dashboards, and other third-party integrations.
Human-readable output remains the default when `--json` is absent. `meterbar serve` exposes the
same versioned usage/cost documents over a local HTTP endpoint instead of standard output.

## Compatibility contract

- Every document contains `schemaVersion`. The current version is `1`.
- Fields may be added without changing the version. Existing fields will not be removed, renamed,
  or change type within version 1.
- Consumers should reject unsupported major schema versions rather than guessing their shape.
- Dates use UTC ISO 8601 strings. Provider arrays and usage windows have deterministic ordering.
- Optional values are omitted when the provider or cached source did not supply them.
- JSON is the only content written to standard output for these commands.

Provider identifiers are stable tokens: `claude`, `codex`, `xai`, `openrouter`, `kimi`, `zai`, `copilot`, `muse-code`, `muse-app`, `claude-platform`, and `antigravity`. A token selects exactly that provider (`claude` never also matches `claude-platform`); `grok` and `cursor` are retired tokens that still parse as aliases of `xai` (Grok and Cursor are one provider; output always says `xai`); any other `--provider` value is a case-insensitive substring of a provider name (so `muse` selects both Muse Code, `muse-code`, and Muse, `muse-app`: two separate plans). `displayName` is a label and can change: on 2026-12-29 "OpenAI Codex", "Google Antigravity" and "Z.ai GLM Coding Plan" became "Codex", "Antigravity" and "GLM Coding Plan". The old names still work as filters in `usage`, `doctor` and `GET /usage`; `guard` accepts only the tokens above.

## Usage

```sh
meterbar usage --json
meterbar usage --provider codex --json
meterbar usage --account Work --json
meterbar usage --provider claude --account 00000000-0000-0000-0000-000000000012 --json
```

Version 1 shape:

```json
{
  "schemaVersion": 1,
  "providers": [
    {
      "provider": "codex",
      "displayName": "Codex",
      "lastUpdated": "2026-07-14T10:00:00Z",
      "windows": [
        {
          "kind": "session",
          "used": 42.5,
          "total": 100,
          "percentUsed": 42.5,
          "percentLeft": 58,
          "resetAt": "2026-07-14T15:00:00Z",
          "windowSeconds": 18000,
          "quotaBand": "healthy",
          "estimated": false
        }
      ],
      "extraUsage": {
        "state": "off"
      },
      "resetCreditsAvailable": 2
    }
  ]
}
```

`windows[].kind` is only `session`, `weekly`, or `codeReview`. That enum is closed in version 1:
consumers may switch on it exhaustively. Extra reported periods are appended as additional
`windows[]` entries that still use one of those three tokens — short cadences (`session`,
`daily`) reuse `session`, longer cadences (`weekly`, `monthly`, `billing`, `unknown`) reuse
`weekly`. Multiple entries may therefore share a `kind`. `percentUsed` is clamped to `0...100`
for display, while `used` and `total` preserve the source values. `percentLeft` and `quotaBand`
use MeterBar's shared quota rules; `quotaBand` is `healthy`, `tight`, `critical`, or `exhausted`.
`estimated` identifies totals MeterBar inferred instead of receiving from the provider.

A Codex credit balance is an additional window. Its `label` is `Credits`. `reading` is
`allowance` when a finite workspace allowance is the pool being spent, `remainder` when only
a prepaid balance is known, or `unlimited` when credits do not deplete. `used` and `total`
are credit counts, not currency. `percentUsed`, `percentLeft`, and `quotaBand` are omitted
for `remainder` and `unlimited` because those payloads have no denominator. A measured quota
window omits `reading` and `label`.

`windows[].periodKind` is the additive identity field. It names the provider-reported cadence
(`session`, `daily`, `weekly`, `monthly`, `billing`, `unknown`) even when `kind` stays a legacy
slot token. A monthly xAI allowance therefore stays `kind: "weekly"` and adds
`"periodKind": "monthly"`. An extra daily period is `kind: "session"` plus
`"periodKind": "daily"`. The key is omitted when the cache did not record a cadence. Do not
treat `kind` as the human title or as unique within a provider.

`extraUsage.state` is `on`, `off`, or `unknown`; its optional `detail` is provider-supplied display
context. `resetCreditsAvailable` is present only when the provider reports banked reset credits.
`requestsUsed` is the number of requests used this billing cycle. It is present only when the
provider reports that count without a quota; no `windows[]` entry stands for it.

### Accounts

Claude, Codex, and xAI (Grok profiles) can have more than one profile. `providers[]` stays the representative
provider-wide snapshot (`loadMetrics()`), so schema-v1 consumers that only read `providers` keep
working. When the app-group account cache (`loadAccountMetrics()`) has snapshots, the document
also includes an additive `accounts` array — one entry per cached profile, never a filesystem path,
`GROK_HOME`, or token.

`accounts` is omitted when that cache is empty (legacy provider-only files; the Cursor source folded into xAI has no accounts of its own and never gets fake ones, as do Kimi Code, Z.ai, GitHub Copilot, Muse Code, Muse, Claude Platform, and Antigravity). OpenRouter entries are one per managed API key.

```json
{
  "schemaVersion": 1,
  "providers": [
    {
      "provider": "claude",
      "displayName": "Claude Code",
      "lastUpdated": "2026-07-14T10:00:00Z",
      "windows": []
    }
  ],
  "accounts": [
    {
      "provider": "claude",
      "accountId": "00000000-0000-0000-0000-000000000012",
      "accountName": "Work",
      "lastUpdated": "2026-07-14T10:00:00Z",
      "windows": [
        {
          "kind": "session",
          "used": 80,
          "total": 100,
          "percentUsed": 80,
          "percentLeft": 20,
          "quotaBand": "tight",
          "estimated": false
        }
      ]
    }
  ]
}
```

`--account` / `GET /usage?account=` matches an account id (UUID string) or the exact account name.
Matching is case-insensitive and trims surrounding whitespace; it is not a substring. Duplicate
names return every match, sorted by provider, then name, then id. An unknown account is
deterministic and successful: `accounts` is omitted (or empty after filtering) and `providers[]`
is unchanged except for any `--provider` / `?provider=` filter. Human text prints
`No matching accounts.` instead of the provider rows.

`--provider` / `?provider=` still filters both arrays. Combining `--provider` and `--account`
intersects them. Disabled or deleted profiles are simply absent from the cache — usage never
invents rows for them.

## Cost

```sh
meterbar cost --json
meterbar cost --days 7 --json
meterbar cost --month-to-date --json
meterbar cost --currency EUR --rate 0.92 --json
```

Version 1 shape:

```json
{
  "schemaVersion": 1,
  "lastScannedAt": "2026-07-14T10:00:00Z",
  "period": {
    "requestedDays": 30,
    "coveredDays": 30,
    "isTruncated": false
  },
  "providers": [
    {
      "provider": "claude",
      "displayName": "Claude Code",
      "inputTokens": 1000,
      "outputTokens": 250,
      "cacheCreationTokens": 50,
      "cacheReadTokens": 500,
      "totalTokens": 1800,
      "estimatedCostUSD": 1.25,
      "sessionCount": 3
    }
  ],
  "totalCostUSD": 1.25,
  "totalTokens": 1800
}
```

`providers` holds one entry for each provider whose local session logs recorded usage in the
period: `claude`, `codex`, `xai`, `muse-code`, and `antigravity`, plus `openrouter`, `copilot`, and
`claude-platform` from their polled spend. Antigravity and Muse Code tokens from a model with no verified price are
included with no cost, so `estimatedCostUSD` can be lower than the real figure. An unrecognized
Claude or Codex model is estimated at a default rate. Antigravity and Muse Code logs name no
project, so their usage has no project attribution.

With `--days`, MeterBar derives the response from cached daily rows without rescanning logs.
Current daily rows retain `cacheCreationTokens`; legacy rows explicitly mark that value as
non-authoritative until the app completes a fresh local scan. The version-1 windowed CLI DTO still
omits `cacheCreationTokens` and `sessionCount` to preserve its published JSON shape. Cost-cache
schema v2 introduced day × model and day × project attribution; schema v3 adds the daily
cache-creation authority marker used by iCloud preparation; schema v4 adds local scan-completion
provenance so completed zero-usage scans remain authoritative. When every included row has
attribution, windowed providers may include `modelBreakdowns` and `projectBreakdowns`.
`period.isTruncated` is true when the cache covers fewer days than requested.

### Month-to-date window

`--month-to-date` is a second calendar-aware window alongside `--days`, in the same cached-daily-row
family (no rescan, and mutually exclusive with `--days`). `period.kind` distinguishes the three
period shapes: `"days"`, `"monthToDate"`, or omitted entirely for the full, unwindowed summary (the
version 1 fixture above never sets it, so that response is byte-for-byte unchanged).

`models` is a provider-independent rollup of the same model name across providers.
It is omitted when any selected provider lacks complete model attribution.

`meterbar serve` `GET /cost` accepts the same windows as query parameters:
`?days=7` and `?monthToDate=true`. Combining them prefers month-to-date.

```json
{
  "schemaVersion": 1,
  "lastScannedAt": "2026-07-14T10:00:00Z",
  "period": {
    "requestedDays": 14,
    "coveredDays": 14,
    "isTruncated": false,
    "kind": "monthToDate"
  },
  "providers": [
    {
      "provider": "claude",
      "displayName": "Claude Code",
      "inputTokens": 1000,
      "outputTokens": 250,
      "cacheReadTokens": 550,
      "totalTokens": 1800,
      "estimatedCostUSD": 1.25,
      "modelBreakdowns": [
        {
          "name": "claude-opus-5",
          "inputTokens": 1000,
          "outputTokens": 250,
          "cacheCreationTokens": 50,
          "cacheReadTokens": 550,
          "totalTokens": 1850,
          "estimatedCostUSD": 1.25,
          "sessionCount": 3
        }
      ],
      "projectBreakdowns": [
        {
          "name": "meterbardev",
          "inputTokens": 1000,
          "outputTokens": 250,
          "cacheCreationTokens": 50,
          "cacheReadTokens": 550,
          "totalTokens": 1850,
          "estimatedCostUSD": 1.25,
          "sessionCount": 3,
          "modelBreakdowns": [
            {
              "name": "claude-opus-5",
              "inputTokens": 1000,
              "outputTokens": 250,
              "cacheCreationTokens": 50,
              "cacheReadTokens": 550,
              "totalTokens": 1850,
              "estimatedCostUSD": 1.25,
              "sessionCount": 3
            }
          ]
        }
      ]
    }
  ],
  "totalCostUSD": 1.25,
  "totalTokens": 1800
}
```

Both totals are always derived by summing `providers`, so an empty `providers` array pairs only with
`"totalCostUSD": 0` / `"totalTokens": 0`. As with `--days`, windowed provider entries omit
provider-level `cacheCreationTokens` and `sessionCount`. Breakdown rows retain those fields as part
of their attribution record, so their token total can include cache creation even though the
provider's windowed `totalTokens` does not.

`requestedDays` for a month-to-date window is however many days have elapsed since the 1st of the
current month (inclusive), computed in the local time zone at read time — it is never a cached start
date, so the same cache reports a larger window tomorrow without a rescan or restart.

### Model and project/worktree breakdown

Each provider may carry `modelBreakdowns` plus `projectBreakdowns`: a per-project/worktree rollup
derived from scanned session paths, with its own nested `modelBreakdowns`. Full unwindowed responses
derive them from the scan totals. `--days` and `--month-to-date` derive them from cost-cache v2's
daily attribution and restrict every row to the selected calendar days.

Both fields are omitted when attribution is incomplete. In particular, a migrated v1 cache keeps
its provider totals readable but cannot reconstruct historical model/project rows; MeterBar queues
a normal background rescan, and the CLI omits the incomplete breakdowns until that v2 scan lands.
It never substitutes the full 30-day breakdown into a shorter month window.

```json
{
  "provider": "claude",
  "displayName": "Claude Code",
  "inputTokens": 1000,
  "outputTokens": 250,
  "cacheCreationTokens": 50,
  "cacheReadTokens": 500,
  "totalTokens": 1800,
  "estimatedCostUSD": 1.25,
  "sessionCount": 3,
  "modelBreakdowns": [
    {
      "name": "claude-opus-5",
      "inputTokens": 1000,
      "outputTokens": 250,
      "cacheCreationTokens": 50,
      "cacheReadTokens": 500,
      "totalTokens": 1800,
      "estimatedCostUSD": 1.25,
      "sessionCount": 3
    }
  ],
  "projectBreakdowns": [
    {
      "name": "meterbardev",
      "inputTokens": 800,
      "outputTokens": 200,
      "cacheCreationTokens": 40,
      "cacheReadTokens": 400,
      "totalTokens": 1440,
      "estimatedCostUSD": 1.00,
      "sessionCount": 2,
      "modelBreakdowns": [ ]
    },
    {
      "name": "unknown",
      "inputTokens": 200,
      "outputTokens": 50,
      "cacheCreationTokens": 10,
      "cacheReadTokens": 100,
      "totalTokens": 360,
      "estimatedCostUSD": 0.25,
      "sessionCount": 1,
      "modelBreakdowns": [ ]
    }
  ]
}
```

Every usage event attributes to exactly one project row; an event whose path can't be attributed to
a project lands in an explicit `unknown` row rather than being dropped or guessed. Names are
sanitized before they ever reach the cache or this JSON — no full home-directory paths — and
MeterBar never persists branch names, remotes, prompt content, or credentials to derive them.

### Session breakdown

Each provider may also carry `sessionBreakdowns`: one row per local session (Codex conversation id,
Claude transcript stem, Grok session id). Project rows nest the same sessions under
`projectBreakdowns[].sessionBreakdowns`. The field is omitted when empty. Identifiers are stable
local stems — never working directories, prompts, credentials, branch names, or git remotes.

Session ids are only unique within their own project, so the provider-level list qualifies any name
that would otherwise be ambiguous as `"<project>/<session>"`: the `unknown` fallback bucket always,
and any id recorded under more than one project. Every other row keeps the bare session id. Rows
nested under `projectBreakdowns[]` are already scoped by their parent project and always use the bare
id. Match on the trailing path component if you want to pair a provider-level row with its project.

```json
{
  "sessionBreakdowns": [
    {
      "name": "aabbccdd-1111-2222-3333-444444444444",
      "inputTokens": 1000,
      "outputTokens": 250,
      "cacheCreationTokens": 50,
      "cacheReadTokens": 500,
      "totalTokens": 1800,
      "estimatedCostUSD": 1.25,
      "sessionCount": 3,
      "modelBreakdowns": []
    }
  ]
}
```

### Display currency

`--currency CODE --rate N` (both required together) adds a top-level `displayCurrency` object
converting `totalCostUSD` for display. This is presentation-only: stored and exported cost data
always stays USD, and MeterBar never fetches a live exchange rate — `unitsPerUSD` and `enteredAt` are
exactly what the caller typed for that one invocation. The field is omitted entirely unless both
flags are supplied.

```json
{
  "displayCurrency": {
    "code": "EUR",
    "unitsPerUSD": 0.92,
    "enteredAt": "2026-07-20T10:00:00Z",
    "totalCostConverted": 1.15,
    "source": "manual"
  }
}
```

`source` is always `"manual"` — a marker (not a variant to branch on today) that a future live-rate
source, if ever added, would need to distinguish itself from.

### Pricing provenance

Added in version 1 as an additive field. Events are priced at the rate in effect at their own
timestamp, so a scan can span more than one rate entry. The top-level `pricing` object reports
which entries the cached scan actually used:

```json
{
  "pricing": {
    "verifiedFrom": "2026-01-05",
    "verifiedThrough": "2026-07-02",
    "eventsBeforeFirstEntry": 0,
    "estimatedModels": ["example-model"]
  }
}
```

- `verifiedFrom` / `verifiedThrough` — verification dates of the oldest and newest rate entry that
  priced this scan. Equal when a single entry priced everything.
- `eventsBeforeFirstEntry` — events older than every entry in the pricing table. Those are priced
  at the oldest known rate, so a non-zero value means the total is an estimate for that portion.
- `estimatedModels` — models without a price of their own, sorted by name. Those are priced at the
  nearest known rate (never at zero), so the total is an estimate for them. Omitted when there are none.

The object is omitted entirely when the cache predates dated pricing or the scan priced nothing.
Consumers on version 1 that do not know the field keep working unchanged.

## Errors

When cached input is unavailable, JSON mode still emits a versioned document:

```json
{
  "schemaVersion": 1,
  "error": {
    "code": "usage_cache_missing",
    "message": "No cached metrics found. Open MeterBar app to fetch data."
  }
}
```

Stable version 1 error codes are `usage_cache_missing` and `cost_cache_missing`.

## Refresh

```sh
meterbar refresh --json
meterbar refresh --timeout 30 --json
```

Refresh performs one bounded, non-overlapping pass through MeterBar's existing provider
coordinator. It uses the provider visibility and account configuration explicitly mirrored by the
app; if that configuration is unavailable, the command fails without modifying shared metrics.
Provider errors and reasons are redacted and never include credentials or response bodies.

Version 1 shape:

```json
{
  "schemaVersion": 1,
  "outcome": "partialFailure",
  "collectedAt": "2026-07-20T17:00:00Z",
  "durationSeconds": 1.25,
  "providers": [
    {
      "provider": "codex",
      "displayName": "Codex",
      "state": "refreshed",
      "servedFromCache": false,
      "lastUpdated": "2026-07-20T17:00:00Z"
    },
    {
      "provider": "xai",
      "displayName": "xAI",
      "state": "failed",
      "reason": "The provider returned an invalid response.",
      "servedFromCache": true,
      "lastUpdated": "2026-07-20T16:45:00Z"
    }
  ],
  "cache": {
    "providerCount": 2,
    "lastUpdated": "2026-07-20T17:00:00Z",
    "ageSeconds": 0,
    "isStale": false
  },
  "message": "1 provider(s) failed to refresh (xAI); 1 kept last-known-good metrics."
}
```

`providers[].state` is `refreshed`, `failed`, or `skipped`. `outcome` is `success`,
`partialFailure`, `refreshFailed`, `alreadyRunning`, `timedOut`, or `cancellation`.

Exit codes are stable for scripting: `0` success, `10` already running, `11` timeout,
`12` partial provider failure, `13` complete/configuration failure, and `130` cancellation.
Non-success JSON remains on standard output; optional human diagnostics use standard error.

A pass whose results cannot be written to the shared cache also reports `refreshFailed` (exit
`13`), even though the providers answered: the app, widgets and `meterbar usage` show the last
data that was written successfully. `providers` keeps each provider's own `state`, `cache`
describes what is on disk, and `message` says the write failed.

A rejected `--timeout` adds an `error` object with a stable `code`, plus the `flag` and `value`
that were rejected, and reports `refreshFailed` (exit `13`). It is a refresh document like any
other, so a script parses one shape whether the input or the provider was at fault:

```json
{
  "schemaVersion": 1,
  "outcome": "refreshFailed",
  "collectedAt": "2026-07-20T17:00:00Z",
  "durationSeconds": 0,
  "providers": [],
  "cache": { "providerCount": 2, "lastUpdated": "2026-07-20T16:45:00Z", "ageSeconds": 900, "isStale": false },
  "error": {
    "code": "invalid_timeout",
    "message": "Invalid --timeout value 'abc'. Expected 1...600 seconds.",
    "flag": "--timeout",
    "value": "abc"
  },
  "message": "Invalid --timeout value 'abc'. Expected 1...600 seconds."
}
```

The stable version 1 refresh error code is `invalid_timeout`; `--timeout` accepts `1`–`600`
seconds. Malformed input never exits `EX_USAGE` (`64`) and never puts non-JSON on standard output.

`SIGINT` and `SIGTERM` cancel the refresh cooperatively rather than killing the process: in-flight
provider work stops, the document is still written to standard output, and the command exits `130`
(`cancellation`). Once that document is out, an over-running refresh is given a bounded grace
period to release the cross-process refresh lock before the process exits, so a later `meterbar
refresh` is not answered `alreadyRunning` by an abandoned holder.

## Guard

```sh
meterbar guard --provider claude --limit session --min-remaining 25
meterbar guard --provider codex --limit weekly --json
meterbar guard --provider xai --config-dir ~/.grok-work --json
meterbar guard --config-dir ~/.claude-work --refresh --json
```

Guard answers one question — may this caller spend quota right now? — and encodes the answer in
its exit code. It reads the cached snapshot MeterBar maintains, so a shell hook costs a file read
rather than a provider round trip; `--refresh` opts into one bounded refresh through the same
coordinator `meterbar refresh` uses, then evaluates the resulting cache. Guard never waits for a
quota to reset and never consumes a reset credit — that is `meterbar wake`.

Severity comes from the shared quota band model the menu bar and `meterbar usage` already use, so
a band threshold change moves guard's behavior with it.

`--limit` accepts the version 1 window tokens `session`, `weekly`, and `code-review`. Additive
cadence selectors `daily`, `monthly`, `billing`, and `unknown` resolve a reported period by
`periodKind` — including a monthly allowance stored in the weekly slot, or an extra daily
period in `additionalLimits`. `--min-remaining` is a percentage of quota that must remain;
without it, only exhaustion blocks. `--config-dir` narrows the check to one configured Claude
Code, Codex, or xAI (Grok) account by its configuration directory (Claude/Codex config dir, or
Grok `GROK_HOME`). OpenRouter, Kimi Code, Z.ai, GitHub Copilot, Muse Code, Muse, Claude Platform, and Antigravity have no per-account directories and are rejected.
The JSON `window` field stays `session`, `weekly`, or `codeReview`. Additive `periodKind` names
the reported cadence. Human `message` text uses that cadence ("monthly", never "weekly" for a
monthly xAI allowance).

Version 1 shape:

```json
{
  "schemaVersion": 1,
  "outcome": "belowThreshold",
  "exitCode": 10,
  "checkedAt": "2026-07-20T17:00:00Z",
  "provider": "claude",
  "displayName": "Claude Code",
  "window": "session",
  "account": {
    "scope": "provider",
    "name": "All accounts"
  },
  "used": 82,
  "total": 100,
  "percentUsed": 82,
  "percentLeft": 18,
  "quotaBand": "tight",
  "estimated": false,
  "resetAt": "2026-07-20T18:00:00Z",
  "minRemainingPercent": 25,
  "snapshot": {
    "lastUpdated": "2026-07-20T16:59:00Z",
    "ageSeconds": 60,
    "isStale": false
  },
  "message": "Claude Code session quota below threshold: 18% left (minimum 25%). Resets in 1h."
}
```

`outcome` is `available`, `belowThreshold`, `exhausted`, `dataUnavailable`, or `usageError`.
`quotaBand` uses the same tokens as `meterbar usage --json`. `account.scope` is `provider` for the
provider-wide roll-up or `account` when `--config-dir` selected one account.

Every field beyond `schemaVersion`, `outcome`, `exitCode`, `checkedAt`, and `message` is optional:
a usage error never reaches a provider, and an unavailable snapshot has no numbers to report.
Omission means "not known" — guard never emits a zero that could read as available.

Non-success outcomes add an `error` object with a stable `code`, plus `flag` and `value` when a
caller-supplied input was at fault:

```json
{
  "schemaVersion": 1,
  "outcome": "usageError",
  "exitCode": 13,
  "checkedAt": "2026-07-20T17:00:00Z",
  "message": "Unknown quota window 'hourly' for --limit. Expected one of: session, weekly, code-review, daily, monthly, billing, unknown.",
  "error": {
    "code": "invalid_window",
    "message": "Unknown quota window 'hourly' for --limit. Expected one of: session, weekly, code-review, daily, monthly, billing, unknown.",
    "flag": "--limit",
    "value": "hourly"
  }
}
```

Stable version 1 guard error codes are `snapshot_missing`, `snapshot_stale`, `window_unavailable`,
`account_lookup_unavailable`, `invalid_provider`, `invalid_window`, `invalid_threshold`,
`invalid_refresh_timeout`, `unsupported_config_dir`, and `unknown_account`.

Exit codes are stable for scripting:

| Code | Outcome | Meaning |
| --- | --- | --- |
| `0` | `available` | The evaluated window is at or above `--min-remaining` and not exhausted. |
| `10` | `belowThreshold` | Quota remains, but less than `--min-remaining`. Distinct from exhausted so a caller can throttle before it is blocked. |
| `11` | `exhausted` | The window is spent. `resetAt` and the message carry the reset time. |
| `12` | `dataUnavailable` | No usable snapshot, a snapshot older than the freshness bound without `--refresh`, or a window the provider did not report. Never reported as available. |
| `13` | `usageError` | An invalid `--provider`, `--limit`, `--min-remaining`, `--refresh-timeout`, or `--config-dir`. The message names the offending input. |

The freshness bound is two hours, shared with the provider parse-health model. A snapshot older
than that is `dataUnavailable` rather than a stale pass. Non-success JSON stays on standard output;
the human-readable reason uses standard error.

`SIGINT` and `SIGTERM` end a `--refresh` window early instead of killing the process. Guard then
evaluates the cached snapshot exactly as it would after a refresh that simply failed, and exits
with one of the codes above — guard has no cancellation code, because an interrupted guard still
has an answer. Without `--refresh` there is no window to interrupt.

## Route

```sh
meterbar route --task implementation
meterbar route --task implementation --json
meterbar route --task review --refresh
meterbar route --task release-notes --refresh --refresh-timeout 30 --json
```

Route answers one question — where should this kind of work go? — with a provider, an account,
and a model tier, an ordered fallback chain, and the reason for every choice. It is **recommendation
only**: it reads the usage snapshots, provider health, account configuration, and routing policy
MeterBar already keeps, and prints a decision. It never starts a process, switches a credential,
changes an account, or reads a prompt. The task is named explicitly by the caller; MeterBar does not
inspect or classify free-form text. `--refresh` opts into one bounded refresh through the same
coordinator `meterbar refresh` and `meterbar guard --refresh` use, then decides from the resulting
cache.

The same pure engine (`WorkloadRouter`) produces the decision for the app and the CLI, so identical
snapshots and policy give byte-identical JSON.

### Tasks and policies

`--task` accepts the seven built-in tasks — `planning`, `implementation`, `debugging`, `review`,
`research`, `quick-edit`, and `custom` — or the id of a task the user defined. Matching is
case-insensitive and treats `_` and spaces as `-`. Each task has a policy; the shipped defaults are:

| Task | Model tier | Minimum quota left | Maximum pace deficit | Estimated quota | Cost preference |
| --- | --- | --- | --- | --- | --- |
| `planning` | `premium` | 30% | 15 points | no | `balanced` |
| `implementation` | `standard` | 20% | 25 points | no | `balanced` |
| `debugging` | `standard` | 15% | 25 points | no | `balanced` |
| `review` | `premium` | 20% | 20 points | no | `balanced` |
| `research` | `standard` | 15% | 30 points | yes | `balanced` |
| `quick-edit` | `economy` | 5% | none | yes | `cost` |
| `custom` | `standard` | 10% | none | no | `balanced` |

No built-in policy prefers a provider: out of the box a route is decided by quota headroom, pace,
and health, so a single-provider setup needs no configuration. A policy may also set an ordered
provider preference (optionally restricted to those providers), preferred or pinned accounts, a
per-provider model alias, the fallback order (`score` or `policyPreference`), and the fallback
count (0–4). Model tiers are `economy`, `standard`, and `premium`; MeterBar ships no concrete model
ids.

Policies persist in `routing-policies.json` beside the shared usage cache, written by the app and
read by the CLI. The file is `{ "schemaVersion": 1, "policies": [...] }` and holds only what the
user changed or added, so improved defaults reach everyone who never customised a task. A file
from a newer MeterBar is never interpreted or overwritten; an unreadable file is ignored. In both
cases route falls back to the defaults and adds a `policy_unsupported_version` or
`policy_unreadable` entry to `reasons`. A missing file is normal; an existing file that cannot be
read also produces `policy_unreadable` and is preserved. App saves report storage, encoding and
write failures instead of claiming success, and refuse to overwrite a future schema. If an app
migration cannot be persisted, the decoded upgraded catalog remains usable for that session with
`policy_migration_failed`; the original policy file remains unchanged. The CLI never writes migrations.
An explicit JSON `null` for `maximumDeficitPercent` means no pace cap. An absent field or a
malformed non-null value uses that task's default; valid integers retain the documented clamping.

### How a candidate is judged

Routing covers every tracked provider: Claude Code, Codex, xAI, OpenRouter, Kimi Code, Z.ai,
GitHub Copilot, Muse Code, Muse, Claude Platform and Antigravity. Kimi, Z.ai, Copilot, Muse Code,
Muse, Claude Platform and Antigravity have no account list, so each is one provider-wide candidate with no
`account` field, and it routes under every account scope. Those providers are opt-in: a provider
that is hidden, never switched on, or whose configuration cannot be read is rejected as
`provider_disabled`, and Muse Code, Muse and Antigravity also need MeterBar's recorded opt-in.

Only a depleting session or weekly window counts as headroom. A snapshot that reports a balance
with no such window (for example a prepaid credit balance with no readable grant), or only a
tool-quota or secondary-pool window, is rejected as `no_quota_window`. Providers whose quota is
a currency value (OpenRouter, GitHub Copilot, Claude Platform) are classed as metered and carry
`metered_usage`; they are not described as included subscription quota.

`provider_unsupported` is kept as a reserved rejection for any future provider added without
routing support. No current provider returns it.

A candidate is one provider, or one account of a multi-account provider. When per-account
snapshots exist a provider is routed per account and its provider-wide roll-up is not counted a
second time. xAI routes per Grok profile; the default profile's card also carries the Cursor source. Providers hidden in MeterBar are not candidates.
Current account configuration is authoritative: a cached account UUID absent from that configuration
is retained as a disabled/rejected candidate, never a recommendation or fallback. An explicitly
empty account list disables that provider's provider-wide fallback. With legacy caches and no
configuration, cached accounts remain eligible; with no account snapshots, a configured provider
with an enabled account may use its provider-wide cache.
Kimi, Z.ai, Copilot, Muse Code, Muse, Claude Platform and Antigravity are always provider-wide with no account identity; stray account-cache
entries are ignored. They remain disabled when the authoritative visibility projection is missing
or unreadable, even when a fresh provider-wide snapshot is cached. Hidden providers remain omitted.

Hard filters run first, in this order; the first one a candidate fails is its rejection code:

| Code | Rejected because |
| --- | --- |
| `provider_disabled` | The provider/account is turned off, or a new default-off provider has no readable visibility configuration. |
| `provider_unsupported` | Reserved: the provider has no workload-routing support. No current provider returns it; the check precedes policy, snapshot, quota and cost evaluation. |
| `provider_not_permitted` | The policy limits routing to preferred providers and this is not one. |
| `account_not_permitted` | The policy pins accounts for this provider and this is not one. |
| `snapshot_missing` | No usage has been cached. |
| `snapshot_stale` | The snapshot is older than two hours (the bound `guard` and provider health share). |
| `no_quota_window` | No usable session or weekly window, any present provider-blocking window is malformed (nonpositive/nonfinite total or negative/nonfinite usage), or a present window is a balance rather than a depleting quota (remainder or unlimited reading). An absent optional window is allowed; a model-scoped, code-review, tool-only or secondary-pool window never decides a route. |
| `estimate_not_allowed` | The quota total is MeterBar's estimate and the policy requires a reported one. |
| `quota_exhausted` | The tighter window is spent. Paid overage ("extra usage") is not treated as headroom. |
| `below_minimum_headroom` | Less quota remains than the policy's minimum. |
| `deficit_exceeds_limit` | Burning further ahead of sustainable pace than the policy allows. Unknown pace never rejects. |
| `provider_unhealthy` | Refreshes have been failing for the provider, so its numbers cannot be trusted. |

Eligible candidates are scored in points: the percent of quota left in the tighter window, plus a
bounded pace adjustment (±12, reserve raises and deficit lowers), plus 4 for a window resetting
within 30 minutes, plus the policy's provider preference (+25, +15, +8, +3 by position) and
preferred-account bonus (+10), minus a penalty for metered spend (OpenRouter credits; 0, 15, or 40
by cost preference, scaled 0.5×, 1×, 1.5× by tier) and 8 for a provider with recent refresh
failures. Cost therefore trades against headroom: an included subscription quota beats a metered
one that has more room only as far as the policy's cost preference says.

**Tie-breaker.** Equal scores fall through, in order, to more quota remaining; earlier position in
the policy's provider preference; provider order (`claude`, `codex`, `xai`, `openrouter`); the account's display order; the account id. The last step is total, so the result never
depends on the order candidates were read. When a tie decided the recommendation, `reasons` says
which step did.

The fallback chain is the remaining eligible candidates, ordered by score or by policy preference
and capped by the policy.

### Output

Version 1 shape for a recommendation:

```json
{
  "schemaVersion": 1,
  "outcome": "recommended",
  "exitCode": 0,
  "checkedAt": "2026-09-29T17:00:00Z",
  "task": { "id": "implementation", "name": "Implementation", "builtIn": true },
  "policy": { "customized": false },
  "recommendation": {
    "rank": 1,
    "provider": "codex",
    "providerName": "Codex",
    "account": { "id": "00000000-0000-0000-0000-000000000012", "label": "Work" },
    "model": { "tier": "standard" },
    "score": 78,
    "quota": {
      "window": "weekly",
      "periodKind": "weekly",
      "percentLeft": 74,
      "quotaBand": "healthy",
      "estimated": false,
      "resetAt": "2026-10-03T00:00:00Z",
      "pace": { "stage": "reserve", "deltaPercent": -9.5 }
    },
    "freshness": {
      "lastUpdated": "2026-09-29T16:58:00Z",
      "ageSeconds": 120,
      "isStale": false
    },
    "reasons": [
      { "code": "quota_headroom", "message": "74% weekly quota remains" },
      { "code": "ahead_of_pace", "message": "Codex (Work) has 10% in reserve" },
      { "code": "included_quota", "message": "Uses included subscription quota" }
    ]
  },
  "fallbacks": [
    { "rank": 2, "provider": "claude", "providerName": "Claude Code", "…": "same shape as recommendation" }
  ],
  "rejected": [
    {
      "provider": "xai",
      "providerName": "xAI",
      "code": "quota_exhausted",
      "message": "xAI: weekly quota is spent, resets in 3d 4h",
      "freshness": { "lastUpdated": "2026-09-29T16:58:00Z", "ageSeconds": 120, "isStale": false }
    }
  ],
  "reasons": [],
  "message": "Use Codex · Work · standard model"
}
```

`recommendation` is present only when `outcome` is `recommended`. `fallbacks`, `rejected`, and
`reasons` are always arrays on a decision; a usage error omits every decision field. `account` is
omitted for a provider-wide snapshot. `model.alias` is present only when the policy maps the
provider to an alias. `quota.pace`, `quota.resetAt`, and `quota.periodKind` are omitted when not
known. `quota.window` is `session` or `weekly`, the provider-blocking slots, exactly as in `guard`.
`account.label` is the user's account name; a name that looks like an email address or a path is
replaced with `Account <first 8 characters of the id>`.

Route reason codes (`recommendation.reasons[].code`): `quota_headroom`, `preferred_provider`,
`preferred_account`, `ahead_of_pace`, `behind_pace`, `reset_soon`, `included_quota`,
`metered_usage`, `estimated_quota`, `health_degraded`. Decision-level `reasons[].code`:
`only_eligible_candidate`, `tie_break_applied`, `no_candidates`, `policy_unreadable`,
`policy_unsupported_version`, `policy_migration_failed`. New codes may be added within version 1; consumers should tolerate
codes they do not know and branch on `outcome` and `exitCode`.

`outcome` is `recommended`, `noEligibleCandidate`, `dataUnavailable`, or `usageError`. Exit codes are
stable for scripting and mirror `guard`:

| Code | Outcome | Meaning |
| --- | --- | --- |
| `0` | `recommended` | A route was chosen. |
| `11` | `noEligibleCandidate` | No route was chosen, and at least one candidate was rejected by capability, enablement, policy or quota. `rejected` lists why. |
| `12` | `dataUnavailable` | Every rejection concerns unavailable/untrustworthy quota data, or there are no candidates. Re-run with `--refresh` or open MeterBar. |
| `13` | `usageError` | An invalid `--task` or `--refresh-timeout`. |

Restriction-only candidates (disabled, policy, exhausted) return `11`. A mixture of those and
missing or stale snapshots also returns `11`, preserving the same rejection aggregation.
An eligible provider still returns `0` regardless of rejected alternatives.

A usage error carries the same `error` object as `guard`, with a stable `code` — `missing_task`,
`invalid_task`, `unknown_task`, or `invalid_refresh_timeout` — plus `flag` and `value`.
Ordinary invalid values are echoed; values shaped like paths/emails or containing unsafe control
characters use `[redacted]` in both `value` and every message instead:


```json
{
  "schemaVersion": 1,
  "outcome": "usageError",
  "exitCode": 13,
  "checkedAt": "2026-09-29T17:00:00Z",
  "message": "Unknown task 'triage' for --task. Expected one of: planning, implementation, debugging, review, research, quick-edit, custom.",
  "error": {
    "code": "unknown_task",
    "message": "Unknown task 'triage' for --task. Expected one of: planning, implementation, debugging, review, research, quick-edit, custom.",
    "flag": "--task",
    "value": "triage"
  }
}
```

The document contains no token, cookie, API key, email address, webhook URL, raw provider response,
absolute path, or prompt content. It carries task metadata and quota state only. As with `guard`,
non-success JSON stays on standard output and the human-readable explanation uses standard error.
`SIGINT` and `SIGTERM` end a `--refresh` window early, and route then decides from the cache.

## Doctor

```sh
meterbar doctor --json
```

Doctor emits a JSON array of redacted readiness reports. Unlike the usage and cost integration
documents, it is a diagnostic DTO rather than a versioned cache schema:

```json
[
  {
    "provider": "Codex CLI",
    "accountId": "00000000-0000-0000-0000-000000000002",
    "accountName": "Default CLI Profile",
    "overall": "warn",
    "healthy": false,
    "checks": [
      {
        "id": "auth",
        "title": "Signed in",
        "level": "warn",
        "detail": "Sign-in not verified yet.",
        "recovery": "Run `codex login`."
      }
    ]
  }
]
```

`overall` and `checks[].level` are `pass`, `warn`, or `fail`. `healthy` is true only when
`overall` is `pass`. Multi-account providers (Claude, Codex, xAI) emit one object per enabled
profile, plus a provider-wide aggregate when more than one profile is enabled. `accountId` is
MeterBar's local profile id and `accountName` is the user-facing display name; both are omitted
for provider-wide reports (OpenRouter, Kimi Code, Z.ai, GitHub Copilot, Muse Code, Muse, Claude Platform, Antigravity, and the aggregate). Filesystem paths, credentials,
tokens, passwords, authorization headers, and raw response bodies are never emitted. Diagnostic
messages may use standard error, but standard output remains one JSON document.

## Serve

```sh
meterbar serve
meterbar serve --port 8787 --max-requests-per-second 10
meterbar serve --token "$(openssl rand -hex 32)"
meterbar serve --allow-remote
```

`meterbar serve` runs a small, opt-in HTTP endpoint that serves the exact same schema-versioned
`UsageCLIJSONResponse` and `CostCLIJSONResponse` documents `meterbar usage --json` and
`meterbar cost --json` print — there is no second serialization to drift from the CLI. It reads
MeterBar's existing cached app-group snapshot; it never triggers a provider refresh, never spends a
reset credit, and never accepts a write, mutation, or configuration change. There is no endpoint
that changes state.

**Bind address.** The server binds to loopback (`127.0.0.1`) only by default, so it is not reachable
from other devices. Reaching any other interface requires the explicit `--allow-remote` flag, which
also prints a warning to standard error before the server starts:

```text
⚠ meterbar serve is bound to all network interfaces (--allow-remote). Usage and cost data will be
reachable from other devices on this network; anyone with the printed bearer token can read it.
```

**Authentication.** Every request must carry `Authorization: Bearer <token>`. If `--token` is not
supplied, a random 256-bit token is generated and printed once, at startup, to standard output; it
is never logged again and never appears in any response body, including error bodies. Token
comparison is constant-time. A blank `--token` is rejected before the socket binds, so the server
can never come up with an auth check that accepts every caller. A missing or incorrect token always
returns `401` with a generic `unauthorized` error body — before routing even inspects the path or
method, so an unauthenticated caller cannot use status codes to enumerate endpoints.

**Connection limits.** A request must deliver its complete header block within 5 seconds of
connecting, measured against the connection as a whole rather than per socket read, so a client that
trickles bytes cannot hold a handler open indefinitely. Request heads over 8 KiB are rejected.

**Endpoints** (`GET` only; any other method on a known path returns `405`):

| Method & path | Query parameters | Behavior |
| --- | --- | --- |
| `GET /usage` | `provider` (optional, same matching as `meterbar usage --provider`); `account` (optional, same matching as `meterbar usage --account`: exact account id or name) | Returns `UsageCLIJSONResponse` |
| `GET /cost` | `days` (optional, same matching as `meterbar cost --days`; non-positive or non-numeric values are ignored) | Returns `CostCLIJSONResponse` |

An unknown path returns `404` with the same generic error envelope. If the underlying cache is
empty (no metrics yet, or no cost scan yet), the endpoint returns `200` with the same
`usage_cache_missing` / `cost_cache_missing` error document `meterbar usage --json` /
`meterbar cost --json` already return in that situation — same codes, same messages.

**Headers.** Every response — data and error alike — sets `Cache-Control: no-store` and
`Content-Type: application/json; charset=utf-8`. Responses are never cached by clients or
intermediaries.

**Rate limiting.** Requests are bounded to `--max-requests-per-second` (default 5) **per client
address**; requests beyond that return `429` with the standard error envelope (`too_many_requests`).
The budget is charged before a request is parsed or authenticated, so keying it by source is what
keeps an unauthenticated burst — the risk `--allow-remote` introduces — from consuming the token
holder's allowance. A local client still sees exactly the documented default: every loopback caller
shares the `127.0.0.1` bucket. A malformed HTTP request returns `400` (`bad_request`).

**Lifecycle.** `meterbar serve` runs until it receives `SIGINT` or `SIGTERM` (for example, Ctrl-C),
at which point it stops accepting new connections, closes its listening socket, and exits cleanly.

Errors reuse the same `CLIJSONErrorResponse` envelope as the rest of the CLI:

```json
{
  "schemaVersion": 1,
  "error": {
    "code": "unauthorized",
    "message": "Missing or invalid bearer token."
  }
}
```

Stable version 1 serve error codes are `unauthorized` (401), `not_found` (404),
`method_not_allowed` (405), `too_many_requests` (429), `bad_request` (400), and the
pre-existing `usage_cache_missing` / `cost_cache_missing` (200).

## Quota event webhooks

The app's explicitly enabled webhook integration uses a separate public
version 1 event document. It is included here so every public MeterBar JSON
contract has one compatibility index, even though this body is sent by the app
rather than printed by the CLI:

```json
{
  "schema_version": 1,
  "provider": "Codex CLI",
  "account": {
    "id": "AB45485C-7C78-4E71-A238-A2EED2C97DC5",
    "name": "Work"
  },
  "event": "exhausted",
  "window": "weekly",
  "period_kind": "monthly",
  "percentage": 100,
  "band": "exhausted",
  "timestamp": "2027-01-15T08:00:00Z"
}
```

Version 1 fields will not be removed, renamed, or change type; additive fields
may appear. The complete field definitions, transition semantics, local-command
environment, privacy guarantees, and webhook URL boundary are documented in
[Quota event webhook contract](quota-event-webhooks.md).
