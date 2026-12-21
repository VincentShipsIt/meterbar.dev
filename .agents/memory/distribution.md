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

- `ci.yml` — push/PR to `master`, `macos-26` + the pinned Xcode. Tests/coverage and SwiftLint `--strict` are hard gates, then universal app/widget/CLI builds. No `|| echo` swallow. The toolchain version is single-sourced in `.github/actions/select-xcode/action.yml`; every macOS job pulls it in with `uses: ./.github/actions/select-xcode`, and the workflow contract fails PR CI if a workflow pins Xcode itself or a Swift-building job skips the action.
- **Required checks:** branch protection requires `build`, `Tests + coverage gate`, `SwiftLint` and `Secret Scan`. `build` is `needs: [test, lint]` with `if: ${{ always() }}`, so a failed or cancelled prerequisite fails `build` rather than skipping it (a skipped required check counts as passing). `scripts/verify-release-workflow-contract.sh` fails PR CI if `ci.yml` loses that `if`, renames `build`, makes `test`/`lint` conditional, or adds `paths`, `paths-ignore`, `branches-ignore` or `continue-on-error`.
- `secret-scan.yml` — gitleaks, pinned + checksum-verified, full history.
- `release.yml` — tag `vMAJOR.MINOR.PATCH`. Preflights Developer ID, notarization, Sparkle EdDSA. Builds universal artifacts, checks tag/app/CLI version agreement, signs/notarizes/staples, publishes the appcast, then calls `update-homebrew.yml`.

### Hosted macOS runner capacity

- **Affected requirement:** every Swift job needs a GitHub-hosted `macos-26` (arm64) runner: `build`, `Tests + coverage gate` and `SwiftLint` in `ci.yml`, plus `e2e.yml` and both jobs of `_build-signed.yml`. Only `Secret Scan` (and the release/housekeeping workflows) run on `ubuntu-latest`. `build` starts last, after `test` and `lint` finish, so it queues for a runner a second time.
- **Signature (#707, run 48812343222, 2026-12-11; earlier nightly #688):** a job ends `cancelled` with no steps and no runner name, about 15 minutes after it started queuing. Its annotations read "The job was not acquired by Runner of type hosted even after multiple attempts" plus "Due to capacity constraints, jobs targeting macOS arm64 runners may experience longer queue times". That run lost `Tests + coverage gate` on attempt 1 and `build` on attempts 2 and 3. A job with executed steps, or a failed step, is not a capacity failure; debug it as a source or workflow defect.
- **Not capacity:** a `cancelled` run whose PR has a newer run was superseded by a push (`concurrency` cancels in-flight PR runs). Only the latest head's run counts.
- **A capacity failure is never a pass.** The run stays failed and the required check stays non-passing. Do not merge on it, admin-override, loosen the required checks, or substitute local `swift test` output for the CI result.
- **Bounded recovery:**
  1. Confirm the signature above in the job annotations and check githubstatus.com for a hosted-runner incident.
  2. Re-run only the failed jobs: `gh run rerun <run-id> --failed`. At most two re-runs per head SHA, at least 15 minutes apart. Completed `test` and `lint` results are kept, so a re-run only has to acquire the missing runner.
  3. Still blocked after the third attempt: stop re-running. Comment on the PR with the three job URLs and the blocked job name, and link or open a `ci-failure` issue (#707 is the tracker). Escalation point: the repository owner decides between waiting for capacity or changing runner policy (a larger hosted runner, or a self-hosted one). Do not change `runs-on` unilaterally.
  4. When capacity returns, push a successor commit or re-run on the same head. Done means one run on the current head shows `build`, `Tests + coverage gate`, `SwiftLint` and `Secret Scan` all green together.

## Local vs CI

Run `swift test` / `xcodebuild` on the configured execution host with full Xcode. Command Line Tools alone cannot run XCTest. Record the actual local toolchain; the pinned CI toolchain remains the distribution gate. Universal checks verify each required architecture separately for compatibility across tool versions.

## CloudKit release gate

The opt-in multi-Mac aggregation feature is not release-ready from a source build alone. Before shipping it, the release owner must provision the `iCloud.dev.meterbar.app` container for the distribution team, associate that container with both the `dev.meterbar.app` and `dev.meterbar.app.debug` application identifiers, deploy the `MeterBarDeviceV1` and `MeterBarDailyUsageV1` record schema (including every field in `ICloudUsageRecordSchema`) to CloudKit production, and regenerate/verify both provisioning profiles with the CloudKit/iCloud entitlements. Store the Developer ID distribution profile as the release-environment secret `DEVELOPER_ID_PROVISIONING_PROFILE_BASE64`; the signed-release workflow validates its bundle ID, team, expiration, distribution scope, and CloudKit grants before embedding it at `Contents/embedded.provisionprofile`. Unsigned local and CI builds prove compilation only; they do not prove production-container access.
