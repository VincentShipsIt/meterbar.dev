---
last_verified: 2026-12-19
status: active
---

# Conventions

## Agent docs

- Source of truth: `.agents/memory/MEMORY.md`, then the topic file for the task.
- Root markdown is only `AGENTS.md`, `CLAUDE.md`, `CODEX.md`, `README.md`. Everything else goes under `.agents/` or `docs/`.
- Durable decisions go in [decisions.md](decisions.md). Delivery state goes on the GitHub issue or PR.
- Session logs: `.agents/sessions/YYYY-MM-DD.md`, lowercase, gitignored. Never commit. Never `git add -f`.
- Skills live in repo-root `skills/<name>/SKILL.md`. `.claude/skills` and `.agents/skills` are symlinks to it; never put a real skill under either.
- Do not recreate `.agents/SYSTEM/` or `.agents/docs/`.

## Swift

Tooling is `.swiftlint.yml` + `.swiftformat`.

- Follow 3+ nearby implementations before adding a pattern.
- No `print(...)` in app/widget — `AppLog`. SwiftLint `no_print_statements`.
- No force-unwraps. Prefer `guard let` or a documented sentinel (`ClaudeCodeAccount.defaultID`).
- Never log secrets or raw API bodies. `privacy: .public` only on proven-safe values.
- 4-space indent, 120-col warning, 200-col error.
- Swift 5 language mode. Do not introduce Swift 6 strict-concurrency-only constructs without migrating the singletons.
- Types PascalCase; file named after the primary type.
- Services: `static let shared`. UI: `ObservableObject` + `@Published`, mutations on the main actor.
- External JSON: explicit `CodingKeys` for snake_case; tolerate missing fields with optionals.

## Data contract

Canonical types live in `Packages/MeterBarShared`. Changing `UsageMetrics` / `UsageLimit` / `ServiceType` serialization requires updating `CachedMetricsContractTests`. Do not change the shared-cache date strategy.

CLI human output may stay English. `--json` keys, enum tokens, and exit codes are never localized. See `docs/localization.md`.

## Errors

- Map provider failures to `ServiceError`. `UsageDataManager` commits `refreshFailures` under `ProviderAccount` keys on the main actor; a pending refresh retains the previous failure until its result arrives.
- Keep cached metrics on fetch failure. Do not blank the UI.
- Unparseable tokens are not treated as expired — [decisions.md](decisions.md).

## Tests

- `MeterBarTests/` via `xcodebuild test` (full Xcode; CLT has no XCTest).
- TDD for new features. Parsers/decoders ship with fixtures.
- Network tests `XCTSkip` without credentials (`APIIntegrationTests`).
- Pure logic must be testable offline.

## Enforced invariants

For quota, cache, cost, routing, native UI, or CLI changes, use [verify-meterbar](../../skills/verify-meterbar/SKILL.md). The checks, rather than a second provider registry, define the required evidence.

| Risk | Interface | Enforcement |
|---|---|---|
| A malformed quota becomes a measured zero | `QuotaReading` / validated `QuotaWindow` | `QuotaReadingTests`; invalid blocking entries cannot reach legacy cache readers |
| One account reads another account's quota or error | `ProviderAccount` / `UsageCache`; display summaries are projections | `UsageCacheTests`, `UsageDataManagerClaudeAccountTests`, `UsageDataManagerMultiAccountTests` |
| Token/cost addition traps or poisons JSON | `TokenCount` / `SafeAccumulate` | `NumericSafetyTests`, `CostAccumulationSafetyTests`, `check-agent-invariants.sh` |
| A provider is added without a drift witness | Exhaustive `ServiceType` switch over readable/mutated controls | `ProviderPayloadDriftTests`; required test job |
| A provider or capability ships undocumented | README provider feature matrix against `ServiceType` declarations | `ProviderFeatureMatrixTests`; every "No" needs a reason |
| A parser reads an implicit clock | Inject `now` and calendar | `check-agent-invariants.sh` checks parser files; fixture tests use fixed dates |
| Localized fallback copy has no target entry | Literal `String(localized:)` key in its target catalog | `check-agent-invariants.sh`; shared formatting keys need both catalogs |

## Git

```text
type(scope): description
```

Types: `feat`, `fix`, `docs`, `style`, `refactor`, `test`, `chore`.  
Branches: use the active agent’s configured prefix.
No `Co-Authored-By` trailer.
