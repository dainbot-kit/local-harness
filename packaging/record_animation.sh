#!/bin/bash
# Launches the app from a built DMG on a macOS CI runner, drives the backend through states (packaging/drive_demo.py) and films the screen.
# Usage: packaging/record_animation.sh <LocalHarness.dmg> <outdir>
# Output: <outdir>/animations.mp4 (H.264), <outdir>/still-*.png, <outdir>/diagnostics.txt. Only loopback traffic; nothing leaves the runner.
set -uo pipefail
DMG="$1"; OUT="$2"; ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SECS="${REC_SECONDS:-27}"
mkdir -p "$OUT"; DIAG="$OUT/diagnostics.txt"; : > "$DIAG"
d() { echo "== $*" | tee -a "$DIAG"; }
export HARNESS_HOME="$HOME/LocalHarness"

d "runner"; sw_vers 2>&1 | tee -a "$DIAG"; uname -m | tee -a "$DIAG"
system_profiler SPDisplaysDataType 2>&1 | grep -iE "resolution|display type|main display" | tee -a "$DIAG" || true
command -v ffmpeg >/dev/null || brew install ffmpeg >> "$DIAG" 2>&1
ffmpeg -version | head -1 | tee -a "$DIAG"

d "mount + install from the DMG"
MNT="$RUNNER_TEMP/lhmnt"; mkdir -p "$MNT"; hdiutil attach -nobrowse -readonly -mountpoint "$MNT" "$DMG" >> "$DIAG" 2>&1
APPDIR="$HOME/Applications"; mkdir -p "$APPDIR"; rm -rf "$APPDIR/Local Harness.app"; cp -R "$MNT/Local Harness.app" "$APPDIR/"
hdiutil detach "$MNT" >> "$DIAG" 2>&1 || true
APP="$APPDIR/Local Harness.app"
lipo -info "$APP/Contents/MacOS/LocalHarness" | tee -a "$DIAG"

d "native screen recording probe (screencapture -v, 4s)"
screencapture -x "$OUT/probe.png" 2>&1 | tee -a "$DIAG"; ls -l "$OUT/probe.png" | tee -a "$DIAG"
(screencapture -v -V 4 "$OUT/probe.mov" 2>&1 | tee -a "$DIAG") || true
ls -l "$OUT/probe.mov" 2>&1 | tee -a "$DIAG"; ffprobe -v error -show_entries stream=codec_name,width,height,nb_frames -of compact "$OUT/probe.mov" 2>&1 | tee -a "$DIAG"

d "prepare demo home (demo-only: the 4 sample goals are not turned into requests, so the feed shows just the demo)"
mkdir -p "$HARNESS_HOME"; cp -R "$APP/Contents/Resources/harness/." "$HARNESS_HOME/"
python3 - "$HARNESS_HOME/adapters/verified-action-agent/adapter.json" <<'PY'
import json, sys
p = sys.argv[1]; m = json.load(open(p)); m["config"]["seed_requests_on_first_start"] = False; json.dump(m, open(p, "w"), indent=2)
PY
d "launch app"
open -n "$APP"
for i in $(seq 1 90); do [ -f "$HARNESS_HOME/.api_token" ] && curl -fs http://127.0.0.1:8767/api/state >/dev/null && break; sleep 1; done
curl -fs http://127.0.0.1:8767/api/state >/dev/null && echo "backend up after ${i}s" | tee -a "$DIAG" || { echo "BACKEND NOT UP" | tee -a "$DIAG"; tail -n 30 "$HARNESS_HOME/logs/"*.log >> "$DIAG" 2>&1; exit 1; }
osascript -e 'tell application "Local Harness" to activate' 2>&1 | tee -a "$DIAG" || true
sleep 5
screencapture -x "$OUT/still-00-before.png"

d "record ${SECS}s with screencapture -v while driving states"
python3 "$ROOT/packaging/drive_demo.py" --total $((SECS - 1)) > "$OUT/drive.log" 2>&1 &
DRV=$!
screencapture -v -V "$SECS" "$OUT/screen.mov" 2>&1 | tee -a "$DIAG" &
REC=$!
# full-quality stills at known moments of the driver timeline (driver starts at t=0)
T0=$(date +%s)
for t in 6 12 17 22 26; do
  while [ $(( $(date +%s) - T0 )) -lt $t ]; do sleep 0.2; done
  screencapture -x "$OUT/still-t$(printf %02d $t).png"
done
wait $REC 2>/dev/null; wait $DRV 2>/dev/null
ffprobe -v error -show_entries stream=codec_name,width,height,nb_frames -of compact "$OUT/screen.mov" | tee -a "$DIAG"
ffmpeg -y -loglevel error -i "$OUT/screen.mov" -an -c:v libx264 -pix_fmt yuv420p -crf 23 -r 30 -vf "scale=trunc(iw/2)*2:trunc(ih/2)*2" "$OUT/animations.mp4"
ffprobe -v error -show_entries format=duration,size -of compact "$OUT/animations.mp4" | tee -a "$DIAG"
cat "$OUT/drive.log" | tee -a "$DIAG"
d "app log"; tail -n 20 "$HARNESS_HOME/logs/app-bootstrap.log" >> "$DIAG" 2>&1
pkill -f "Local Harness.app/Contents/MacOS/LocalHarness" || true
