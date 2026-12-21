#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repository_root=$(cd "$script_dir/.." && pwd)
project="$repository_root/MeterBar.xcodeproj"
temporary_directory=$(mktemp -d "${TMPDIR:-/tmp}/meterbar-build-identities.XXXXXX")
trap 'rm -rf "$temporary_directory"' EXIT

read_setting() {
  local settings_file="$1"
  local key="$2"

  plutil -extract "0.buildSettings.$key" raw -o - "$settings_file"
}

assert_setting() {
  local settings_file="$1"
  local key="$2"
  local expected="$3"
  local actual

  actual=$(read_setting "$settings_file" "$key")
  if [ "$actual" != "$expected" ]; then
    echo "$key mismatch: expected '$expected', got '$actual'." >&2
    exit 1
  fi
}

verify_target() {
  local target="$1"
  local configuration="$2"
  local expected_bundle_identifier="$3"
  local expected_product_name="$4"
  local expected_full_product_name="$5"
  local expected_display_name="${6:-}"
  local settings_file="$temporary_directory/${target}-${configuration}.json"

  xcodebuild \
    -project "$project" \
    -scheme "$target" \
    -configuration "$configuration" \
    -destination 'generic/platform=macOS' \
    -showBuildSettings \
    -json > "$settings_file"

  assert_setting "$settings_file" PRODUCT_BUNDLE_IDENTIFIER "$expected_bundle_identifier"
  assert_setting "$settings_file" PRODUCT_NAME "$expected_product_name"
  assert_setting "$settings_file" FULL_PRODUCT_NAME "$expected_full_product_name"
  if [ -n "$expected_display_name" ]; then
    assert_setting "$settings_file" INFOPLIST_KEY_CFBundleDisplayName "$expected_display_name"
  fi
}

verify_target MeterBar Debug dev.meterbar.app.debug "MeterBar Dev" "MeterBar Dev.app"
verify_target MeterBarWidgetExtension Debug \
  dev.meterbar.app.debug.Widget MeterBarWidgetExtension MeterBarWidgetExtension.appex
verify_target MeterBar Release dev.meterbar.app MeterBar MeterBar.app
verify_target MeterBarWidgetExtension Release \
  dev.meterbar.app.Widget MeterBarWidgetExtension MeterBarWidgetExtension.appex

for configuration in Debug Release; do
  xcodebuild \
    -project "$project" \
    -alltargets \
    -configuration "$configuration" \
    -showBuildSettings \
    -json > "$temporary_directory/all-$configuration.json"
done
plutil -convert json -o "$temporary_directory/project.json" "$project/project.pbxproj"

python3 - "$temporary_directory" "$repository_root" <<'PY'
"""Checks what one project cannot guarantee by itself.

Tests only prove something about the shipped app while both compile the same
code the same way, and a new file under MeterBar/ joins MeterBarCore by
default, where a resource is silently dropped.
"""
import json
from pathlib import Path
import sys

temporary_directory, repository_root = map(Path, sys.argv[1:])

# None: the setting must stay unset, so the target keeps the nonisolated default.
APP_CODE = {"SWIFT_VERSION": "5.0", "SWIFT_DEFAULT_ACTOR_ISOLATION": "MainActor"}
CLI_CODE = {"SWIFT_VERSION": "5.0", "SWIFT_DEFAULT_ACTOR_ISOLATION": None}
EXPECTED = {
    "MeterBar": APP_CODE | {"PRODUCT_MODULE_NAME": "MeterBarHost"},
    # Type names in this module are part of persisted and system-visible state.
    "MeterBarCore": APP_CODE | {"PRODUCT_MODULE_NAME": "MeterBar"},
    "MeterBarWidgetContent": APP_CODE | {"PRODUCT_MODULE_NAME": "MeterBarWidgetContent"},
    "MeterBarTests": APP_CODE | {"PRODUCT_MODULE_NAME": "MeterBarTests"},
    "MeterBarCLI": CLI_CODE | {"PRODUCT_MODULE_NAME": "MeterBarCLI", "FULL_PRODUCT_NAME": "meterbar"},
}
# Every Swift compile setting in Config/AppCode.xcconfig has to agree, too.
SHARED_KEYS = ("SWIFT_APPROACHABLE_CONCURRENCY", "SWIFT_UPCOMING_FEATURE_MEMBER_IMPORT_VISIBILITY")
APP_CODE_TARGETS = ("MeterBar", "MeterBarCore", "MeterBarWidgetContent", "MeterBarTests")


def fail(message: str) -> None:
    raise SystemExit(message)


for configuration in ("Debug", "Release"):
    entries = json.loads((temporary_directory / f"all-{configuration}.json").read_text(encoding="utf-8"))
    settings = {entry["target"]: entry["buildSettings"] for entry in entries}
    for target, expected in EXPECTED.items():
        if target not in settings:
            fail(f"{configuration}: target {target} is missing from the project.")
        for key, value in expected.items():
            actual = settings[target].get(key)
            if actual != value:
                fail(f"{configuration} {target} {key} mismatch: expected {value!r}, got {actual!r}.")
    for key in SHARED_KEYS:
        values = {target: settings[target].get(key) for target in APP_CODE_TARGETS}
        if set(values.values()) != {"YES"}:
            fail(f"{configuration} {key} must be YES for all app code: {values}.")

objects = json.loads((temporary_directory / "project.json").read_text(encoding="utf-8"))["objects"]
targets = {
    value["name"]: (identifier, value)
    for identifier, value in objects.items()
    if value["isa"] == "PBXNativeTarget"
}


def package_products(target: str) -> set[str]:
    # A static library names its packages as build-order dependencies instead of linking them.
    linked = targets[target][1].get("packageProductDependencies", [])
    ordered = [objects[item].get("productRef") for item in targets[target][1].get("dependencies", [])]
    return {objects[item]["productName"] for item in [*linked, *ordered] if item}


if "Sparkle" not in package_products("MeterBar"):
    fail("MeterBar no longer links Sparkle.")
for target in EXPECTED.keys() - {"MeterBar"}:
    if "Sparkle" in package_products(target):
        fail(f"{target} must not depend on Sparkle: only the app updates itself.")

app_group = next(
    value
    for value in objects.values()
    if value["isa"] == "PBXFileSystemSynchronizedRootGroup" and value.get("path") == "MeterBar"
)


def listed_files(target: str) -> set[str]:
    return {
        path
        for item in app_group.get("exceptions", [])
        if objects[item].get("target") == targets[target][0]
        for path in objects[item].get("membershipExceptions", [])
    }


# The session-wake agent is copied to Contents/Library/LaunchAgents by a script phase.
resources = {
    f"Resources/{path.name}"
    for path in (repository_root / "MeterBar/Resources").iterdir()
    if not path.name.startswith(".") and path.name != "dev.meterbar.app.session-wake.plist"
}
logos = {path for path in resources if path.endswith(".svg")}
if not logos:
    fail("No provider logos found under MeterBar/Resources.")
for target, required in (("MeterBar", resources), ("MeterBarTests", logos)):
    if missing := sorted(required - listed_files(target)):
        fail(f"Add these files to the {target} target (Target Membership in Xcode): {', '.join(missing)}.")
PY

echo "Debug and Release app/widget identities and shared Swift build settings verified."
