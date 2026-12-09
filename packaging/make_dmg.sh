#!/bin/bash
# Builds "Local Harness.app" (ad-hoc signed) and LocalHarness.dmg on macOS. Used by .github/workflows/dmg.yml.
# Usage: packaging/make_dmg.sh [version]   Output: dist/LocalHarness.dmg
set -euo pipefail
VER="${1:-0.1.0}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/dist"; STAGE="$OUT/stage"; APP="$STAGE/Local Harness.app"
rm -rf "$OUT"; mkdir -p "$STAGE"
cd "$ROOT/LocalHarnessApp"
# Universal binaries (arm64 + x86_64): runs on Apple-silicon and Intel Macs, minimum macOS 15.0.
# Built per architecture with the native SwiftPM build system, then merged with lipo (the multi-arch --arch --arch mode
# of SwiftPM 6.1 fails on swift-collections' language-mode settings).
PRODUCTS="LocalHarness harness-cli goal-progress-adapter"
for arch in arm64 x86_64; do
  for p in $PRODUCTS; do
    swift build -c release --triple "$arch-apple-macosx15.0" --scratch-path ".build-$arch" --product "$p"
  done
done
BIN="$OUT/universal-bin"; mkdir -p "$BIN"
for p in $PRODUCTS; do
  lipo -create -output "$BIN/$p" \
    "$(swift build -c release --triple arm64-apple-macosx15.0 --scratch-path .build-arm64 --show-bin-path)/$p" \
    "$(swift build -c release --triple x86_64-apple-macosx15.0 --scratch-path .build-x86_64 --show-bin-path)/$p"
  info="$(lipo -info "$BIN/$p")"; echo "$info"
  case "$info" in *x86_64*arm64*|*arm64*x86_64*) ;; *) echo "NOT UNIVERSAL: $p" >&2; exit 1;; esac
done

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/harness/bin"
cp "$BIN/LocalHarness" "$APP/Contents/MacOS/LocalHarness"
cat > "$APP/Contents/Info.plist" <<INFO
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Local Harness</string>
  <key>CFBundleDisplayName</key><string>Local Harness</string>
  <key>CFBundleIdentifier</key><string>com.dainbot.localharness</string>
  <key>CFBundleExecutable</key><string>LocalHarness</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VER</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
</dict></plist>
INFO
plutil -lint "$APP/Contents/Info.plist"

# Harness payload: copied to ~/LocalHarness on first launch (never overwrites existing files).
H="$APP/Contents/Resources/harness"
for f in app.py kernel.py state.py generate_config.py harness.config.json state.schema.json inventory.json requirements.txt; do cp "$ROOT/$f" "$H/$f"; done
rsync -a --exclude __pycache__ --exclude _template --exclude mac-operator "$ROOT/adapters/" "$H/adapters/"
cp "$BIN/harness-cli" "$BIN/goal-progress-adapter" "$H/bin/"
mkdir -p "$H/data"

codesign --force --sign - "$H/bin/harness-cli"
codesign --force --sign - "$H/bin/goal-progress-adapter"
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
lipo -info "$APP/Contents/MacOS/LocalHarness"; lipo -info "$H/bin/harness-cli"; lipo -info "$H/bin/goal-progress-adapter"

ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "Local Harness" -srcfolder "$STAGE" -ov -format UDZO "$OUT/LocalHarness.dmg"
hdiutil verify "$OUT/LocalHarness.dmg"
shasum -a 256 "$OUT/LocalHarness.dmg" | tee "$OUT/LocalHarness.dmg.sha256"
