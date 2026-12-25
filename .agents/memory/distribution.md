---
last_verified: 2026-12-21
status: active
---

# Distribution

## How users install

- **Homebrew (recommended):** `brew tap VincentShipsIt/tap && brew install --cask VincentShipsIt/tap/meterbar`
- **Direct download:** GitHub Releases / meterbar.dev. After **v1.6.1**, Developer ID signed and notarized. **v1.7.1+** includes Sparkle 2 and an EdDSA-signed `appcast.xml`.
- **Not the Mac App Store.** The app is deliberately unsandboxed so it can read other tools’ credential and log files. MAS would be a different architecture. Do not advertise “App Store Coming Soon”.

Automatic Sparkle checks stay off until the user opts in. **Check Now** is always a one-shot. Maintainer notes: `docs/sparkle-updates.md`.

## CI

- `ci.yml` — pull requests to `master` only, quick checks (owner decision, 2026-12-25): SwiftLint `--strict` and the script checks on `ubuntu-latest`, then one Debug compile of the app and widget on `macos-26-intel`. It does not run the test suite, so a failing test or a test that no longer compiles shows up in the Nightly, not on the PR; run the affected tests locally before pushing.
- `_build-signed.yml` — the full gate, called by the Nightly every day and by every release before it publishes: test suite, coverage floor, distant-zone tests, bundle identities, then the universal signed build. No `|| echo` swallow. The toolchain version is single-sourced in `.github/actions/select-xcode/action.yml`; every macOS job pulls it in with `uses: ./.github/actions/select-xcode`, and the workflow contract fails PR CI if a workflow pins Xcode itself or a Swift-building job skips the action.
- **Required checks:** `build`, `SwiftLint` and `Secret Scan`. `build` is `needs: [lint, scripts]` with `if: ${{ always() }}`, so a failed or cancelled prerequisite fails `build` rather than skipping it (a skipped required check counts as passing). `scripts/verify-release-workflow-contract.sh` fails PR CI if `ci.yml` loses that `if`, renames `build`, makes a gate job conditional, or adds `paths`, `paths-ignore`, `branches-ignore` or `continue-on-error`.
- `secret-scan.yml` — gitleaks, pinned + checksum-verified, full history.
- `release.yml` — tag `vMAJOR.MINOR.PATCH`. Preflights Developer ID, notarization, Sparkle EdDSA. Builds universal artifacts, checks tag/app/CLI version agreement, signs/notarizes/staples, publishes the appcast, then calls `update-homebrew.yml`.

### Hosted macOS runner capacity

- **Affected requirement:** every Swift job needs a GitHub-hosted macOS runner. `build` in `ci.yml` uses Intel (`macos-26-intel`), a separate pool from the arm64 one that starved #741; both jobs of `_build-signed.yml` (Nightly and Release) stay on `macos-26` (arm64), so a chip-specific failure surfaces in the Nightly or the release build, not on the PR. The separate daily E2E workflow was removed on 2026-12-25 because the Nightly runs the same test suite and coverage gate. Everything else runs on `ubuntu-latest`.
- **Signature (#707, run 48812343222, 2026-12-11; earlier nightly #688):** a job ends `cancelled` with no steps and no runner name, about 15 minutes after it started queuing. Its annotations read "The job was not acquired by Runner of type hosted even after multiple attempts" plus "Due to capacity constraints, jobs targeting macOS arm64 runners may experience longer queue times". That run lost `Tests + coverage gate` on attempt 1 and `build` on attempts 2 and 3. A job with executed steps, or a failed step, is not a capacity failure; debug it as a source or workflow defect.
- **Not capacity:** a `cancelled` run whose PR has a newer run was superseded by a push (`concurrency` cancels in-flight PR runs). Only the latest head's run counts.
- **A capacity failure is never a pass.** The run stays failed and the required check stays non-passing. Do not merge on it, admin-override, loosen the required checks, or substitute local test output for the CI result.
- **Bounded recovery:**
  1. `rerun-starved-jobs.yml` applies this policy to `CI`, `Nightly` and `Release`. It checks the signature above, waits 15 minutes and re-runs the failed jobs, at most twice per run. It skips a run when another job really failed, or when a newer run replaced it. `scripts/test-rerun-starved-jobs.py` holds the cases.
  2. Do not re-run by hand on top of it; the budget is two re-runs per workflow run in total. Jobs that already succeeded are kept, but dependents are re-run too, so `build` can hit the same capacity wall again.
  3. Still blocked after the third attempt: stop re-running that head. A scheduled check opens its `ci-failure` issue on the first starved attempt, says that no test failed, and closes it when a retry passes. For a PR, comment with the three job URLs and the blocked job name, and link or open a `ci-failure` issue. The repository owner decides between waiting for capacity or changing runner policy (a larger hosted runner, or a self-hosted one). Do not change `runs-on` unilaterally. Do not re-run that head again, even once capacity returns, unless the owner explicitly approves the exception in writing.
  4. When capacity returns, push a successor commit; that is a new run with a fresh budget of two re-runs.
  5. Done means, for the current head, a successful `CI` run (`build`, `SwiftLint` and `Script checks` all green together) and a separate successful `Secret Scan` run. `Secret Scan` lives in `secret-scan.yml`, so it is not part of the `CI` run.

## Local vs CI

Run `xcodebuild` builds and tests on the configured execution host with full Xcode. Command Line Tools alone cannot run XCTest. Record the actual local toolchain; the pinned CI toolchain remains the distribution gate. Universal checks verify each required architecture separately for compatibility across tool versions.

## CloudKit release gate

The opt-in multi-Mac aggregation feature is not release-ready from a source build alone. Before shipping it, the release owner must provision the `iCloud.dev.meterbar.app` container for the distribution team, associate that container with both the `dev.meterbar.app` and `dev.meterbar.app.debug` application identifiers, deploy the `MeterBarDeviceV1` and `MeterBarDailyUsageV1` record schema (including every field in `ICloudUsageRecordSchema`) to CloudKit production, and regenerate/verify both provisioning profiles with the CloudKit/iCloud entitlements. Store the Developer ID distribution profile as the release-environment secret `DEVELOPER_ID_PROVISIONING_PROFILE_BASE64`; the signed-release workflow validates its bundle ID, team, expiration, distribution scope, and CloudKit grants before embedding it at `Contents/embedded.provisionprofile`. Unsigned local and CI builds prove compilation only; they do not prove production-container access.
