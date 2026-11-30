#!/bin/bash
# Local Harness installer for macOS 15+ (Apple silicon). Non-interactive and safe to re-run.
#  1 Homebrew (if missing)  2 Python 3.12 + Ollama (brew services, 127.0.0.1:11434)
#  3 copy core + adapters to ~/LocalHarness (your adapter.json edits, .env, state and data are kept)
#  4 venv (mcp 2.3.0, watchdog 6.0.0) + harness.config.json + model choice by RAM (>=48 GB: qwen3.8:27b, else qwen3.5:9b)
#  5 ollama pull <model> + nomic-embed-text
#  6 swift build -c release: Local Harness.app (monitor), Local Harness Operator.app (mac-operator adapter), harness-cli, goal-progress-adapter
#  7 launchd agent com.dain.localharness: `app.py serve` (core + adapters; API on 127.0.0.1:8767 only)
#  8 verify (health, adapters, MCP tools), first index, open the monitor
# Options: DRY_RUN=1 · HARNESS_MODEL=<ollama tag> · SKIP_PULL=1 · SKIP_APP=1
set -euo pipefail
SRC="$(cd "$(dirname "$0")" && pwd)"
DEST="${HARNESS_HOME:-$HOME/LocalHarness}"
LABEL="com.dain.localharness"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
APP="$HOME/Applications/Local Harness.app"
OPAPP="$HOME/Applications/Local Harness Operator.app"
PORT=8767
DRY="${DRY_RUN:-0}"
run() { echo "+ $*"; [ "$DRY" = 1 ] || "$@"; }
say() { printf '\n==> %s\n' "$*"; }
[ "$(uname -s)" = Darwin ] || [ "$DRY" = 1 ] || { echo "This installer is for macOS."; exit 1; }

say "1/8 Homebrew"
for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do command -v brew >/dev/null 2>&1 || { [ -x "$b" ] && eval "$("$b" shellenv)"; }; done
if ! command -v brew >/dev/null 2>&1; then
  if [ "$DRY" = 1 ]; then echo "+ NONINTERACTIVE=1 /bin/bash -c \"\$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)\""
  else NONINTERACTIVE=1 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"; fi
  [ "$DRY" = 1 ] || eval "$(/opt/homebrew/bin/brew shellenv)"
fi

say "2/8 Python 3.12 + Ollama"
for f in python@3.12 ollama; do brew list --formula "$f" >/dev/null 2>&1 || run brew install "$f"; done
run brew services start ollama
PY="$(brew --prefix python@3.12 2>/dev/null || echo /opt/homebrew/opt/python@3.12)/bin/python3.12"

say "3/8 Copy core + adapters to $DEST"
run mkdir -p "$DEST/requests/inbox" "$DEST/requests/ingested" "$DEST/data" "$DEST/logs" "$DEST/tests" "$DEST/bin" "$DEST/adapters"
for f in kernel.py state.py app.py generate_config.py state.schema.json inventory.json requirements.txt README.md install.sh uninstall.sh tests/test_harness.py; do
  [ -f "$SRC/$f" ] && { [ "$SRC/$f" -ef "$DEST/$f" ] || run cp "$SRC/$f" "$DEST/$f"; }
done
if [ ! "$SRC" -ef "$DEST" ]; then
  run rsync -a --exclude adapter.json --exclude __pycache__ "$SRC/adapters/" "$DEST/adapters/"                       # adapter code: always updated
  run rsync -a --ignore-existing --include '*/' --include adapter.json --exclude '*' "$SRC/adapters/" "$DEST/adapters/"  # manifests: only if new
  run rsync -a --delete --exclude .build "$SRC/LocalHarnessApp/" "$DEST/LocalHarnessApp/"
fi
run chmod +x "$DEST/adapters/mac-operator/run.sh"
[ -e "$DEST/.env" ] || { run touch "$DEST/.env"; run chmod 600 "$DEST/.env"; }

say "4/8 Python venv + config"
[ -x "$DEST/.venv/bin/python" ] || run "$PY" -m venv "$DEST/.venv"
run "$DEST/.venv/bin/pip" install -q --upgrade pip
run "$DEST/.venv/bin/pip" install -q -r "$DEST/requirements.txt"
[ -f "$DEST/harness.config.json" ] || run sh -c "cd '$DEST' && '$DEST/.venv/bin/python' generate_config.py"
if [ -n "${HARNESS_MODEL:-}" ] && ! grep -q '^LLM_MODEL=' "$DEST/.env" 2>/dev/null; then run sh -c "echo 'LLM_MODEL=$HARNESS_MODEL' >> '$DEST/.env'"; fi

