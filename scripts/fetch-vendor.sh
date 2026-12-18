#!/bin/bash
# Download the prebuilt engines NoteTaker links against, verify them, and unpack
# them into Vendor/ (git-ignored). Safe to re-run: valid copies are kept.
#
#   whisper.cpp  b5907   transcription (Metal)      MIT
#   sherpa-onnx  v2.0.4  speaker separation (ONNX)  Apache-2.0, bundles onnxruntime (MIT)
set -euo pipefail
cd "$(dirname "$0")/.."
VENDOR="$(pwd)/Vendor"

WHISPER_URL="https://github.com/ggml-org/whisper.cpp/releases/download/b5907/whisper-b5907-xcframework.zip"
WHISPER_SHA="2482ad38f3c8f25a0521d284c9ad3e5838aaa812f57c936f32624b9b7b1bc36c"
SHERPA_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.4/sherpa-onnx-v2.0.4-osx-universal2-shared-no-tts-lib.tar.bz2"
SHERPA_SHA="0f39ddf8f652b8753547c54e649190fdb406feb700e6c65df3ce0b19b30ebaa0"

WHISPER_FRAMEWORK="$VENDOR/whisper.xcframework/macos-arm64_x86_64/whisper.framework"
SHERPA_LIB="$VENDOR/sherpa/lib"

# fetch URL SHA DEST: download to DEST unless a file with that hash is already there.
fetch() {
  local url="$1" sha="$2" dest="$3"
  if [ -f "$dest" ] && [ "$(shasum -a 256 "$dest" | cut -d' ' -f1)" = "$sha" ]; then
    return
  fi
  echo "==> Downloading $(basename "$url")"
  curl -fL --retry 3 --silent --show-error -o "$dest.part" "$url"
  local got
  got="$(shasum -a 256 "$dest.part" | cut -d' ' -f1)"
  if [ "$got" != "$sha" ]; then
    rm -f "$dest.part"
    echo "error: checksum mismatch for $(basename "$url")" >&2
    echo "  expected $sha" >&2
    echo "  got      $got" >&2
    exit 1
  fi
  mv "$dest.part" "$dest"
}

mkdir -p "$VENDOR/downloads"

if [ ! -f "$WHISPER_FRAMEWORK/Versions/A/whisper" ]; then
  fetch "$WHISPER_URL" "$WHISPER_SHA" "$VENDOR/downloads/whisper-xcframework.zip"
  rm -rf "$VENDOR/whisper.xcframework" "$VENDOR/downloads/whisper-unpack"
  mkdir -p "$VENDOR/downloads/whisper-unpack"
  unzip -q "$VENDOR/downloads/whisper-xcframework.zip" -d "$VENDOR/downloads/whisper-unpack"
  mv "$VENDOR/downloads/whisper-unpack/build-apple/whisper.xcframework" "$VENDOR/whisper.xcframework"
  rm -rf "$VENDOR/downloads/whisper-unpack"
fi

if [ ! -f "$SHERPA_LIB/libsherpa-onnx-c-api.dylib" ] || [ ! -f "$SHERPA_LIB/libonnxruntime.dylib" ]; then
  fetch "$SHERPA_URL" "$SHERPA_SHA" "$VENDOR/downloads/sherpa.tar.bz2"
  rm -rf "$VENDOR/sherpa" "$VENDOR/downloads/sherpa-unpack"
  mkdir -p "$VENDOR/downloads/sherpa-unpack" "$SHERPA_LIB"
  tar -xjf "$VENDOR/downloads/sherpa.tar.bz2" -C "$VENDOR/downloads/sherpa-unpack"
  cp "$VENDOR/downloads/sherpa-unpack"/*/lib/libsherpa-onnx-c-api.dylib \
     "$VENDOR/downloads/sherpa-unpack"/*/lib/libonnxruntime.dylib "$SHERPA_LIB/"
  rm -rf "$VENDOR/downloads/sherpa-unpack"
fi

echo "Vendor ready: whisper.cpp b5907, sherpa-onnx v2.0.4"
