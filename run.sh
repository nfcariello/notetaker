#!/bin/bash
# Development runner: builds build/NoteTaker.app if the Swift code changed, then
# opens it using the Python pipeline from this checkout, so Python edits take
# effect on the next recording without a rebuild. (Rebuilding resets macOS's
# microphone and system audio permissions for the app.)
set -euo pipefail
cd "$(dirname "$0")"
APP_BINARY="build/NoteTaker.app/Contents/MacOS/NoteTaker"
if [ ! -x "$APP_BINARY" ] || [ -n "$(find macos -name '*.swift' -newer "$APP_BINARY" -print -quit)" ]; then
  ./make_app.sh
fi
open --env NOTETAKER_PIPELINE_DIR="$(pwd)" build/NoteTaker.app
