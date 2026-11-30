import os, sys, time
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "_lib"))
from lh import list_tools, call_tool, mut, now

class Adapter:
    def __init__(self, manifest, core):
        self.id, self.cfg, self.core, self.last_check = manifest["id"], manifest["config"], core, 0.0

    def react(self, change, state):
        out = []
        if "core.started" in change["keys"] or ("tick" in change["keys"] and time.time() - self.last_check > self.cfg["check_every_s"]):
            self.last_check = time.time()
            for name, spec in self.cfg["servers"].items():
                if not spec.get("enabled"):
                    new = {"enabled": False, "status": "disabled", "tools": [], "tool_schemas": [], "error": None}
                else:
                    try:
                        ts = list_tools(spec)
                        new = {"enabled": True, "status": "ok", "tools": sorted(t["name"] for t in ts), "tool_schemas": ts, "error": None}
                    except Exception as e:
                        new = {"enabled": True, "status": "error", "tools": [], "tool_schemas": [], "error": f"{type(e).__name__}: {e}"[:300]}
                cur = state.get("mcp", {}).get(name, {})
                if any(cur.get(k) != v for k, v in new.items()):
                    out.append(mut("set", f"mcp.{name}", {**new, "checked_at": now(), "adapter": self.id}, "mcp.status", server=name, status=new["status"]))
        for tid, tc in state.get("tool_calls", {}).items():
            spec = self.cfg["servers"].get(tc.get("server"))
            if tc.get("status") not in ("queued", "approved") or not spec or not spec.get("enabled"):
                continue
            self.core.mutate(self.id, [mut("set", f"tool_calls.{tid}.status", "running", "tool.running", request_id=tc.get("request_id"), tool=f"{tc['server']}__{tc['tool']}")])
            try:
                r = call_tool(spec, tc["tool"], tc.get("arguments") or {}); ok, text = not r["is_error"], r["text"]
            except Exception as e:
                ok, text = False, f"ERROR {type(e).__name__}: {e}"
            out.append(mut("merge", f"tool_calls.{tid}", {"status": "done" if ok else "failed", "result": text[:4000], "finished_at": now()},
                           "tool.done" if ok else "tool.failed", request_id=tc.get("request_id"), tool=f"{tc['server']}__{tc['tool']}", result=text[:200]))
        return out
