#!/bin/bash
# End-to-end check of the built app: makes a synthetic 4-voice call (one voice
# on the mic, three on the call), runs `NoteTaker process` on it against the
# local Ollama, and checks the note.
#
#   scripts/e2e.sh [--keep] [--repeat N]
#
# Uses temp notes/recordings folders and settings; models come from the normal
# models folder (downloaded there on first use). Prints the work folder.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${APP:-$ROOT/build/NoteTaker.app}"
KEEP=0; REPEAT=1
while [ $# -gt 0 ]; do
    case "$1" in
        --keep) KEEP=1 ;;
        --repeat) REPEAT="$2"; shift ;;
        *) echo "unknown option $1" >&2; exit 64 ;;
    esac
    shift
done
[ -x "$APP/Contents/MacOS/NoteTaker" ] || { echo "build the app first: ./make_app.sh" >&2; exit 1; }

mkdir -p "$ROOT/build"
swiftc -O -swift-version 5 "$ROOT/scripts/e2e/main.swift" "$ROOT/Sources/Core/AudioIO.swift" \
    -o "$ROOT/build/make-call" 2>&1 | grep -v "^$" || true

WORK="$(mktemp -d "${TMPDIR:-/tmp}/notetaker-e2e.XXXXXX")"
[ "$KEEP" = 1 ] || trap 'rm -rf "$WORK"' EXIT
MODELS="$HOME/Library/Application Support/NoteTaker/models"
mkdir -p "$WORK/home" "$MODELS"
ln -s "$MODELS" "$WORK/home/models"
SESSION="$WORK/recordings/2026-12-18_100000"
"$ROOT/build/make-call" "$ROOT/scripts/e2e/call.txt" "$SESSION" "$WORK/truth.tsv" "$REPEAT"

set +e
NOTETAKER_HOME="$WORK/home" NOTETAKER_NOTES_DIR="$WORK/notes" NOTETAKER_RECORDINGS_DIR="$WORK/recordings" \
    "$APP/Contents/MacOS/NoteTaker" process "$SESSION" > "$WORK/protocol.txt" 2> "$WORK/stderr.txt"
CODE=$?
set -e
echo "work: $WORK"
grep -v "^PROGRESS" "$WORK/protocol.txt" | awk '!seen[$0]++' | cut -c1-160

fail() { echo "e2e: FAIL: $*"; exit 1; }
[ "$CODE" = 0 ] || fail "exit code $CODE ($(tail -3 "$WORK/stderr.txt"))"
NOTE="$(ls "$WORK/notes"/*.md 2>/dev/null | head -1)"
[ -n "$NOTE" ] || fail "no note written"
grep -q "^## Summary" "$NOTE" || fail "note has no ## Summary"
grep -q "] You: " "$NOTE" || fail "no transcript line labelled You"
SPEAKERS=$(grep -o "] Speaker [0-9]*:" "$NOTE" | sort -u | wc -l | tr -d ' ')
[ "$SPEAKERS" -ge 2 ] || fail "only $SPEAKERS Speaker N labels"
[ ! -e "$SESSION" ] || fail "session folder still there"
echo "e2e: PASS $NOTE"
