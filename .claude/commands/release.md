# /release — cut a MeterBar release and auto-deploy to Homebrew

Push a `vMAJOR.MINOR.PATCH` tag on the current `master` so CI builds, signs and
notarizes the app, publishes a GitHub Release with a Sparkle appcast, and bumps
the Homebrew cask in `VincentShipsIt/homebrew-tap` — all from one tag push.
The shipped version comes from the **tag**, never from the Xcode project.

Use `gh api` forms below (plain `gh run` / `gh workflow` may be unavailable) and
plain git where possible. `R=repos/VincentShipsIt/meterbar.dev`.

## Steps

1. **Preflight — clean, current master, green CI.**
   - `git fetch origin --prune --tags`
   - Current branch must be `master` and `git status` clean. If not, stop and tell the user.
   - Local `master` must equal `origin/master` (fast-forward if behind; stop if diverged). The release commit must be on `origin/master` (`scripts/verify-release-ancestry.sh` enforces it in CI).
   - `SHA=$(git rev-parse HEAD)`. CI runs on pull requests, not on `master`, so check the pull request that produced the commit:
     - `HEAD_SHA=$(gh api "$R/commits/$SHA/pulls" -q ".[] | select(.merge_commit_sha == \"$SHA\") | .head.sha")`. Stop if empty.
     - The files must be the ones CI checked: `gh api "$R/git/commits/$SHA" -q .tree.sha` must equal `gh api "$R/git/commits/$HEAD_SHA" -q .tree.sha`. Stop if they differ (it was merged without being up to date); the next up-to-date pull request gives `master` a checked commit again.
     - The newest CI run must be green: `gh api "$R/actions/workflows/ci.yml/runs?event=pull_request&head_sha=$HEAD_SHA&per_page=1" -q '.workflow_runs[] | [.status, .conclusion] | @tsv'`. Stop if missing, running, or failed.
   - The latest Nightly must be green **for this commit**: `gh api "$R/actions/workflows/nightly.yml/runs?per_page=1" -q '.workflow_runs[0] | [.head_sha, .status, .conclusion, .html_url] | @tsv'`. Require `head_sha` equal to `$SHA` and `conclusion` `success`. If the latest green Nightly is for another commit, dispatch one on master (`gh api -X POST "$R/actions/workflows/nightly.yml/dispatches" -f ref=master`) and wait for it to pass. The nightly does a full signed and notarized build, so it is the dry run for this release. It failed for two weeks in November 2026 when the Apple Developer agreement had expired: a red "Import signing assets" step means fix the Apple account first, do not tag.

2. **Pick the version from the latest tag, not the project file.**
   - `LATEST=$(git ls-remote --tags --refs origin 'v*' | sed 's|.*refs/tags/||' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1)` (origin's tags, so a local-only tag cannot set the version)
   - Ask the user: patch or minor? Patch bumps `Z` (`v1.9.5` → `v1.9.6`); minor bumps `Y` and resets `Z` (`v1.9.5` → `v1.10.0`).
   - `TAG="vX.Y.Z"` and validate it: `scripts/validate-release-tag.sh "$TAG"` (canonical stable SemVer only). Do **not** bump `MARKETING_VERSION`; it is only a build default and the signed build overrides it from the tag.

3. **Guard against an existing tag.**
   - If `git ls-remote --tags origin "$TAG"` returns the tag, STOP and pick the next version. Never reuse or move a tag.

4. **Tag + push (this triggers everything).**
   - `git tag -a "$TAG" -m "MeterBar $TAG"`
   - `git push origin "$TAG"`
   - Fires `.github/workflows/release.yml`: `version` (validates the tag and ancestry) → `build` (Developer ID signed, notarized, stapled, Sparkle-signed; publishes the GitHub Release) → `update-homebrew` (bumps `version` + `sha256` in the tap's `Casks/meterbar.rb`).

5. **Watch the three jobs land.**
   - `RUN=$(gh api "$R/actions/workflows/release.yml/runs?event=push&per_page=20" -q "[.workflow_runs[] | select(.head_branch == \"$TAG\")][0].id")` (for a tag push `head_branch` is the tag name; repeat until it returns an id, since the run takes a few seconds to appear), then poll `gh api "$R/actions/runs/$RUN/jobs" -q '.jobs[] | [.name, .status, .conclusion] | @tsv'` until done.
   - Confirm `version`, `build` AND `update-homebrew` all succeed.
   - Verify the assets: `gh api "$R/releases/tags/$TAG" -q '.assets[].name'` lists `MeterBar-$TAG.zip`, its `.sha256`, and `appcast.xml`.
   - Verify the cask bumped: `gh api repos/VincentShipsIt/homebrew-tap/contents/Casks/meterbar.rb -q .content | base64 -d | grep -E 'version|sha256'`.

6. **Report** the release URL and the consumer command:
   - `brew update && brew upgrade --cask meterbar` (first-time: `brew install --cask vincentshipsit/tap/meterbar`).
   - Existing Sparkle users get the update through `appcast.xml` (`docs/sparkle-updates.md`).

## Notes
- Releases are **Developer ID signed and notarized** (since v1.6.1) and carry a Sparkle 2 appcast (since v1.7.1). See `.agents/memory/distribution.md`.
- If the `update-homebrew` job ever fails alone, re-run it: `gh api -X POST "$R/actions/workflows/update-homebrew.yml/dispatches" -f ref=master -f "inputs[version]=$TAG"`.
- Never move or delete a published tag — cut a new patch version instead.
