#!/bin/bash
# Stops the Local Harness backend agent and removes both app bundles. Keeps ~/LocalHarness (state, events, adapters, data) and Ollama models.
set -eu
LABEL="com.dain.localharness"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
rm -rf "$HOME/Applications/Local Harness.app" "$HOME/Applications/Local Harness Operator.app"
echo "Local Harness service and apps removed. Data kept in ${HARNESS_HOME:-$HOME/LocalHarness}."
