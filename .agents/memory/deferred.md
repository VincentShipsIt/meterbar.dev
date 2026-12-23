---
last_verified: 2026-12-23
status: active
---

# Deferred work

Only items that are still open. Shipped audit findings belong on GitHub, not here.

Delivery state lives in the [GitHub issue queue](https://github.com/VincentShipsIt/meterbar.dev/issues), not a second checklist here. Integration boundaries are in [providers.md](providers.md).

## Structural debt (no issue required to remember)

- **R8** — files still over 1k lines: `ClaudeCodeLocalService.swift`, `ProviderSnapshot.swift`, `TokenCost.swift`, `AccountCredentialSwitcher.swift`, `UsageReport.swift`. Split only when a feature has to touch them.
- **R5** — prices still need a person: the weekly `model-pricing-check.yml` proposes changes from LiteLLM in a PR, and someone confirms them against the provider's page. Models LiteLLM does not list are never compared.
- No crash-reporting service. Intentional until someone asks; MetricKit diagnostics stay on the Mac (see `decisions.md`).
