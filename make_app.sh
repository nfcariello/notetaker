#!/bin/bash
# Build NoteTaker.app.
#
#   ./make_app.sh             build build/NoteTaker.app for this Mac
#   ./make_app.sh --install   ...and copy it to /Applications
#   ./make_app.sh --release   universal build (Apple silicon + Intel), zipped into dist/
#
# Needs the Xcode Command Line Tools: xcode-select --install
set -euo pipefail
cd "$(dirname "$0")"
ROOT="$(pwd)"

INSTALL=0
RELEASE=0
for arg in "$@"; do
  case "$arg" in
    --install) INSTALL=1 ;;
    --release) RELEASE=1 ;;
    -h|--help) sed -n '2,8p' "$0"; exit 0 ;;
    *) echo "unknown option: $arg" >&2; exit 64 ;;
  esac
done

BUNDLE_ID="${NOTETAKER_BUNDLE_ID:-io.github.nfcariello.notetaker}"
VERSION="$(tr -d '[:space:]' < VERSION)"
BUILD="$ROOT/build"
APP="$BUILD/NoteTaker.app"
CONTENTS="$APP/Contents"
if [ "$RELEASE" = 1 ]; then ARCHS="arm64 x86_64"; else ARCHS="$(uname -m)"; fi

scripts/fetch-vendor.sh
source scripts/engine-flags.sh

echo "==> Compiling NoteTaker $VERSION ($ARCHS)"
mkdir -p "$BUILD"
SLICES=()
for arch in $ARCHS; do
  out="$BUILD/NoteTaker-$arch"
  rm -f "$out"
  # -file-prefix-map keeps this machine's paths out of the binary.
  if ! swiftc -O -swift-version 5 -parse-as-library \
       -target "$arch-apple-macos14.2" -file-prefix-map "$ROOT=." \
       "${ENGINE_FLAGS[@]}" -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
       Sources/Core/*.swift Sources/App/*.swift -o "$out" > "$BUILD/compile-$arch.log" 2>&1; then
    cat "$BUILD/compile-$arch.log"
    echo "error: compile failed ($arch)" >&2
    exit 1
  fi
  SLICES+=("$out")
done
lipo -create "${SLICES[@]}" -output "$BUILD/NoteTaker"

echo "==> Generating the app icon"
if [ ! -f "$BUILD/AppIcon.icns" ] || [ Sources/App/icon/make_icon.swift -nt "$BUILD/AppIcon.icns" ]; then
  swift Sources/App/icon/make_icon.swift "$BUILD/icon-1024.png" >/dev/null
  ICONSET="$BUILD/AppIcon.iconset"
  rm -rf "$ICONSET"
  mkdir -p "$ICONSET"
  for spec in 16:16x16 32:16x16@2x 32:32x32 64:32x32@2x 128:128x128 256:128x128@2x \
              256:256x256 512:256x256@2x 512:512x512 1024:512x512@2x; do
    sips -z "${spec%%:*}" "${spec%%:*}" "$BUILD/icon-1024.png" \
      --out "$ICONSET/icon_${spec#*:}.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$BUILD/AppIcon.icns"
fi

echo "==> Assembling NoteTaker.app"
rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Frameworks" "$CONTENTS/Resources/python/notetaker"
cp "$BUILD/NoteTaker" "$CONTENTS/MacOS/NoteTaker"
ditto "$WHISPER_DIR/whisper.framework" "$CONTENTS/Frameworks/whisper.framework"
cp "$SHERPA_DIR/libsherpa-onnx-c-api.dylib" "$SHERPA_DIR/libonnxruntime.dylib" "$CONTENTS/Frameworks/"
ditto ThirdParty/licenses "$CONTENTS/Resources/Licenses"
cp "$BUILD/AppIcon.icns" "$CONTENTS/Resources/AppIcon.icns"
cp notetaker/*.py "$CONTENTS/Resources/python/notetaker/"
cp settings.example.toml "$CONTENTS/Resources/settings.example.toml"
printf 'APPL????' > "$CONTENTS/PkgInfo"

cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>     <string>en</string>
    <key>CFBundleExecutable</key>            <string>NoteTaker</string>
    <key>CFBundleIdentifier</key>            <string>$BUNDLE_ID</string>
    <key>CFBundleInfoDictionaryVersion</key> <string>6.0</string>
    <key>CFBundleName</key>                  <string>NoteTaker</string>
    <key>CFBundleDisplayName</key>           <string>NoteTaker</string>
    <key>CFBundlePackageType</key>           <string>APPL</string>
    <key>CFBundleShortVersionString</key>    <string>$VERSION</string>
    <key>CFBundleVersion</key>               <string>$VERSION</string>
    <key>CFBundleIconFile</key>              <string>AppIcon</string>
    <key>LSMinimumSystemVersion</key>        <string>14.2</string>
    <key>LSApplicationCategoryType</key>     <string>public.app-category.productivity</string>
    <key>LSUIElement</key>                   <true/>
    <key>NSHighResolutionCapable</key>       <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>NoteTaker records your voice during meetings so it can be transcribed into notes on this Mac.</string>
    <key>NSAudioCaptureUsageDescription</key>
    <string>NoteTaker records the audio your Mac plays, such as the other people in a call, so it can be transcribed into notes on this Mac.</string>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleURLName</key>       <string>$BUNDLE_ID</string>
            <key>CFBundleURLSchemes</key>    <array><string>notetaker</string></array>
        </dict>
    </array>
</dict>
</plist>
PLIST
plutil -lint -s "$CONTENTS/Info.plist"

echo "==> Signing (ad hoc)"
# Nested code first, then the app (codesign --deep is deprecated for signing).
codesign --force --sign - "$CONTENTS/Frameworks/libonnxruntime.dylib"
codesign --force --sign - "$CONTENTS/Frameworks/libsherpa-onnx-c-api.dylib"
codesign --force --sign - "$CONTENTS/Frameworks/whisper.framework"
codesign --force --sign - --identifier "$BUNDLE_ID" "$APP"
codesign --verify --strict --deep "$APP"
echo "Built $APP"

if [ "$INSTALL" = 1 ]; then
  echo "==> Installing to /Applications"
  pkill -x NoteTaker 2>/dev/null && sleep 1 || true
  rm -rf /Applications/NoteTaker.app
  ditto "$APP" /Applications/NoteTaker.app
  echo "Installed /Applications/NoteTaker.app"
fi

if [ "$RELEASE" = 1 ]; then
  mkdir -p "$ROOT/dist"
  ZIP="$ROOT/dist/NoteTaker-$VERSION-macOS.zip"
  rm -f "$ZIP"
  ditto -c -k --keepParent --norsrc --noextattr --noqtn "$APP" "$ZIP"
  (cd "$ROOT/dist" && shasum -a 256 "$(basename "$ZIP")" > "$(basename "$ZIP").sha256")
  echo "Release: $ZIP"
  cat "$ZIP.sha256"
fi
