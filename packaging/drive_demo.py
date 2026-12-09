#!/usr/bin/env python3
"""Drives a RUNNING Local Harness backend through idle -> working -> waiting (approval card) -> working -> idle -> offline so the
monitor UI animations can be filmed. Uses only the public pieces: Core.mutate (same path as `app.py submit/approve`) for demo records,
and the local HTTP API (127.0.0.1:8767, bearer token from $HARNESS_HOME/.api_token) for the approval click.
Only touches records named demo-*. Usage: HARNESS_HOME=~/LocalHarness python3 packaging/drive_demo.py [--total 28] [--no-kill]"""
import json, os, signal, subprocess, sys, time, urllib.request
H = os.environ["HARNESS_HOME"]
sys.path.insert(0, H); sys.path.insert(0, os.path.join(H, "adapters", "_lib"))
from kernel import Core
from state import now
from lh import new_request
API = "http://127.0.0.1:8767"
core = Core(H)
tok = open(os.path.join(H, ".api_token")).read().strip()

def mutate(muts, ev):
    core.mutate("cli", muts, ev)
def S(p, v, **data):
    m = {"op": "set", "path": p, "value": v}
    if data: m["data"] = data
    return m
def M(p, v): return {"op": "merge", "path": p, "value": v}
def log(m): print(f"[{time.strftime('%H:%M:%S')}] {m}", flush=True)
def post(path):
    r = urllib.request.Request(API + path, method="POST", data=b"{}", headers={"Authorization": "Bearer " + tok, "X-Client": "LocalHarnessMonitor", "Content-Type": "application/json"})
    return urllib.request.urlopen(r, timeout=10).status

t0 = time.time(); total = float(sys.argv[sys.argv.index("--total") + 1]) if "--total" in sys.argv else 28
def at(sec): 
    d = t0 + sec - time.time()
    if d > 0: time.sleep(d)

log("phase idle (nothing to do)")
at(3)
req = new_request("Tidy the demo folder and report what changed", "DECIDE NEXT", None, "drive_demo", rid="demo-1")
req["status"] = "RUNNING"   # created already running: the agent adapter only auto-starts READY requests, so it won't try to call a model
mutate([S("requests.demo-1", req)], "request.running"); log("phase working: demo request RUNNING")
at(8)
for i, (tool, res) in enumerate([("files__list_dir", "12 entries"), ("files__read_file", "notes.txt (1.2 KB)"), ("files__search", "3 matches")]):
    tid = f"demo-t{i}"
    mutate([S(f"tool_calls.{tid}", {"id": tid, "request_id": "demo-1", "call_id": tid, "server": tool.split("__")[0], "tool": tool.split("__")[1], "arguments": {}, "status": "done",
                                    "reason": "demo", "requested_at": now(), "decided_at": None, "decided_by": None, "result": res, "finished_at": now()}, tool=tool, request_id="demo-1", result=res)], "tool.done")
    log(f"tool.done {tool}"); at(8 + 1.6 * (i + 1))
at(14)
tid = "demo-approve"
mutate([S(f"tool_calls.{tid}", {"id": tid, "request_id": "demo-1", "call_id": tid, "server": "files", "tool": "delete_file", "arguments": {"path": "~/demo/old-draft.txt"}, "status": "needs_approval",
                                "reason": "Demo: the agent wants to delete one file and asks first", "requested_at": now(), "decided_at": None, "decided_by": None, "result": None}, tool="files__delete_file", arguments={"path": "~/demo/old-draft.txt"}, request_id="demo-1")],
       "approval.requested"); log("phase waiting: approval card shown")
at(19)
log("approve via HTTP API: %s" % post(f"/api/approvals/{tid}/approve"))
at(21)
mutate([{"op": "merge", "path": f"tool_calls.{tid}", "value": {"status": "done", "result": "deleted (demo)", "finished_at": now()}, "data": {"tool": "files__delete_file", "result": "deleted (demo)", "request_id": "demo-1"}}], "tool.done"); log("tool.done after approval")
mutate([{"op": "merge", "path": "requests.demo-1", "value": {"status": "DONE", "actual_result": "Demo finished", "updated_at": now()}, "data": {"status": "DONE", "request_id": "demo-1"}}], "request.finished"); log("phase idle again: request DONE")
at(24)
if "--no-kill" not in sys.argv:
    subprocess.run(["pkill", "-f", "app.py serve"]); log("phase offline: backend stopped")
at(total)
log("driver finished")
