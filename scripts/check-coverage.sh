#!/usr/bin/env bash
set -euo pipefail

# Runs the full MeterBarTests suite, then enforces a line-coverage floor.
#
# Environment:
#   COVERAGE_THRESHOLD   minimum line coverage in percent (default 80)
#   TEST_DERIVED_DATA    DerivedData directory to build into, so a later
#                        `xcodebuild test-without-building` can reuse the build
#                        (default build/DerivedData in the repository)

THRESHOLD="${COVERAGE_THRESHOLD:-80}"

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repository_root=$(cd "$script_dir/.." && pwd)
derived_data="${TEST_DERIVED_DATA:-$repository_root/build/DerivedData}"
profile_root="$derived_data/Build/ProfileData"

# Each run writes its profile under a new directory. Drop earlier ones so the
# gate can only read the data this run produced.
rm -rf "$profile_root"

xcodebuild test \
  -project "$repository_root/MeterBar.xcodeproj" \
  -scheme MeterBar \
  -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath "$derived_data" \
  -enableCodeCoverage YES

PROFDATA="$(find "$profile_root" -name Coverage.profdata -print -quit)"
if [ -z "$PROFDATA" ]; then
  echo "Coverage data not found under $profile_root." >&2
  exit 1
fi

# The test bundle statically links all of the shared code (MeterBarCore,
# MeterBarWidgetContent and MeterBarShared), so this one binary carries the
# coverage map of every file the gate measures, including files no test calls.
TEST_BINARY="$derived_data/Build/Products/Debug/MeterBarTests.xctest/Contents/MacOS/MeterBarTests"
if [ ! -f "$TEST_BINARY" ]; then
  echo "Test binary not found at $TEST_BINARY" >&2
  exit 1
fi

# Parse the JSON summary rather than the text table: `llvm-cov report` column
# order varies between LLVM versions (a trailing branch-coverage column made
# `awk '{print $NF}'` read "-" and fail the gate with "Coverage: -%").
COVERAGE_PERCENT="$(xcrun llvm-cov export "$TEST_BINARY" \
  -instr-profile "$PROFDATA" \
  -summary-only \
  -ignore-filename-regex ".*Tests.*" \
  | python3 -c 'import json,sys; print(f'"'"'{json.load(sys.stdin)["data"][0]["totals"]["lines"]["percent"]:.1f}'"'"')')"
if [ -z "$COVERAGE_PERCENT" ]; then
  echo "Failed to parse coverage report." >&2
  exit 1
fi

printf "Coverage: %s%% (threshold: %s%%)\n" "$COVERAGE_PERCENT" "$THRESHOLD"

awk -v coverage="$COVERAGE_PERCENT" -v threshold="$THRESHOLD" 'BEGIN {exit !(coverage+0 >= threshold+0)}'
