import os, sys, time
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "_lib"))
from lh import http_json, mut, now

class Adapter:
    def __init__(self, manifest, core):
        self.id, self.cfg, self.core, self.last_health = manifest["id"], manifest["config"], core, 0.0

    def react(self, change, state):
        out = []
        if "core.started" in change["keys"] or ("tick" in change["keys"] and time.time() - self.last_health > self.cfg["health_every_s"]):
            self.last_health = time.time()
            try:
                http_json(self.cfg["base_url"].rstrip("/") + "/models", timeout=5); ok = True
            except Exception:
                ok = False
            cur = state.get("models", {}).get(self.id, {})
            if cur.get("reachable") != ok or cur.get("model") != self.cfg["model"]:
                out.append(mut("set", f"models.{self.id}", {"reachable": ok, "model": self.cfg["model"], "base_url": self.cfg["base_url"], "checked_at": now()}, "model.status"))
        for cid, call in state.get("llm_calls", {}).items():
            if call.get("status") != "pending" or call.get("provider", self.id) != self.id:
                continue
            self.core.mutate(self.id, [mut("set", f"llm_calls.{cid}.status", "running", "llm.running", request_id=call.get("request_id"))])
            conv = self.core.read()["conversations"].get(call["conversation"], {})
            body = {"model": self.cfg["model"], "messages": conv.get("messages", []), "temperature": 0.2, "options": {"num_ctx": self.cfg["num_ctx"]}}
            if call.get("tools"):
                body["tools"] = call["tools"]
            t0 = time.time()
            try:
                msg = http_json(self.cfg["base_url"].rstrip("/") + "/chat/completions", body, {"Authorization": "Bearer " + self.cfg["api_key"]})["choices"][0]["message"]
                out.append(mut("merge", f"llm_calls.{cid}", {"status": "done", "reply": {"content": msg.get("content") or "", "tool_calls": msg.get("tool_calls") or []},
                                                            "model": self.cfg["model"], "seconds": round(time.time() - t0, 1), "error": None}, "llm.done", request_id=call.get("request_id")))
            except Exception as e:
                out.append(mut("merge", f"llm_calls.{cid}", {"status": "error", "error": f"{type(e).__name__}: {e}"[:400]}, "llm.error", request_id=call.get("request_id")))
        return out
