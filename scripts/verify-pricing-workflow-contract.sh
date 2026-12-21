#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repository_root=$(cd "$script_dir/.." && pwd)

python3 -B "$script_dir/test-compare-model-pricing.py"

python3 -B - "$repository_root" <<'PYTHON'
import json
import re
import runpy
import sys
from pathlib import Path

root = Path(sys.argv[1])
workflow_path = root / ".github/workflows/model-pricing-check.yml"
script_path = root / "scripts/compare-model-pricing.py"
client_path = root / "MeterBar/Services/ModelPriceClient.swift"
table_path = root / "Packages/MeterBarShared/Sources/MeterBarShared/ModelPriceTable.swift"
price_file = "Packages/MeterBarShared/Sources/MeterBarShared/Resources/model-pricing.json"


def require(pattern: str, text: str, message: str) -> None:
    if re.search(pattern, text, re.MULTILINE) is None:
        raise SystemExit(message)


def reject(pattern: str, text: str, message: str) -> None:
    if re.search(pattern, text, re.MULTILINE) is not None:
        raise SystemExit(message)


source = workflow_path.read_text(encoding="utf-8")
workflow = re.sub(r"(?m)^\s*#.*$", "", source)
name = workflow_path.name

# A person reviews: propose on a branch, never write to or merge into master.
require(r"^  schedule:\n    - cron: ", workflow, f"{name}: must run on a schedule")
require(r"gh pr create --base ", workflow, f"{name}: must open a pull request")
pushes = re.findall(r"git push .*", workflow)
if pushes != ['git push origin "HEAD:refs/heads/$branch"']:
    raise SystemExit(f"{name}: may only push its own new branch, found {pushes}")
require(r'branch="\$\{BRANCH_PREFIX\}', workflow, f"{name}: the pushed branch must carry the automation prefix")
require(r"^      BRANCH_PREFIX: automation/", workflow, f"{name}: the prefix must stay under automation/")
reject(r"--force|gh pr merge|--auto\b|pulls/.*/merge", workflow, f"{name}: must not force-push or merge")
reject(r"pull_request_target|secrets\.", workflow, f"{name}: must not use secrets or privileged triggers")

# Write access only where the pull request is opened.
require(r"^permissions:\n  contents: read\n\n", workflow, f"{name}: must default to read-only permissions")
if workflow.count("contents: write") != 1 or workflow.count("pull-requests: write") != 1:
    raise SystemExit(f"{name}: exactly one job may write contents and pull requests")
require(r"persist-credentials: false", workflow, f"{name}: checkout must not keep the token")
for action in re.findall(r"uses:\s*(\S+)", workflow):
    if not action.startswith("./") and not re.search(r"@[0-9a-f]{40}$", action):
        raise SystemExit(f"{name}: {action} must be pinned to a commit")
for script in re.findall(r"(?ms)^        run: \|\n(.*?)(?=^      - |^  \S|\Z)", workflow):
    if "${{" in script:
        raise SystemExit(f"{name}: pass expressions to scripts through env")
require(r"uses: \./\.github/workflows/_report-scheduled-failure\.yml", workflow, f"{name}: must report failures")

# The app, the workflow and the script have to agree on the file and its rules.
require(rf"^      PRICE_FILE: {re.escape(price_file)}$", workflow, f"{name}: PRICE_FILE must be {price_file}")
client = client_path.read_text(encoding="utf-8")
address = "".join(re.findall(r'"([^"\n]*)"', client[client.index("static let url"):].split(")!", 1)[0]))
if address != f"https://raw.githubusercontent.com/VincentShipsIt/meterbar.dev/master/{price_file}":
    raise SystemExit(f"{client_path.name}: downloads {address}, not {price_file} on master")

module = runpy.run_path(str(script_path))
table = table_path.read_text(encoding="utf-8")
for swift_name, value in (
    ("supportedSchemaVersion", module["SCHEMA_VERSION"]),
    ("maximumRateMultiple", module["MAXIMUM_RATE_MULTIPLE"]),
):
    match = re.search(rf"static let {swift_name}(?:: \w+)? = ([0-9.]+)", table)
    if match is None or float(match.group(1)) != value:
        raise SystemExit(f"{table_path.name}: {swift_name} must match {script_path.name} ({value})")

text = (root / price_file).read_text(encoding="utf-8")
if module["render"](json.loads(text)) != text:
    raise SystemExit(f"{price_file}: not in the layout {script_path.name} writes, so the next update would reformat it")

print("Pricing workflow contract holds.")
PYTHON
