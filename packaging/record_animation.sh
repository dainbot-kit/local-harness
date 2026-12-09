#!/bin/bash
# Launches the app from a built DMG on a macOS CI runner, drives the backend through states (packaging/drive_demo.py) and films the screen.
# Usage: packaging/record_animation.sh <LocalHarness.dmg> <outdir>
# Output: <outdir>/animations.mp4 (H.264), <outdir>/still-*.png, <outdir>/diagnostics.txt. Only loopback traffic; nothing leaves the runner.
set -uo pipefail
DMG="$1"; OUT="$2"; ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SECS="${REC_SECONDS:-27}"
mkdir -p "$OUT/frames"; DIAG="$OUT/diagnostics.txt"; : > "$DIAG"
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

d "launch app"
open -n "$APP"
for i in $(seq 1 90); do [ -f "$HARNESS_HOME/.api_token" ] && curl -fs http://127.0.0.1:8767/api/state >/dev/null && break; sleep 1; done
curl -fs http://127.0.0.1:8767/api/state >/dev/null && echo "backend up after ${i}s" | tee -a "$DIAG" || { echo "BACKEND NOT UP" | tee -a "$DIAG"; tail -n 30 "$HARNESS_HOME/logs/"*.log >> "$DIAG" 2>&1; exit 1; }
osascript -e 'tell application "Local Harness" to activate' 2>&1 | tee -a "$DIAG" || true
sleep 4
screencapture -x "$OUT/still-00-before.png"

d "record ${SECS}s while driving states"
python3 "$ROOT/packaging/drive_demo.py" --total $((SECS - 1)) > "$OUT/drive.log" 2>&1 &
DRV=$!
START=$(date +%s.%N); n=0
while :; do
  now=$(date +%s.%N); el=$(echo "$now - $START" | bc)
  (( $(echo "$el >= $SECS" | bc) )) && break
  screencapture -x -C -t jpg "$OUT/frames/f$(printf %05d $n).jpg"; n=$((n+1))
  # keep a few full-quality stills at known moments
  for t in 7 15 21 26; do [ "$(printf %.0f "$el")" = "$t" ] && [ ! -f "$OUT/still-t$t.jpg" ] && cp "$OUT/frames/f$(printf %05d $((n-1))).jpg" "$OUT/still-t$t.jpg"; done
done
END=$(date +%s.%N); wait $DRV 2>/dev/null
FPS=$(echo "scale=3; $n / ($END - $START)" | bc); echo "captured $n frames over $(echo "$END - $START" | bc)s = $FPS fps" | tee -a "$DIAG"
ffmpeg -y -loglevel error -framerate "$FPS" -i "$OUT/frames/f%05d.jpg" -vf "scale=trunc(iw/2)*2:trunc(ih/2)*2" -c:v libx264 -pix_fmt yuv420p -crf 23 -r 10 "$OUT/animations.mp4"
ffprobe -v error -show_entries format=duration,size -of compact "$OUT/animations.mp4" | tee -a "$DIAG"
cat "$OUT/drive.log" | tee -a "$DIAG"
d "app log"; tail -n 20 "$HARNESS_HOME/logs/app-bootstrap.log" >> "$DIAG" 2>&1
pkill -f "Local Harness.app/Contents/MacOS/LocalHarness" || true
