"""step-timeline: derives an ordered, append-only step list per request from what the other adapters write."""
import json, os, sys, time
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "_lib"))
from lh import mut, now

TERMINAL = {"done", "failed"}
def norm(s):
    return {"pending": "pending", "queued": "pending", "needs_approval": "pending", "approved": "pending", "running": "running",
            "done": "done", "failed": "failed", "error": "failed", "denied": "failed", "DONE": "done", "FAILED": "failed"}.get(s, "pending")
def ms(a, b):  # fallback when the start was seen by a previous process
    try: return int((time.mktime(time.strptime(b[:19], "%Y-%m-%dT%H:%M:%S")) - time.mktime(time.strptime(a[:19], "%Y-%m-%dT%H:%M:%S"))) * 1000)
    except Exception: return None

class Adapter:
    def __init__(self, manifest, core):
        self.id, self.cfg, self.core, self.t0 = manifest["id"], manifest.get("config", {}), core, {}
    def clip(self, s): s = " ".join(str(s or "").split()); n = self.cfg.get("summary_chars", 160); return s if len(s) <= n else s[: n - 1] + "…"

    def dur(self, s, t):
        return int((time.time() - self.t0[s["ref"]]) * 1000) if s["ref"] in self.t0 else ms(s["started_at"], t)

    def observed(self, rid, st):
        """Current view of each step this request has, keyed by ref."""
        obs = []
        c = st.get("llm_calls", {}).get(rid)
        if c:
            rep = c.get("reply") or {}
            n = len(rep.get("tool_calls") or []) if isinstance(rep, dict) else 0
            summ = c.get("error") or (f"asked for {n} tool call(s)" if n else self.clip(rep.get("content") if isinstance(rep, dict) else rep))
            obs.append({"ref": f"llm:{rid}:{c.get('step', 0)}", "adapter": c.get("provider") or "model", "action": f"model step {c.get('step', 0) + 1}",
                        "method": c.get("model"), "raw": c.get("status"), "summary": summ if c.get("status") in ("done", "error") else ""})
        mcp = st.get("mcp", {})
        for tid, t in sorted(st.get("tool_calls", {}).items(), key=lambda kv: kv[1].get("requested_at") or ""):
            if t.get("request_id") != rid: continue
            raw = t.get("status")
            summ = "waiting for your approval" if raw == "needs_approval" else ("approved" if raw == "approved" else "denied by you" if raw == "denied" else self.clip(t.get("result")))
            obs.append({"ref": f"tool:{tid}", "adapter": (mcp.get(t.get("server")) or {}).get("adapter") or t.get("server"), "action": f"{t.get('server')}__{t.get('tool')}",
                        "method": t.get("method_used") or (f"approved by {t['decided_by']}" if t.get("decided_by") and raw != "denied" else None), "raw": raw, "summary": summ, "tool_call_id": tid})
        r = st.get("requests", {}).get(rid) or {}
        if r.get("status") in ("DONE", "FAILED"):
            obs.append({"ref": f"final:{rid}:{r.get('attempts', 0)}:{r.get('updated_at')}", "adapter": "verified-action-agent", "action": f"finish {r['status']}",
                        "method": "evidence gate", "raw": r["status"], "summary": self.clip(r.get("next_action") or r.get("actual_result"))})
        return obs

    def react(self, change, state):
        out, t = [], now()
        for rid in state.get("requests", {}):
            old = (state.get("steps") or {}).get(rid) or []
            steps = [dict(s) for s in old]; idx = {s["ref"]: i for i, s in enumerate(steps)}
            for o in self.observed(rid, state):
                status = norm(o["raw"])
                if o["ref"] not in idx:
                    if o["ref"].startswith("llm:"):   # coalesced past the end of the previous model step: close it
                        for s in steps:
                            if s["ref"].startswith(f"llm:{rid}:") and s["status"] not in TERMINAL: s.update(status="done", ended_at=t, duration_ms=self.dur(s, t))
                    steps.append({"seq": len(steps) + 1, "ref": o["ref"], "adapter": o["adapter"], "action": o["action"], "method": o["method"], "status": status,
                                  "started_at": t, "ended_at": t if status in TERMINAL else None, "duration_ms": 0 if status in TERMINAL else None, "summary": o["summary"],
                                  **({"tool_call_id": o["tool_call_id"]} if o.get("tool_call_id") else {})})
                    idx[o["ref"]] = len(steps) - 1; self.t0[o["ref"]] = time.time()
                else:
                    s = steps[idx[o["ref"]]]
                    if s["status"] in TERMINAL: continue
                    s.update(status=status, method=o["method"] or s.get("method"), summary=o["summary"] or s.get("summary"))
                    if status in TERMINAL: s.update(ended_at=t, duration_ms=self.dur(s, t))
            if steps != old:
                out.append(mut("set", f"steps.{rid}", steps, "steps.updated", request_id=rid, count=len(steps)))
        return out
