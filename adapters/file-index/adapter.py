import os, sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "_lib"))
from lh import build_index, mut, now

class Adapter:
    def __init__(self, manifest, core):
        self.id, self.cfg, self.core = manifest["id"], manifest["config"], core

    def react(self, change, state):
        if state.get("index", {}).get("status") not in ("never", "requested"):
            return []
        self.core.mutate(self.id, [mut("merge", "index", {"status": "running", "roots": self.cfg["roots"]}, "index.running")])
        try:
            r = build_index(self.cfg, self.cfg["embeddings"], self.cfg["db"])
            return [mut("merge", "index", {"status": "ok", "files_total": r["files_total"], "embeddings": r["embeddings"], "seconds": r["seconds"], "last_run_at": now(), "error": None}, "index.ok", **r)]
        except Exception as e:
            return [mut("merge", "index", {"status": "error", "error": f"{type(e).__name__}: {e}"[:300], "last_run_at": now()}, "index.error")]
