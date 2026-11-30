#!/usr/bin/env python3
"""Builds local-harness-oneshot.sh: one paste-into-Terminal script with every file embedded as a heredoc."""
import os, glob
HERE = os.path.dirname(os.path.abspath(__file__))
files = ["kernel.py", "state.py", "app.py", "generate_config.py", "state.schema.json", "inventory.json", "requirements.txt",
         "README.md", "install.sh", "uninstall.sh", "tests/test_harness.py", "LocalHarnessApp/Package.swift", "LocalHarnessApp/Package.resolved"]
files += sorted(os.path.relpath(p, HERE) for p in glob.glob(os.path.join(HERE, "adapters", "**", "*"), recursive=True)
                if os.path.isfile(p) and "__pycache__" not in p)
files += sorted(os.path.relpath(p, HERE) for p in glob.glob(os.path.join(HERE, "LocalHarnessApp", "ios", "*.swift")))
files += sorted(os.path.relpath(p, HERE) for p in glob.glob(os.path.join(HERE, "LocalHarnessApp", "Sources", "**", "*.swift"), recursive=True))
files += sorted(os.path.relpath(p, HERE) for p in glob.glob(os.path.join(HERE, "LocalHarnessApp", "Tests", "**", "*.swift"), recursive=True))
out = ["#!/bin/bash", "# Local Harness one-shot installer: writes the project to ~/LocalHarness-src and runs install.sh.",
       "# Paste the whole thing into Terminal on the Mac. Safe to re-run.", "set -euo pipefail", 'S="$HOME/LocalHarness-src"', 'mkdir -p "$S"']
for i, f in enumerate(files):
    body = open(os.path.join(HERE, f)).read()
    tag = f"__LH_EOF_{i}__"
    assert tag not in body
    out += [f'mkdir -p "$S/{os.path.dirname(f) or "."}"', f"cat > \"$S/{f}\" <<'{tag}'", body.rstrip("\n"), tag]
out += ['chmod +x "$S/install.sh" "$S/uninstall.sh" "$S/adapters/mac-operator/run.sh"', 'bash "$S/install.sh"']
open(os.path.join(HERE, "local-harness-oneshot.sh"), "w").write("\n".join(out) + "\n")
print(f"local-harness-oneshot.sh: {len(files)} files")
