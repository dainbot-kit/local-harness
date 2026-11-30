"""STATE IS TRUTH. One canonical store (state.json) + append-only audit log (events.jsonl).
Every mutation goes through Store.update(): file lock -> read -> mutate -> revision+1 -> atomic write -> append event."""
import copy, fcntl, json, os, re, time
from contextlib import contextmanager

def now(): return time.strftime("%Y-%m-%dT%H:%M:%S%z")

_VAR = re.compile(r"\$\{([A-Z0-9_]+)(?::-([^}]*))?\}")
def expand_env(v):
    """${VAR} / ${VAR:-default} expansion for manifests and config (secrets stay in .env, never in files)."""
    if isinstance(v, str):
        return _VAR.sub(lambda m: os.environ.get(m.group(1)) or (m.group(2) or ""), v)
    if isinstance(v, list):
        return [expand_env(x) for x in v]
    if isinstance(v, dict):
        return {k: expand_env(x) for k, x in v.items()}
    return v

def empty_state():
    """Core owns only core/adapters/revision; every other top-level key belongs to adapters (see state.schema.json)."""
    return {"schema_version": 2, "revision": 0, "updated_at": now(), "core": {"status": "stopped", "watch_mode": "polling"}, "adapters": {},
            "agent": {"status": "offline", "headline": "Not started", "current_request": None},
            "goals": [], "requests": {}, "conversations": {}, "llm_calls": {}, "tool_calls": {}, "mcp": {}, "notifications": [],
            "index": {"status": "never", "files_total": 0, "embeddings": False, "roots": [], "last_run_at": None, "error": None}}

class Store:
    def __init__(self, home):
        self.home = home
        self.path = os.path.join(home, "state.json")
        self.events = os.path.join(home, "events.jsonl")
        self.lockfile = os.path.join(home, ".state.lock")
        os.makedirs(home, exist_ok=True)
        if not os.path.exists(self.path):
            with self._lock():
                if not os.path.exists(self.path):
                    self._write(empty_state())

    @contextmanager
    def _lock(self):
        with open(self.lockfile, "a") as f:
            fcntl.flock(f, fcntl.LOCK_EX)
            try:
                yield
            finally:
                fcntl.flock(f, fcntl.LOCK_UN)

    def _write(self, st):
        tmp = self.path + ".tmp"
        with open(tmp, "w") as f:
            json.dump(st, f, indent=1, default=str); f.flush(); os.fsync(f.fileno())
        os.replace(tmp, self.path)

    def read(self):
        with open(self.path) as f:
            return json.load(f)

    def update(self, event_type, actor, fn, data=None):
        """fn(state) mutates in place and may return extra event data. Returns (new_state, event)."""
        with self._lock():
            st = self.read()
            before = copy.deepcopy(st)
            extra = fn(st)
            if st == before and not data and not extra:
                return st, None   # no-op: no revision bump, no event
            st["revision"] = before["revision"] + 1
            st["updated_at"] = now()
            self._write(st)
            ev = {"seq": st["revision"], "ts": st["updated_at"], "type": event_type, "actor": actor, "data": {**(data or {}), **(extra or {})}}
            with open(self.events, "a") as f:
                f.write(json.dumps(ev, default=str) + "\n"); f.flush(); os.fsync(f.fileno())
            return st, ev

    def events_after(self, seq=0, limit=200):
        out = []
        if os.path.exists(self.events):
            with open(self.events) as f:
                for line in f:
                    try:
                        ev = json.loads(line)
                    except ValueError:
                        continue
                    if ev["seq"] > seq:
                        out.append(ev)
        return out[-limit:]

    def wait_for_change(self, since_rev, timeout=25.0):
        """Long-poll helper for the API: returns state once revision > since_rev, or after timeout."""
        end = time.time() + timeout
        while time.time() < end:
            st = self.read()
            if st["revision"] > since_rev:
                return st
            time.sleep(0.3)
        return self.read()
