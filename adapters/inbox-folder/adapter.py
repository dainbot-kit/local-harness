import json, os, sys, uuid
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "_lib"))
from lh import mut, now, new_request

class Adapter:
    def __init__(self, manifest, core):
        self.id, self.dir, self.core = manifest["id"], manifest["config"]["dir"], core
        os.makedirs(self.dir, exist_ok=True)

    def react(self, change, state):
        out = []
        for f in sorted(os.listdir(self.dir)):
            if not f.endswith(".json"):
                continue
            p = os.path.join(self.dir, f)
            try:
                j = json.load(open(p))
                r = new_request(j["goal"], j.get("primitive", "DECIDE NEXT"), j.get("goal_id"), f"inbox:{f}", j.get("id") or uuid.uuid4().hex[:8],
                                current_state=j.get("current_state"), action=j.get("action"), expected_result=j.get("expected_result"))
                out.append(mut("set", f"requests.{r['id']}", r, "request.created", request_id=r["id"], goal=r["goal"][:200]))
                done = os.path.join(os.path.dirname(self.dir), "ingested"); os.makedirs(done, exist_ok=True); os.replace(p, os.path.join(done, f))
            except Exception as e:
                out.append(mut("append", "notifications", [{"at": now(), "level": "warning", "text": f"Rejected inbox file {f}: {e}"[:300]}], "inbox.rejected"))
                os.replace(p, p + ".rejected")
        return out
