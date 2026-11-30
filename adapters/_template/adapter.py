"""Adapter template. The core calls react(change, state) on a dedicated thread whenever a subscribed state key changes.
change = {"keys": ["requests.ab12.status"], "revision": 42, "events": ["request.created"]}   ("core.started" and "tick" are synthetic keys)
Return a list of mutations; the core checks them against "writes" in adapter.json, applies them atomically and logs ONE event.
Use self.core.mutate(self.id, [...], "event.type") for intermediate progress. Never write state.json yourself."""

def mut(op, path, value=None, event=None, **data):
    m = {"op": op, "path": path, "value": value}
    if event: m["event"] = event
    if data: m["data"] = data
    return m

class Adapter:
    def __init__(self, manifest, core):
        self.id, self.cfg, self.core = manifest["id"], manifest["config"], core

    def start(self):            # optional: long-running services (servers, watchers)
        pass

    def stop(self):             # optional: called on unload / hot reload / shutdown
        pass

    def react(self, change, state):
        done = [k.split(".")[1] for k in change["keys"] if k.startswith("requests.") and state["requests"].get(k.split(".")[1], {}).get("status") == "DONE"]
        return [mut("append", "notifications", [{"text": f"{rid} is done"} for rid in done], "my-adapter.noticed")] if done else []
