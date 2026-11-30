#!/usr/bin/env python3
"""Local Harness. The core (kernel.py + state.py) only stores state, reacts to changes and logs events; adapters do the rest.
  app.py serve                       start the core; adapters in adapters/ are discovered and hot-loaded (launchd runs this)
  app.py submit "<goal>" [--primitive P] [--goal-id ID]    add a READY request (core API, actor "cli")
  app.py approve|deny <tool_call_id>                        decide a held tool call (core API, actor "cli")
  app.py reindex | state | events [after] | adapters | token"""
import json, os, sys
HERE = os.path.dirname(os.path.abspath(__file__))
os.environ.setdefault("HARNESS_HOME", HERE)
H = os.environ["HARNESS_HOME"]
sys.path.insert(0, HERE); sys.path.insert(0, os.path.join(HERE, "adapters", "_lib"))

def load_env():
    p = os.path.join(H, ".env")
    if os.path.exists(p):
        for line in open(p):
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1); os.environ.setdefault(k.strip(), v.strip().strip('"'))

def main():
    load_env()
    from kernel import Kernel, Core
    from state import now
    a = sys.argv[1:] or ["serve"]
    opt = lambda k, d=None: a[a.index(k) + 1] if k in a else d
    cfg = json.load(open(os.path.join(H, "harness.config.json")))
    if a[0] == "serve":
        Kernel(H, cfg["core"]["tick_s"], cfg["core"]["poll_s"]).run()
        return
    core = Core(H)
    if a[0] == "submit":
        from lh import new_request
        r = new_request(a[1], opt("--primitive", "DECIDE NEXT"), opt("--goal-id"), "cli")
        print(json.dumps(core.mutate("cli", [{"op": "set", "path": f"requests.{r['id']}", "value": r}], "request.created"), indent=1))
    elif a[0] in ("approve", "deny"):
        tc = core.read()["tool_calls"].get(a[1])
        if not tc or tc["status"] != "needs_approval":
            sys.exit(f"tool call {a[1]} is not waiting for approval")
        s = "approved" if a[0] == "approve" else "denied"
        print(json.dumps(core.mutate("cli", [{"op": "set", "path": f"tool_calls.{a[1]}.status", "value": s}, {"op": "set", "path": f"tool_calls.{a[1]}.decided_at", "value": now()},
                                             {"op": "set", "path": f"tool_calls.{a[1]}.decided_by", "value": "Dain via cli"}], f"approval.{s}"), indent=1))
    elif a[0] == "reindex":
        print(json.dumps(core.mutate("cli", [{"op": "merge", "path": "index", "value": {"status": "requested"}}], "index.requested"), indent=1))
    elif a[0] == "state":
        print(json.dumps(core.read(), indent=1))
    elif a[0] == "events":
        for ev in core.events(int(a[1]) if len(a) > 1 else 0, 100000):
            print(json.dumps(ev))
    elif a[0] == "adapters":
        print(json.dumps(core.read().get("adapters", {}), indent=1))
    elif a[0] == "token":
        p = os.path.join(H, ".api_token"); print(open(p).read().strip() if os.path.exists(p) else "no token yet (start the backend once)")
    else:
        sys.exit(__doc__)

if __name__ == "__main__":
    main()
