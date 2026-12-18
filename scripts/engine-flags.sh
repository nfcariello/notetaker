# Sourced by make_app.sh and scripts/test.sh: compiler flags for the vendored
# engines (run scripts/fetch-vendor.sh first). Expects ROOT to be the repo root.
WHISPER_DIR="$ROOT/Vendor/whisper.xcframework/macos-arm64_x86_64"
SHERPA_DIR="$ROOT/Vendor/sherpa/lib"
ENGINE_FLAGS=(
  -F "$WHISPER_DIR" -framework whisper
  -I "$ROOT/Sources/CSherpa" -L "$SHERPA_DIR"
)
