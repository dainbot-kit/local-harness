#!/usr/bin/env python3
"""Generate configuration from inventory.json:
  harness.config.json                          core settings only (the core is closed; everything else is an adapter)
  adapters/ollama/adapter.json  config.model   qwen3.8:27b on >=48 GB RAM (Mac Studio), else qwen3.5:9b (MacBook Air)
  adapters/verified-action-agent/adapter.json  goals + rules from the Intent-to-Action harness
Re-run any time: python3 generate_config.py [--ram-gb N]. No secrets are written."""
import json, os, subprocess, sys
HERE = os.path.dirname(os.path.abspath(__file__))

def ram_gb():
    if "--ram-gb" in sys.argv:
        return int(sys.argv[sys.argv.index("--ram-gb") + 1])
    try:
        return int(subprocess.check_output(["sysctl", "-n", "hw.memsize"]).decode()) // 2**30
    except Exception:
        return os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES") // 2**30

def patch(adapter, fn):
    p = os.path.join(HERE, "adapters", adapter, "adapter.json"); m = json.load(open(p)); fn(m["config"])
    json.dump(m, open(p, "w"), indent=2); open(p, "a").write("\n")

def main():
    inv = json.load(open(os.path.join(HERE, "inventory.json")))
    spec = next(s for s in inv["harness_specs"] if s["id"] == "intent-action-harness")
    gb = ram_gb(); model = "qwen3.8:27b" if gb >= 48 else "qwen3.5:9b"
    cfg = {"name": "Local Harness", "core": {"tick_s": 5, "poll_s": 1.0, "adapters_dir": "adapters", "state_file": "state.json", "event_log": "events.jsonl", "schema": "state.schema.json"},
           "api_url": "http://127.0.0.1:8767", "source_inventory": "inventory.json"}
    json.dump(cfg, open(os.path.join(HERE, "harness.config.json"), "w"), indent=2)
    def m(c): c["model"] = "${LLM_MODEL:-%s}" % model; c["num_ctx"] = 32768 if gb >= 48 else 16384
    patch("ollama", m)
    def a(c):
        c["goals"] = [{"id": t["name"].lower().replace(" ", "-"), "name": t["name"], "goal": t["goal"]} for t in spec["project_tracks"]]
        c["rules"] = spec["rules"]
    patch("verified-action-agent", a)
    print(f"wrote harness.config.json; ollama model default {model} (RAM {gb} GB); {len(spec['project_tracks'])} goals")

if __name__ == "__main__":
    main()
