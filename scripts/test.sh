#!/bin/bash
# Build and run the Core test suite (Swift Testing, compiled with plain swiftc).
#
#   scripts/test.sh              run every test
#   scripts/test.sh <regex>      run tests whose name matches
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
scripts/fetch-vendor.sh >/dev/null
source scripts/engine-flags.sh

CLT="$(xcode-select -p)"
TESTING=(
  -F "$CLT/Library/Developer/Frameworks"
  -I "$CLT/usr/lib/swift/macosx/testing"
  -plugin-path "$CLT/usr/lib/swift/host/plugins/testing"
  -Xlinker -rpath -Xlinker "$CLT/Library/Developer/Frameworks"
  -Xlinker -rpath -Xlinker "$CLT/Library/Developer/usr/lib"
)
mkdir -p build
shopt -s nullglob
SOURCES=(Sources/Core/*.swift Tests/*.swift)
swiftc -swift-version 5 -parse-as-library -Onone \
  "${TESTING[@]}" "${ENGINE_FLAGS[@]}" \
  -Xlinker -rpath -Xlinker "$WHISPER_DIR" -Xlinker -rpath -Xlinker "$SHERPA_DIR" \
  "${SOURCES[@]}" -o build/tests

if [ $# -gt 0 ]; then
  exec build/tests --filter "$1"
fi
exec build/tests