say "5/8 Pull local models (one-time download)"
if [ "${SKIP_PULL:-0}" != 1 ] && [ "$DRY" != 1 ]; then
  for i in $(seq 1 30); do curl -fs http://127.0.0.1:11434/api/tags >/dev/null && break; sleep 1; done
  MODEL="${HARNESS_MODEL:-$(grep '^LLM_MODEL=' "$DEST/.env" 2>/dev/null | cut -d= -f2)}"
  [ -n "$MODEL" ] || MODEL="$("$DEST/.venv/bin/python" -c 'import json,re,sys;m=json.load(open(sys.argv[1]))["config"]["model"];print(re.sub(r"^\$\{[A-Z_]+:-(.*)\}$",r"\1",m))' "$DEST/adapters/ollama/adapter.json")"
  ollama pull "$MODEL"
  ollama pull nomic-embed-text
else echo "+ ollama pull <model> && ollama pull nomic-embed-text (skipped)"; fi

bundle() {  # bundle <app path> <executable> <bundle id> <name> <extra plist keys>
  run mkdir -p "$1/Contents/MacOS"
  run cp "$BIN/$2" "$1/Contents/MacOS/$2"
  if [ "$DRY" != 1 ]; then cat > "$1/Contents/Info.plist" <<INFO
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>$4</string><key>CFBundleDisplayName</key><string>$4</string>
  <key>CFBundleIdentifier</key><string>$3</string><key>CFBundleExecutable</key><string>$2</string>
  <key>CFBundlePackageType</key><string>APPL</string><key>CFBundleShortVersionString</key><string>1.0</string><key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string><key>NSHighResolutionCapable</key><true/>
  <key>LSEnvironment</key><dict><key>HARNESS_HOME</key><string>$DEST</string></dict>
  $5
</dict></plist>
INFO
  fi
  run codesign --force --sign - "$1"     # ad-hoc signature for a locally built app
}

say "6/8 Build Swift products (swift build -c release)"
if [ "${SKIP_APP:-0}" != 1 ]; then
  if [ "$DRY" = 1 ] || xcrun --find swift >/dev/null 2>&1; then
    run sh -c "cd '$DEST/LocalHarnessApp' && xcrun swift build -c release"
    BIN="$DEST/LocalHarnessApp/.build/release"
    [ "$DRY" = 1 ] || BIN="$(cd "$DEST/LocalHarnessApp" && xcrun swift build -c release --show-bin-path)"
    run mkdir -p "$HOME/Applications"
    for b in harness-cli goal-progress-adapter mac-operator-adapter; do run cp "$BIN/$b" "$DEST/bin/$b"; done
    bundle "$APP" LocalHarness com.dain.localharness.app "Local Harness" ""
    bundle "$OPAPP" mac-operator-adapter com.dain.localharness.operator "Local Harness Operator" \
      "<key>LSUIElement</key><true/><key>NSAppleEventsUsageDescription</key><string>Local Harness Operator runs approved actions in your apps.</string>"
  else
    echo "BLOCKED: no Swift toolchain (install Xcode from the App Store, then re-run). Backend still installs; Swift adapters stay unloaded."
  fi
fi

say "7/8 Backend launchd agent ($LABEL, 127.0.0.1:$PORT)"
if [ "$DRY" != 1 ]; then
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$DEST/.venv/bin/python</string><string>$DEST/app.py</string><string>serve</string></array>
  <key>EnvironmentVariables</key><dict><key>HARNESS_HOME</key><string>$DEST</string><key>PATH</key><string>$DEST/.venv/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string></dict>
  <key>WorkingDirectory</key><string>$DEST</string>
  <key>RunAtLoad</key><true/><key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$DEST/logs/harness.log</string><key>StandardErrorPath</key><string>$DEST/logs/harness.log</string>
</dict></plist>
PLIST
fi
run launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
run launchctl bootstrap "gui/$(id -u)" "$PLIST"

say "8/8 Verify"
if [ "$DRY" != 1 ]; then
  for i in $(seq 1 30); do curl -fs "http://127.0.0.1:$PORT/api/health" >/dev/null && break; sleep 1; done
  curl -fs "http://127.0.0.1:$PORT/api/health" && echo
  if [ -x "$DEST/bin/harness-cli" ]; then HARNESS_HOME="$DEST" "$DEST/bin/harness-cli" status || true; HARNESS_HOME="$DEST" "$DEST/bin/harness-cli" adapters || true; fi
  echo "Listening sockets (expect 127.0.0.1 only):"; lsof -nP -iTCP:$PORT -sTCP:LISTEN || true
  [ -d "$APP" ] && open "$APP" || true
fi
cat <<DONE

Local Harness installed. Monitor: $APP · API: http://127.0.0.1:$PORT · state: $DEST/state.json · log: $DEST/events.jsonl
mac-operator: macOS only lets you grant these, once, to "Local Harness Operator" (System Settings > Privacy & Security):
  Accessibility (needed for the AX method + CGEvent clicks) · Screen Recording (OCR fallback) · Automation prompts appear on first AppleScript use.
  Until granted, mac-operator records each method as failed in state and the request reports BLOCKED/FAILED with that reason.
DONE
[ "$DRY" = 1 ] || [ ! -d "$OPAPP" ] || open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility" || true
