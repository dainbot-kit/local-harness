#!/bin/bash
# Builds "Local Harness.app" (ad-hoc signed) and LocalHarness.dmg on macOS. Used by .github/workflows/dmg.yml.
# Usage: packaging/make_dmg.sh [version]   Output: dist/LocalHarness.dmg
set -euo pipefail
VER="${1:-0.1.0}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/dist"; STAGE="$OUT/stage"; APP="$STAGE/Local Harness.app"
rm -rf "$OUT"; mkdir -p "$STAGE"
cd "$ROOT/LocalHarnessApp"
# Universal binaries (arm64 + x86_64): runs on Apple-silicon and Intel Macs, minimum macOS 15.0 (set by Package.swift).
ARCHS="--arch arm64 --arch x86_64"
swift build -c release $ARCHS --product LocalHarness
swift build -c release $ARCHS --product harness-cli
swift build -c release $ARCHS --product goal-progress-adapter
BIN="$(swift build -c release $ARCHS --show-bin-path)"
for b in LocalHarness harness-cli goal-progress-adapter; do
  info="$(lipo -info "$BIN/$b")"; echo "$info"
  case "$info" in *x86_64*arm64*|*arm64*x86_64*) ;; *) echo "NOT UNIVERSAL: $b" >&2; exit 1;; esac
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
