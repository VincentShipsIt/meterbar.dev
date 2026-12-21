#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
  echo "Usage: $0 OUTPUT_PATH [SCRATCH_DIRECTORY]" >&2
  exit 64
fi

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repository_root=$(cd "$script_dir/.." && pwd)
output_path="$1"
scratch_root="${2:-${TMPDIR:-/tmp}/meterbar-cli-universal}"
built_binary="$scratch_root/Build/Products/Release/meterbar"

mkdir -p "$(dirname "$output_path")" "$scratch_root"

# Unsigned on purpose: the release signs the CLI as part of the app bundle, and
# sign-and-verify-release.sh checks that signature.
xcodebuild \
  -project "$repository_root/MeterBar.xcodeproj" \
  -scheme MeterBarCLI \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -derivedDataPath "$scratch_root" \
  ARCHS="arm64 x86_64" \
  ONLY_ACTIVE_ARCH=NO \
  CODE_SIGNING_ALLOWED=NO \
  build >&2

if [ ! -x "$built_binary" ]; then
  echo "Expected CLI executable not found: $built_binary" >&2
  exit 1
fi

cp "$built_binary" "$output_path"
chmod 755 "$output_path"
# Verify each required slice separately: some toolchain versions parse a
# multi-architecture -verify_arch invocation as multiple input files.
for architecture in arm64 x86_64; do
  lipo "$output_path" -verify_arch "$architecture"
done

echo "Universal CLI architectures: $(lipo -archs "$output_path")"
