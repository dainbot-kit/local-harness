#!/bin/bash
# Bridges the core's stdin/stdout to the operator. On macOS the binary runs as "Local Harness Operator.app" via
# LaunchServices (`open --stdin/--stdout` with FIFOs) so macOS attributes Accessibility + Screen Recording to that app,
# not to python/launchd. Elsewhere (or if the app is missing) the plain binary is used.
set -u
CFG="${ADAPTER_CONFIG:-{\}}"
APP="$(printf '%s' "$CFG" | /usr/bin/python3 -c 'import json,sys;print(json.load(sys.stdin).get("app_bundle",""))' 2>/dev/null)"
BIN="$(printf '%s' "$CFG" | /usr/bin/python3 -c 'import json,sys;print(json.load(sys.stdin).get("binary_fallback",""))' 2>/dev/null)"
if [ "$(uname -s)" = Darwin ] && [ -d "$APP" ]; then
  D="$(mktemp -d)"; mkfifo "$D/in" "$D/out"
  trap 'kill $OPEN_PID $CAT_PID 2>/dev/null; rm -rf "$D"' EXIT
  /usr/bin/open -W -n -a "$APP" --stdin "$D/in" --stdout "$D/out" --env "ADAPTER_CONFIG=$CFG" & OPEN_PID=$!
  cat > "$D/in" & CAT_PID=$!
  cat "$D/out"
else
  exec "$BIN"
fi
