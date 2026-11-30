#!/bin/bash
# Local Harness one-shot installer: writes the project to ~/LocalHarness-src and runs install.sh.
# Paste the whole thing into Terminal on the Mac. Safe to re-run.
set -euo pipefail
S="$HOME/LocalHarness-src"
mkdir -p "$S"
mkdir -p "$S/."
cat > "$S/kernel.py" <<'__LH_EOF_0__'
"""Local Harness CORE (closed for modification): state store + reactive loop + event log. Nothing else.
Everything else is an adapter in adapters/<id>/adapter.json, discovered at startup and hot-(re)loaded.

Adapter contract (Python kind):   class Adapter: react(change, state) -> [mutation]   (+ optional start(core), stop())
Adapter contract (exec kind):     any executable; one JSON line in on stdin per change {"change":..., "state":...},
                                  one JSON line out on stdout {"mutations": [...]}  (see adapters/_template/README.md)
change   = {"keys": ["requests.ab12.status", ...], "revision": 42, "events": ["request.created"]}  (also "core.started", "tick")
mutation = {"op": "set"|"merge"|"append"|"delete", "path": "requests.ab12.status", "value": ..., "event": "request.running"}
Adapters only touch state through Core.mutate(), which enforces each manifest's "writes" globs and logs one event per batch."""
import copy, fnmatch, importlib.util, json, os, queue, subprocess, sys, threading, time, traceback
from state import Store, now, expand_env

MAX_DEPTH = 3

def diff_keys(a, b, prefix="", depth=0):
    """Dotted paths that differ between two states, down to depth 3 (e.g. requests.ab12.status)."""
    if depth >= MAX_DEPTH or not isinstance(a, dict) or not isinstance(b, dict):
        return [prefix] if a != b else []
    out = []
    for k in set(a) | set(b):
        p = f"{prefix}.{k}" if prefix else k
        if k not in a or k not in b:
            out.append(p)
            side = b if k in b else a   # added/removed subtree: also report its leaves so "x.*.status" globs fire
            if isinstance(side[k], dict) and depth + 1 < MAX_DEPTH:
                out.extend(diff_keys({}, side[k], p, depth + 1) if k in b else diff_keys(side[k], {}, p, depth + 1))
        elif a[k] != b[k]:
            out.extend(diff_keys(a[k], b[k], p, depth + 1))
    return out

def _walk(st, path, create=True):
    parts = path.split(".")
    cur = st
    for p in parts[:-1]:
        if p not in cur:
            if not create:
                return None, None
            cur[p] = {}
        cur = cur[p]
    return cur, parts[-1]

def apply_mutation(st, m):
    parent, key = _walk(st, m["path"], create=m["op"] != "delete")
    if parent is None:
        return
    op = m["op"]
    if op == "set":
        parent[key] = m["value"]
    elif op == "merge":
        parent.setdefault(key, {}).update(m["value"])
    elif op == "append":
        parent.setdefault(key, []).extend(m["value"] if isinstance(m["value"], list) else [m["value"]])
    elif op == "delete":
        parent.pop(key, None)
    else:
        raise ValueError(f"unknown op {op}")

class Core:
    """The only API adapters (and the CLI) get: read, events, wait, mutate."""
    def __init__(self, home):
        self.home = home
        self.store = Store(home)
        self.manifests = {}
        self.wake = threading.Event()

    def read(self):
        return self.store.read()

    def events(self, after=0, limit=200):
        return self.store.events_after(after, limit)

    def wait(self, since_rev, timeout=25.0):
        return self.store.wait_for_change(since_rev, timeout)

    def mutate(self, actor, mutations, event=None):
        if not mutations:
            return None
        allowed = self.manifests.get(actor, {}).get("writes", ["*"] if actor in ("core", "cli") else [])
        for m in mutations:
            if not any(fnmatch.fnmatchcase(m["path"], w) for w in allowed):
                raise PermissionError(f"adapter '{actor}' may not write {m['path']} (manifest writes: {allowed})")
        etype = event or next((m["event"] for m in mutations if m.get("event")), f"adapter.{actor}")
        data = {}
        for m in mutations:
            data.update(m.get("data") or {})
        def fn(st):
            for m in mutations:
                apply_mutation(st, m)
        paths = sorted({m["path"] for m in mutations})
        rid = next((p.split(".")[1] for p in paths if p.startswith("requests.") and p.count(".") >= 1), None)
        if rid and "request_id" not in data:
            data["request_id"] = rid
        _, ev = self.store.update(etype, actor, fn, {**data, "paths": paths[:20]})
        self.wake.set()
        return ev

# ---------------- adapter hosting ----------------
class PyAdapter:
    def __init__(self, manifest, path, core):
        spec = importlib.util.spec_from_file_location(f"adapter_{manifest['id'].replace('-', '_')}_{int(time.time()*1000)}", os.path.join(path, manifest["entry"]))
        mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
        self.obj = mod.Adapter(manifest, core)
    def start(self):
        if hasattr(self.obj, "start"):
            self.obj.start()
    def stop(self):
        if hasattr(self.obj, "stop"):
            self.obj.stop()
    def react(self, change, state):
        return self.obj.react(change, state) or []

class ExecAdapter:
    """Language-agnostic adapter: one long-running process, JSON lines over stdin/stdout."""
    def __init__(self, manifest, path, core):
        cmd = manifest["entry"] if isinstance(manifest["entry"], list) else [manifest["entry"]]
        cmd = [os.path.join(path, c) if i == 0 and not os.path.isabs(c) and os.path.exists(os.path.join(path, c)) else c for i, c in enumerate(expand_env(cmd))]
        self.cmd, self.cwd, self.proc, self.manifest = cmd, path, None, manifest
    def start(self):
        self.proc = subprocess.Popen(self.cmd, cwd=self.cwd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1,
                                     env={**os.environ, "ADAPTER_CONFIG": json.dumps(self.manifest.get("config", {}))})
    def stop(self):
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()
    def react(self, change, state):
        if not self.proc or self.proc.poll() is not None:
            self.start()
        self.proc.stdin.write(json.dumps({"change": change, "state": state}) + "\n"); self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        if not line:
            raise RuntimeError("exec adapter exited without replying")
        return json.loads(line).get("mutations", [])

class Worker(threading.Thread):
    """One thread per adapter: changes are queued and coalesced, so a slow model call never blocks approvals."""
    def __init__(self, kernel, aid, impl, manifest):
        super().__init__(daemon=True, name=f"adapter-{aid}")
        self.k, self.aid, self.impl, self.m = kernel, aid, impl, manifest
        self.q = queue.Queue(); self.alive = True
    def run(self):
        while self.alive:
            change = self.q.get()
            if change is None:
                break
            while not self.q.empty():   # coalesce bursts into one change
                nxt = self.q.get()
                if nxt is None:
                    self.alive = False; break
                change = {"keys": sorted(set(change["keys"]) | set(nxt["keys"])), "revision": nxt["revision"], "events": change["events"] + nxt["events"]}
            try:
                muts = self.impl.react(change, self.k.core.read())
                if muts:
                    self.k.core.mutate(self.aid, muts)
            except Exception as e:
                self.k.core.mutate("core", [{"op": "merge", "path": f"adapters.{self.aid}", "value": {"status": "error", "error": f"{type(e).__name__}: {e}"[:400], "error_at": now()}}],
                                   event="adapter.error")
                traceback.print_exc()

class Kernel:
    def __init__(self, home, tick_s=5.0, poll_s=1.0):
        self.home, self.tick_s, self.poll_s = home, tick_s, poll_s
        self.core = Core(home)
        self.dir = os.path.join(home, "adapters")
        self.workers, self.mtimes = {}, {}
        self.last_state = None
        self.stop_ev = threading.Event()
        self.watch_mode = "polling"

    def subscribers(self, keys):
        for aid, w in self.workers.items():
            subs = w.m.get("subscribes", [])
            hit = [k for k in keys if any(fnmatch.fnmatchcase(k, s) for s in subs)]
            if hit:
                yield w, hit

    def dispatch(self, keys, revision, events):
        for w, hit in self.subscribers(keys):
            w.q.put({"keys": hit, "revision": revision, "events": events})

    # discovery + hot reload
    def scan(self):
        found = {}
        for name in sorted(os.listdir(self.dir)) if os.path.isdir(self.dir) else []:
            mp = os.path.join(self.dir, name, "adapter.json")
            if name.startswith(("_", ".")) or not os.path.isfile(mp):
                continue
            found[name] = (mp, os.path.getmtime(mp))
        for name in list(self.workers):
            if name not in found:
                self.unload(name, "removed")
        for name, (mp, mt) in found.items():
            if self.mtimes.get(name) != mt:
                if name in self.workers:
                    self.unload(name, "reloading")
                self.load(name, mp); self.mtimes[name] = mt

    def load(self, name, mp):
        try:
            m = json.load(open(mp))
            assert m["id"] == name, f"manifest id '{m['id']}' must match folder '{name}'"
            if not m.get("enabled", True):
                self.core.mutate("core", [{"op": "set", "path": f"adapters.{name}", "value": {"status": "disabled", "kind": m.get("kind"), "version": m.get("version")}}], event="adapter.disabled"); return
            m["config"] = expand_env(m.get("config", {}))
            self.core.manifests[name] = m
            impl = (PyAdapter if m.get("kind", "python") == "python" else ExecAdapter)(m, os.path.dirname(mp), self.core)
            impl.start()
            w = Worker(self, name, impl, m); self.workers[name] = w; w.start()
            self.core.mutate("core", [{"op": "set", "path": f"adapters.{name}", "value": {"status": "loaded", "kind": m.get("kind", "python"), "version": m.get("version"),
                                       "provides": m.get("provides", []), "subscribes": m.get("subscribes", []), "writes": m.get("writes", []), "loaded_at": now(), "error": None}}],
                             event="adapter.loaded")
            if self.last_state is not None:   # hot-loaded: let it see current state once
                w.q.put({"keys": ["core.started"], "revision": self.last_state["revision"], "events": ["adapter.loaded"]})
        except Exception as e:
            self.core.mutate("core", [{"op": "set", "path": f"adapters.{name}", "value": {"status": "error", "error": f"{type(e).__name__}: {e}"[:400], "loaded_at": now()}}], event="adapter.error")

    def unload(self, name, why):
        w = self.workers.pop(name, None)
        if w:
            w.alive = False; w.q.put(None)
            try:
                w.impl.stop()
            except Exception:
                pass
        self.core.manifests.pop(name, None); self.mtimes.pop(name, None)
        self.core.mutate("core", [{"op": "merge", "path": f"adapters.{name}", "value": {"status": "unloaded", "reason": why}}], event="adapter.unloaded")

    def start_watch(self):
        try:
            from watchdog.observers import Observer
            from watchdog.events import FileSystemEventHandler
            wake = self.core.wake
            class Hd(FileSystemEventHandler):
                def on_any_event(self, e):
                    if not str(e.src_path).endswith((".tmp", ".lock", "events.jsonl")):
                        wake.set()
            obs = Observer(); obs.schedule(Hd(), self.home, recursive=False)
            os.makedirs(self.dir, exist_ok=True); obs.schedule(Hd(), self.dir, recursive=True)
            obs.daemon = True; obs.start()
            n = type(obs).__name__.lower()
            self.watch_mode = next((x for x in ("fsevents", "inotify", "kqueue") if x in n), "polling")
        except Exception:
            self.watch_mode = "polling"

    def run(self, max_seconds=None):
        t_end = time.time() + max_seconds if max_seconds else None
        self.start_watch()
        self.core.mutate("core", [{"op": "merge", "path": "core", "value": {"status": "running", "watch_mode": self.watch_mode, "started_at": now(), "pid": os.getpid()}}], event="core.started")
        self.scan()
        self.last_state = self.core.read()
        self.dispatch(["core.started"], self.last_state["revision"], ["core.started"])
        last_tick = 0.0
        while not self.stop_ev.is_set() and (t_end is None or time.time() < t_end):
            self.core.wake.wait(self.poll_s); self.core.wake.clear()
            st = self.core.read()
            if st["revision"] != self.last_state["revision"]:
                keys = diff_keys(self.last_state, st)
                evs = [e["type"] for e in self.core.events(self.last_state["revision"], 500)]
                self.last_state = st
                if keys:
                    self.dispatch(keys, st["revision"], evs)
            if time.time() - last_tick >= self.tick_s:
                last_tick = time.time(); self.scan(); self.dispatch(["tick"], st["revision"], [])
        for name in list(self.workers):
            self.unload(name, "shutdown")
        self.core.mutate("core", [{"op": "merge", "path": "core", "value": {"status": "stopped", "stopped_at": now()}}], event="core.stopped")
__LH_EOF_0__
mkdir -p "$S/."
cat > "$S/state.py" <<'__LH_EOF_1__'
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
__LH_EOF_1__
mkdir -p "$S/."
cat > "$S/app.py" <<'__LH_EOF_2__'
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
__LH_EOF_2__
mkdir -p "$S/."
cat > "$S/generate_config.py" <<'__LH_EOF_3__'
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
__LH_EOF_3__
mkdir -p "$S/."
cat > "$S/state.schema.json" <<'__LH_EOF_4__'
{
 "$schema": "https://json-schema.org/draft/2020-12/schema",
 "$id": "https://local-harness.invalid/state.schema.json",
 "title": "Local Harness state (v2) - the single source of truth",
 "description": "One canonical file (HARNESS_HOME/state.json). The core owns schema_version/revision/updated_at/core/adapters; every other top-level key is written by adapters, each limited to the 'writes' globs in its adapters/<id>/adapter.json. Every accepted mutation batch bumps revision and appends exactly one line to events.jsonl (seq == revision). Unknown keys are allowed so new adapters can extend state without changing the core.",
 "type": "object",
 "required": [
  "schema_version",
  "revision",
  "updated_at",
  "core",
  "adapters"
 ],
 "additionalProperties": true,
 "properties": {
  "schema_version": {
   "const": 2
  },
  "revision": {
   "type": "integer",
   "minimum": 0
  },
  "updated_at": {
   "type": "string"
  },
  "core": {
   "type": "object",
   "required": [
    "status"
   ],
   "properties": {
    "status": {
     "enum": [
      "running",
      "stopped"
     ]
    },
    "watch_mode": {
     "type": "string",
     "description": "fsevents | inotify | kqueue | polling"
    },
    "started_at": {
     "type": "string"
    },
    "pid": {
     "type": "integer"
    }
   }
  },
  "adapters": {
   "type": "object",
   "description": "Written by the core when it discovers/loads/unloads adapters/<id>/adapter.json.",
   "additionalProperties": {
    "type": "object",
    "required": [
     "status"
    ],
    "properties": {
     "status": {
      "enum": [
       "loaded",
       "unloaded",
       "error",
       "disabled"
      ]
     },
     "kind": {
      "enum": [
       "python",
       "exec"
      ]
     },
     "version": {
      "type": "string"
     },
     "provides": {
      "type": "array",
      "items": {
       "type": "string"
      }
     },
     "subscribes": {
      "type": "array",
      "items": {
       "type": "string"
      }
     },
     "writes": {
      "type": "array",
      "items": {
       "type": "string"
      }
     },
     "loaded_at": {
      "type": "string"
     },
     "error": {
      "type": [
       "string",
       "null"
      ]
     },
     "reason": {
      "type": "string"
     }
    }
   }
  },
  "agent": {
   "type": "object",
   "description": "verified-action-agent",
   "properties": {
    "status": {
     "enum": [
      "idle",
      "working",
      "waiting_approval",
      "error",
      "offline"
     ]
    },
    "headline": {
     "type": [
      "string",
      "null"
     ]
    },
    "current_request": {
     "type": [
      "string",
      "null"
     ]
    }
   }
  },
  "goals": {
   "type": "array",
   "items": {
    "type": "object",
    "required": [
     "id",
     "name",
     "goal"
    ],
    "properties": {
     "id": {
      "type": "string"
     },
     "name": {
      "type": "string"
     },
     "goal": {
      "type": "string"
     },
     "request_ids": {
      "type": "array",
      "items": {
       "type": "string"
      }
     }
    }
   }
  },
  "goals_progress": {
   "type": "object",
   "description": "goal-progress (Swift exec example adapter)",
   "additionalProperties": {
    "type": "object",
    "properties": {
     "name": {
      "type": [
       "string",
       "null"
      ]
     },
     "total": {
      "type": "number"
     },
     "done": {
      "type": "number"
     },
     "percent": {
      "type": "number"
     },
     "by_status": {
      "type": "object"
     }
    }
   }
  },
  "requests": {
   "type": "object",
   "description": "VerifiedAction records (Dain's verified_action.schema.json + runtime fields). Created by inbox-folder, `app.py submit` or goal seeding.",
   "additionalProperties": {
    "type": "object",
    "required": [
     "id",
     "goal",
     "status",
     "evidence",
     "attempts"
    ],
    "properties": {
     "id": {
      "type": "string"
     },
     "primitive": {
      "enum": [
       "BUILD",
       "FIX",
       "AUTOMATE",
       "LEARN / REPRODUCE",
       "RESEARCH / FIND",
       "DECIDE NEXT"
      ]
     },
     "goal_id": {
      "type": [
       "string",
       "null"
      ]
     },
     "goal": {
      "type": "string"
     },
     "current_state": {
      "type": [
       "string",
       "null"
      ]
     },
     "known_solution": {},
     "source": {
      "type": [
       "string",
       "null"
      ]
     },
     "required_inputs": {
      "type": "array"
     },
     "action": {
      "type": [
       "string",
       "null"
      ]
     },
     "expected_result": {
      "type": [
       "string",
       "null"
      ]
     },
     "actual_result": {
      "type": [
       "string",
       "null"
      ]
     },
     "status": {
      "enum": [
       "READY",
       "RUNNING",
       "DONE",
       "FAILED",
       "BLOCKED"
      ]
     },
     "evidence": {
      "type": "array",
      "items": {
       "type": "string"
      },
      "description": "DONE requires >=1 successful tool call (evidence gate)."
     },
     "next_action": {
      "type": [
       "string",
       "null"
      ]
     },
     "attempts": {
      "type": "integer"
     },
     "retry_after": {
      "type": [
       "string",
       "null"
      ]
     },
     "last_error": {
      "type": [
       "string",
       "null"
      ]
     },
     "waiting_tools": {
      "type": "array",
      "items": {
       "type": "string"
      }
     },
     "step": {
      "type": "integer"
     },
     "ok_calls": {
      "type": "integer"
     },
     "nudged": {
      "type": "boolean"
     },
     "model_reply": {
      "type": [
       "string",
       "null"
      ]
     },
     "created_at": {
      "type": "string"
     },
     "updated_at": {
      "type": "string"
     }
    }
   }
  },
  "conversations": {
   "type": "object",
   "description": "Model message history per request (not served by /api/state).",
   "additionalProperties": {
    "type": "object",
    "properties": {
     "messages": {
      "type": "array"
     }
    }
   }
  },
  "llm_calls": {
   "type": "object",
   "description": "Written by the agent (pending) and answered by a model-provider adapter (ollama).",
   "additionalProperties": {
    "type": "object",
    "properties": {
     "status": {
      "enum": [
       "pending",
       "running",
       "done",
       "error"
      ]
     },
     "provider": {
      "type": "string"
     },
     "model": {
      "type": [
       "string",
       "null"
      ]
     },
     "request_id": {
      "type": [
       "string",
       "null"
      ]
     },
     "conversation": {
      "type": "string"
     },
     "tools": {
      "type": "array"
     },
     "step": {
      "type": "integer"
     },
     "reply": {},
     "error": {
      "type": [
       "string",
       "null"
      ]
     },
     "seconds": {
      "type": [
       "number",
       "null"
      ]
     },
     "consumed": {
      "type": "boolean"
     }
    }
   }
  },
  "tool_calls": {
   "type": "object",
   "description": "Every tool call, and the ONLY thing remote viewers may change (needs_approval -> approved|denied via POST /api/approvals/<id>/approve|deny).",
   "additionalProperties": {
    "type": "object",
    "required": [
     "id",
     "server",
     "tool",
     "status"
    ],
    "properties": {
     "id": {
      "type": "string"
     },
     "request_id": {
      "type": [
       "string",
       "null"
      ]
     },
     "call_id": {
      "type": "string"
     },
     "server": {
      "type": "string",
      "description": "MCP server name, or 'mac' for mac-operator"
     },
     "tool": {
      "type": "string"
     },
     "arguments": {},
     "reason": {
      "type": [
       "string",
       "null"
      ]
     },
     "status": {
      "enum": [
       "queued",
       "needs_approval",
       "approved",
       "running",
       "done",
       "failed",
       "denied"
      ]
     },
     "requested_at": {
      "type": [
       "string",
       "null"
      ]
     },
     "decided_at": {
      "type": [
       "string",
       "null"
      ]
     },
     "decided_by": {
      "type": [
       "string",
       "null"
      ]
     },
     "result": {
      "type": [
       "string",
       "null"
      ]
     },
     "finished_at": {
      "type": [
       "string",
       "null"
      ]
     },
     "method_used": {
      "type": [
       "string",
       "null"
      ],
      "description": "how the call was carried out: mac-operator accessibility|applescript|shortcuts|ocr_cgevent; sandbox engine sandbox-exec|bwrap|tart|container; copy for promotion"
     },
     "attempts": {
      "type": "array",
      "items": {
       "type": "object",
       "required": [
        "method",
        "ok"
       ],
       "properties": {
        "method": {
         "type": "string"
        },
        "ok": {
         "type": "boolean"
        },
        "detail": {
         "type": "string"
        }
       }
      }
     }
    }
   }
  },
  "mcp": {
   "type": "object",
   "description": "Tool providers: mcp-stdio servers and mac-operator ('mac').",
   "additionalProperties": {
    "type": "object",
    "required": [
     "status"
    ],
    "properties": {
     "enabled": {
      "type": "boolean"
     },
     "status": {
      "enum": [
       "ok",
       "error",
       "disabled",
       "unknown"
      ]
     },
     "tools": {
      "type": "array",
      "items": {
       "type": "string"
      }
     },
     "tool_schemas": {
      "type": "array"
     },
     "error": {
      "type": [
       "string",
       "null"
      ]
     },
     "adapter": {
      "type": "string"
     }
    }
   }
  },
  "models": {
   "type": "object",
   "additionalProperties": {
    "type": "object",
    "properties": {
     "model": {
      "type": "string"
     },
     "base_url": {
      "type": "string"
     },
     "reachable": {
      "type": "boolean"
     },
     "checked_at": {
      "type": "string"
     }
    }
   }
  },
  "index": {
   "type": "object",
   "description": "file-index",
   "properties": {
    "status": {
     "enum": [
      "never",
      "requested",
      "running",
      "ok",
      "error"
     ]
    },
    "files_total": {
     "type": "integer"
    },
    "embeddings": {
     "type": "boolean"
    },
    "roots": {
     "type": "array",
     "items": {
      "type": "string"
     }
    },
    "last_run_at": {
     "type": [
      "string",
      "null"
     ]
    },
    "error": {
     "type": [
      "string",
      "null"
     ]
    },
    "seconds": {
     "type": "number"
    }
   }
  },
  "notifications": {
   "type": "array",
   "items": {
    "type": "object",
    "required": [
     "text"
    ],
    "properties": {
     "at": {
      "type": "string"
     },
     "level": {
      "type": "string"
     },
     "text": {
      "type": "string"
     }
    }
   }
  },
  "sandboxes": {
   "type": "object",
   "description": "sandbox adapter: one isolated build/test workspace per run. Promotion to real files only via an approved sandbox__promote tool call.",
   "additionalProperties": {
    "type": "object",
    "required": [
     "id",
     "source",
     "engine",
     "status"
    ],
    "properties": {
     "id": {
      "type": "string"
     },
     "request_id": {
      "type": [
       "string",
       "null"
      ]
     },
     "tool_call_id": {
      "type": "string"
     },
     "source": {
      "type": "string"
     },
     "workspace": {
      "type": "string"
     },
     "engine": {
      "enum": [
       "sandbox-exec",
       "bwrap",
       "tart",
       "container"
      ]
     },
     "clone": {
      "enum": [
       "apfs-clone",
       "reflink-or-copy",
       "copy"
      ]
     },
     "network": {
      "type": "boolean"
     },
     "command": {
      "type": "string"
     },
     "status": {
      "enum": [
       "running",
       "done",
       "failed",
       "discarded"
      ]
     },
     "exit_code": {
      "type": "integer"
     },
     "duration_ms": {
      "type": "integer"
     },
     "started_at": {
      "type": "string"
     },
     "finished_at": {
      "type": "string"
     },
     "output_tail": {
      "type": "string"
     },
     "artifact_dir": {
      "type": "string",
      "description": "artifacts/<timestamp-id>-sandbox/ with diff.patch, output.txt, metadata.json (Dain's AI-Optimized Project Structure)"
     },
     "diff": {
      "type": "object",
      "properties": {
       "added": {
        "type": "array"
       },
       "modified": {
        "type": "array"
       },
       "deleted": {
        "type": "array"
       },
       "files_changed": {
        "type": "integer"
       },
       "patch_head": {
        "type": "string"
       }
      }
     },
     "promotion": {
      "type": "object",
      "properties": {
       "status": {
        "enum": [
         "none",
         "promoted",
         "conflict"
        ]
       },
       "at": {
        "type": "string"
       },
       "by": {
        "type": [
         "string",
         "null"
        ]
       },
       "files": {
        "type": "array"
       },
       "backup": {
        "type": "string"
       }
      }
     }
    }
   }
  },
  "steps": {
   "type": "object",
   "description": "step-timeline adapter: ordered steps per request id (numbered timeline in the monitor).",
   "additionalProperties": {
    "type": "array",
    "items": {
     "type": "object",
     "required": [
      "seq",
      "ref",
      "adapter",
      "action",
      "status",
      "started_at"
     ],
     "properties": {
      "seq": {
       "type": "integer",
       "minimum": 1
      },
      "ref": {
       "type": "string"
      },
      "adapter": {
       "type": [
        "string",
        "null"
       ]
      },
      "action": {
       "type": "string"
      },
      "method": {
       "type": [
        "string",
        "null"
       ]
      },
      "status": {
       "enum": [
        "pending",
        "running",
        "done",
        "failed"
       ]
      },
      "started_at": {
       "type": "string"
      },
      "ended_at": {
       "type": [
        "string",
        "null"
       ]
      },
      "duration_ms": {
       "type": [
        "integer",
        "null"
       ]
      },
      "summary": {
       "type": [
        "string",
        "null"
       ]
      },
      "tool_call_id": {
       "type": "string"
      }
     }
    }
   }
  }
 },
 "$defs": {
  "event": {
   "description": "One line of events.jsonl (append-only, fsync'd).",
   "type": "object",
   "required": [
    "seq",
    "ts",
    "type",
    "actor",
    "data"
   ],
   "properties": {
    "seq": {
     "type": "integer"
    },
    "ts": {
     "type": "string"
    },
    "type": {
     "type": "string"
    },
    "actor": {
     "type": "string",
     "description": "adapter id, 'core' or 'cli'"
    },
    "data": {
     "type": "object",
     "properties": {
      "request_id": {
       "type": [
        "string",
        "null"
       ]
      },
      "paths": {
       "type": "array",
       "items": {
        "type": "string"
       }
      }
     }
    }
   }
  },
  "mutation": {
   "description": "What adapters return from react(); checked against the manifest's writes globs.",
   "type": "object",
   "required": [
    "op",
    "path"
   ],
   "properties": {
    "op": {
     "enum": [
      "set",
      "merge",
      "append",
      "delete"
     ]
    },
    "path": {
     "type": "string"
    },
    "value": {},
    "event": {
     "type": "string"
    },
    "data": {
     "type": "object"
    }
   }
  },
  "adapter_manifest": {
   "description": "adapters/<id>/adapter.json",
   "type": "object",
   "required": [
    "id",
    "kind",
    "entry",
    "subscribes",
    "writes"
   ],
   "properties": {
    "id": {
     "type": "string"
    },
    "version": {
     "type": "string"
    },
    "kind": {
     "enum": [
      "python",
      "exec"
     ]
    },
    "entry": {
     "description": "python: file with class Adapter; exec: command array (JSON lines on stdin/stdout)"
    },
    "enabled": {
     "type": "boolean"
    },
    "provides": {
     "type": "array"
    },
    "subscribes": {
     "type": "array",
     "items": {
      "type": "string"
     },
     "description": "globs over changed dotted paths, plus core.started / tick"
    },
    "writes": {
     "type": "array",
     "items": {
      "type": "string"
     }
    },
    "config": {
     "type": "object"
    }
   }
  }
 }
}
__LH_EOF_4__
mkdir -p "$S/."
cat > "$S/inventory.json" <<'__LH_EOF_5__'
{
  "inventory_version": 3,
  "generated_at": "2026-11-29T02:50:00+08:00",
  "owner": "dainbot-kit",
  "scope_searched": {
    "box": [
      "local development workspace (paths omitted in this public copy)"
    ],
    "google_drive": "omitted in this public copy (Drive file IDs and folder names removed)",
    "mem0": [
      "mem0 search \"harness\"",
      "mem0 search \"MCP server config\""
    ],
    "not_searched": [
      "Mac.modem (offline; not touched)",
      "iPhone/iPad",
      "claude.ai account (needs sign-in)"
    ]
  },
  "harness_specs": [
    {
      "id": "intent-action-harness",
      "name": "Dain Intent-to-Action Harness",
      "source": {
        "drive_zip_name": "dain_intent_action_harness.zip",
        "unzipped_drive_files": {
          "README.md": "<omitted in public copy>",
          "index.html": "<omitted in public copy>",
          "PROMPTS.md": "<omitted in public copy>",
          "STEPS.md": "<omitted in public copy>",
          "verified_action.schema.json": "<omitted in public copy>",
          "STATE.json (root)": "<omitted in public copy>",
          "Intent_to_Verified_Action_Guide.pdf": "<omitted in public copy>"
        }
      },
      "type": "request-processing design (static HTML + schema + prompts; no runnable backend)",
      "purpose": "Turn intent into verified action with minimal prompting; nothing DONE without evidence",
      "primitives": [
        "BUILD",
        "FIX",
        "AUTOMATE",
        "LEARN / REPRODUCE",
        "RESEARCH / FIND",
        "DECIDE NEXT"
      ],
      "pipeline_steps": [
        "CAPTURE INTENT",
        "SNAPSHOT STATE",
        "FIND EXISTING",
        "CHOOSE PATH",
        "EXECUTE",
        "VERIFY",
        "RECORD",
        "USE"
      ],
      "project_tracks": [
        {
          "name": "Personal Model",
          "goal": "fine-tune -> evaluate -> app"
        },
        {
          "name": "Mac Storage Recovery",
          "goal": "Measure storage -> identify safe reclaim targets -> act reversibly -> verify free space and system health."
        },
        {
          "name": "Broken Computer Recovery",
          "goal": "Capture symptoms/evidence -> establish boot/hardware/software state -> choose recovery path -> verify stable operation."
        },
        {
          "name": "Swift Reproducer",
          "goal": "Select working Swift repo/app -> reproduce exact baseline -> compile/run -> learn encountered concepts -> modify one capability -> verify."
        }
      ],
      "request_format": {
        "name": "VerifiedAction",
        "schema": "JSON Schema draft 2020-12",
        "required": [
          "goal",
          "current_state",
          "known_solution",
          "action",
          "expected_result",
          "actual_result",
          "status",
          "next_action"
        ],
        "optional": [
          "source",
          "required_inputs",
          "evidence"
        ],
        "status_enum": [
          "READY",
          "RUNNING",
          "DONE",
          "FAILED",
          "BLOCKED"
        ]
      },
      "rules": [
        "Inspect state before recommending action",
        "Search for existing working implementations before custom building",
        "Never mark DONE without observable evidence",
        "If blocked, state the exact blocker and viable alternative",
        "Preserve state so the user never has to restate the project"
      ]
    },
    {
      "id": "sovereign-full-spec",
      "name": "Sovereign Agentic AI System (FULL_SPEC.md)",
      "source": {},
      "type": "architecture spec (no code found)",
      "purpose": "Local-first orchestrator -> router -> skills (MCP/FastMCP) -> graph log -> Telegram approve/reject; Ollama first, cloud fallback",
      "request_format": {
        "endpoint": "POST /orchestrate",
        "input_fields": [
          "session_id",
          "timestamp",
          "app_name",
          "activity",
          "context",
          "user_id",
          "metadata"
        ],
        "output_fields": [
          "session_id",
          "skill_called",
          "result",
          "status",
          "duration_ms",
          "logged",
          "telegram_sent"
        ]
      },
      "env_vars": [
        "OLLAMA_URL",
        "VISION_MODEL",
        "REASONING_MODEL",
        "ANTHROPIC_API_KEY",
        "NEO4J_URI",
        "NEO4J_USER",
        "NEO4J_PASSWORD",
        "TELEGRAM_BOT_TOKEN",
        "TELEGRAM_ALLOWED_USER_ID",
        "ROUTER_CONFIG_PATH",
        "FL_STUDIO_PROJECTS_PATH",
        "PORT",
        "LOG_LEVEL"
      ],
      "models": [
        "qwen3 (Ollama)",
        "llama3.2-vision (Ollama)",
        "claude-sonnet-4-6 (cloud fallback; excluded from Local Harness by Dain's local-only preference)"
      ],
      "re_read_at": "2026-11-29T03:45:00+08:00",
      "design": [
        "Data stream -> Orchestrator -> Router -> Skill -> Graph log -> Output -> Telegram approve/reject",
        "one skill = one job; orchestrator routes, skills execute",
        "local Ollama first (qwen3), cloud fallback only when confidence < 0.7",
        "router config hot-reloadable",
        "graph logs Session->Context->Skill->Result with duration_ms + status",
        "nothing touches the user's machine; no hardcoded secrets; every skill independently testable"
      ],
      "aligned_in_local_harness": [
        "skills = adapters (one job each, manifest-declared, hot-reloadable)",
        "routing = core subscription globs",
        "graph log = events.jsonl + state.steps (adapter, action, method, status, duration_ms, summary)",
        "approve/reject = tool_calls needs_approval -> approve|deny (monitor / API / CLI)",
        "local-only models, no cloud fallback configured",
        "sandbox adapter: work happens in isolation before real files change"
      ],
      "not_adopted": [
        "Telegram control (external service; would be a separate viewer adapter)",
        "Neo4j/Redis (SQLite + JSONL; a graph-export adapter could mirror events)",
        "Claude API code_gen skill (cloud)"
      ]
    },
    {
      "id": "graph-ops-prompt",
      "name": "Graph-driven business operations system prompt",
      "source": {
        "drive_name": "5EB674B3-2718-48C0-9DF2-63A1A8ABF591.txt"
      },
      "type": "build prompt (no code found)",
      "purpose": "Connector registry (Osaurus, GitHub, Cloudflare, Tailscale, Stripe, AI providers) with node states configured/connected/tested/operational/failed/blocked, evidence + timestamp per status, read-only first, explicit approval for production changes"
    },
    {
      "id": "machine-native-hybrid-agent",
      "name": "Machine-Native-Hybrid-Agent-Spec-Package.zip",
      "source": {},
      "type": "zip (contents NOT READ)",
      "status": "not_read",
      "reason": "Drive read tool cannot open zips; the file-download connection (user-Google-drive) is installed but not signed in"
    },
    {
      "id": "localcowork",
      "name": "localCowork.zip",
      "source": {},
      "type": "zip (contents NOT READ)",
      "status": "not_read",
      "reason": "zip is binary: the read-only Drive connector cannot read it, and DownloadFile's Google Drive connection (user-Google-drive) is installed but not signed in. Contents unknown, so nothing was aligned to it.",
      "read": false,
      "checked_at": "2026-11-29T03:45:00+08:00",
      "size_bytes": 272234,
      "modified": "2026-05-17T19:18:23+08:00"
    },
    {
      "id": "project-os-architecture",
      "name": "project os architecture.pdf",
      "source": {},
      "type": "pdf (contents NOT READ)",
      "status": "not_read",
      "reason": "Drive tool marked it unreadable"
    },
    {
      "id": "project-structure-readme",
      "name": "PROJECT-STRUCTURE-README.pdf",
      "read": true,
      "title": "AI-Optimized Project Structure",
      "design": [
        ".ai-spec/project.json (entry_point, build_command, deploy_command, active_tasks) read FIRST",
        ".ai-spec/state.json build state",
        "artifacts/[timestamp-name]/ immutable outputs with README/metadata.json",
        "uploads/ input zone separate from data/",
        "update state after every operation"
      ],
      "aligned_in_local_harness": [
        "sandbox__run uses .ai-spec/project.json test_command/build_command when no command is given",
        "sandbox results saved as artifacts/<timestamp-id>-sandbox/{diff.patch,output.txt,metadata.json}",
        "state updated after every operation (core rule)",
        "requests/inbox/ is the uploads-style input zone"
      ]
    }
  ],
  "box_code": [
    {
      "path": "/workspace/mcp-bridge",
      "type": "MCP server (Python, mcp<2 FastMCP)",
      "purpose": "Queue tasks for bots and read outputs/health",
      "transport": [
        "stdio",
        "streamable-http 127.0.0.1:8777/mcp with bearer token"
      ],
      "tools": [
        "submit_task",
        "list_tasks",
        "get_task",
        "search_outputs",
        "bot_status"
      ],
      "request_format": {
        "file": "/workspace/mcp-bridge/inbox.jsonl",
        "fields": [
          "ts",
          "id",
          "agent",
          "title",
          "details"
        ],
        "count": 4
      },
      "portable_to_mac": false,
      "note": "box-only paths; venv missing on box now"
    },
    {
      "path": "/workspace/mcp-demo",
      "type": "MCP server stub (FastMCP 4.2.2 / mcp 2.3.0, stdio)",
      "tools": [
        "add",
        "read_file"
      ],
      "resources": [
        "demo://files/hello"
      ],
      "portable_to_mac": true,
      "note": "used as the external MCP server in Local Harness verification"
    },
    {
      "path": "/workspace/context-graph",
      "type": "MCP server (local graph memory, stdio)",
      "mcp_config": {
        "command": "/workspace/context-graph/venv/bin/python",
        "args": [
          "/workspace/context-graph/mcp_server.py"
        ]
      },
      "tools": [
        "search",
        "context_pack",
        "neighbors",
        "recent",
        "add_note",
        "add_fact"
      ],
      "embeddings": "LM Studio text-embedding-nomic-embed-text-v1.5 on 127.0.0.1:1234 (optional)",
      "portable_to_mac": "needs copy"
    },
    {
      "path": "/workspace/honcho-src/mcp",
      "type": "MCP server (Honcho memory; TypeScript/bun)",
      "mcp_config_hosted": {
        "command": "npx",
        "args": [
          "mcp-remote",
          "https://mcp.honcho.dev",
          "--header",
          "Authorization:${AUTH_HEADER}",
          "--header",
          "X-Honcho-Workspace-ID:dain"
        ],
        "env": {
          "AUTH_HEADER": "Bearer ${HONCHO_API_KEY}"
        }
      },
      "env_var_names": [
        "HONCHO_API_KEY",
        "HONCHO_API_URL",
        "HONCHO_WORKSPACE_ID"
      ],
      "status": "Honcho key never provided (pending)"
    },
    {
      "path": "/workspace/agent-chain",
      "type": "request-processing code (planner -> doer -> reviewer -> verifier, OpenAI-compatible tool loop)",
      "env_var_names": [
        "CHAIN_BACKEND",
        "CHAIN_BASE_URL",
        "CHAIN_MODEL",
        "CHAIN_API_KEY"
      ],
      "local_model": "qwen2.5-3b-instruct via LM Studio headless 127.0.0.1:8081",
      "request_format": {
        "dir": "/workspace/agent-chain/jobs",
        "format": "plain-text job description",
        "examples": [
          "csv_to_json.txt"
        ]
      }
    },
    {
      "path": "/workspace/pipeline",
      "type": "request-processing code (multi-stage bot pipeline)",
      "request_format": {
        "file": "/workspace/pipeline/jobs-spec-swan-landing.json",
        "fields": [
          "id",
          "title",
          "inputs",
          "stages{name:{task, artifact_glob}}"
        ]
      }
    },
    {
      "path": "/workspace/local-machine-agent",
      "type": "agent loop (llama-cpp-python in-process, no port)",
      "tools": [
        "list_processes",
        "read_file",
        "write_file",
        "run_shell(allowlist)",
        "done"
      ],
      "models": [
        "qwen2.5-3b-instruct-q4_k_m.gguf",
        "qwen2.5-1.5b-instruct.gguf"
      ]
    },
    {
      "path": "/workspace/mac-gatekeeper",
      "type": "Mac gate service (127.0.0.1:8790, token, allowlist, LM Studio ALLOW/DENY, launchd plist com.dain.gatekeeper)",
      "relevance": "approval-gate pattern reused (fail-closed, allowlisted tools)"
    },
    {
      "path": "/workspace/mac-gate",
      "type": "Mac privacy gate (Ollama, Keychain)",
      "relevance": "Ollama-on-Mac pattern"
    },
    {
      "path": "/workspace/osaurus-config/dain-code.yaml",
      "type": "Osaurus declarative config",
      "note": "explicitly configures no MCP servers, models or keys; knowledge collections ~/code/ledgerline and ~/code/receptionist"
    },
    {
      "path": "/workspace/orchestrator/lmstudio-orchestrator-preset.txt",
      "type": "system prompt preset (Intent/Assumptions/Plan/Dispatch/Next)"
    },
    {
      "path": "/workspace/reports/agent-harness-architecture.md",
      "type": "research report",
      "purpose": "Hermes Agent vs DeepSeek Harness architecture map (8 Oct 2026)"
    }
  ],
  "mcp_servers_found": [
    {
      "name": "bots (mcp-bridge)",
      "command": "/workspace/mcp-bridge/.venv/bin/python",
      "args": [
        "/workspace/mcp-bridge/server.py",
        "--stdio"
      ],
      "env_var_names": [],
      "usable_on_mac": false
    },
    {
      "name": "mcp-demo",
      "command": "python",
      "args": [
        "server.py"
      ],
      "env_var_names": [],
      "usable_on_mac": true
    },
    {
      "name": "context-graph",
      "command": "/workspace/context-graph/venv/bin/python",
      "args": [
        "/workspace/context-graph/mcp_server.py"
      ],
      "env_var_names": [
        "GRAPH_EMBED"
      ],
      "usable_on_mac": "after copy"
    },
    {
      "name": "honcho",
      "command": "npx",
      "args": [
        "mcp-remote",
        "https://mcp.honcho.dev",
        "--header",
        "Authorization:${AUTH_HEADER}",
        "--header",
        "X-Honcho-Workspace-ID:dain"
      ],
      "env_var_names": [
        "HONCHO_API_KEY"
      ],
      "usable_on_mac": "needs key (cloud; off by default)"
    }
  ],
  "models_found": [
    "qwen2.5-3b-instruct (box, LM Studio)",
    "bonsai-8b (box)",
    "text-embedding-nomic-embed-text-v1.5 (box)",
    "qwen3 / llama3.2-vision (spec only)"
  ],
  "models_selected": {
    "default_64gb_mac_studio": "qwen3.8:27b (Ollama, 18GB, tools, 256K ctx; tag verified on ollama.com 29 Nov 2026)",
    "fallback_16gb_macbook_air": "qwen3.5:9b (tag verified on ollama.com)",
    "embeddings": "nomic-embed-text (Ollama)"
  },
  "not_found": [
    "No claude_desktop_config.json, ~/.cursor/mcp.json or Dain-authored .mcp.json on the box (only third-party plugin caches under /workspace/plugin-audit)",
    "No existing runnable 'harness' backend that combines MCP client + local model + file index",
    "No Mac-side MCP/LM Studio/Osaurus configs (Mac offline)",
    "No requests queue beyond mcp-bridge/inbox.jsonl (4 test lines), agent-chain/jobs (1 job), pipeline job spec (1)",
    "Contents of the 2 Drive zips and the architecture PDF (not readable without the signed-in download connection)"
  ],
  "gaps_closed_by_local_harness": [
    "MCP client (official Python mcp 2.3.0 in the mcp-stdio adapter; official modelcontextprotocol/swift-sdk 0.12.1 in harness-cli) exposed through a native SwiftUI monitor for macOS/iPhone/iPad",
    "local model via Ollama (OpenAI-compatible, tool calling) as a model-provider adapter",
    "VerifiedAction request processing with evidence gate + approval gate as a reactive adapter over state",
    "file indexing with local nomic-embed-text embeddings + FTS5 keyword fallback in SQLite (file-index adapter + files MCP server)",
    "single-command, idempotent install.sh + launchd on 127.0.0.1 (Tailscale serve for remote viewers)",
    "Mac operation (mac-operator adapter): Accessibility first, then AppleScript/JXA, Shortcuts CLI, ScreenCaptureKit+Vision OCR+CGEvent; method recorded per call; risky actions need approval"
  ],
  "secrets_policy": "No secrets copied. Any key is referenced as ${ENV_VAR}; set it in ~/LocalHarness/.env (mode 600) on the Mac.",
  "updated_at": "2026-11-29T04:05:00+08:00",
  "architecture": {
    "principle": "STATE IS TRUTH; core closed for modification, open for extension via adapters",
    "core": {
      "files": [
        "kernel.py",
        "state.py"
      ],
      "does": [
        "one canonical store HARNESS_HOME/state.json (state.schema.json v2), fcntl-locked atomic writes, revision bump per mutation batch",
        "append-only events.jsonl (one fsync'd event per batch, seq == revision)",
        "watches state (watchdog: FSEvents on macOS, inotify on Linux; polling fallback) and diffs to dotted paths (depth 3)",
        "discovers adapters/<id>/adapter.json at startup and hot-loads/unloads on manifest change",
        "routes changed paths to adapters whose 'subscribes' globs match (plus core.started, tick); one worker thread per adapter, coalesced",
        "applies returned mutations only if they match the adapter's 'writes' globs (PermissionError otherwise)"
      ]
    },
    "adapter_protocol": {
      "python": "class Adapter(manifest, core): react(change, state) -> [mutation]; optional start()/stop()",
      "exec": "any executable; JSON lines on stdin ({change, state}) -> stdout ({mutations}); config in ADAPTER_CONFIG env; Swift helper ExecAdapterHost + protocol Adapter { id; subscribes; react(change:) async -> [StateMutation] }",
      "mutation": {
        "op": "set|merge|append|delete",
        "path": "dotted",
        "value": "any",
        "event": "type",
        "data": "object"
      },
      "template": "adapters/_template/"
    },
    "adapters": [
      {
        "id": "ollama",
        "kind": "python",
        "role": "model provider: answers llm_calls.* (OpenAI-compatible; Ollama default, LM Studio/mlx_lm work)"
      },
      {
        "id": "mcp-stdio",
        "kind": "python",
        "role": "MCP client: publishes mcp.<server> tools, runs queued/approved tool_calls"
      },
      {
        "id": "file-index",
        "kind": "python",
        "role": "indexer + bundled files MCP server (search_files, read_file, list_requests)"
      },
      {
        "id": "verified-action-agent",
        "kind": "python",
        "role": "reactive VerifiedAction state machine: seed goals, run READY requests, approvals, evidence gate, retry/report"
      },
      {
        "id": "inbox-folder",
        "kind": "python",
        "role": "request source: requests/inbox/*.json -> requests.*"
      },
      {
        "id": "http-api",
        "kind": "python",
        "role": "viewer API on 127.0.0.1:8767: GET state (long-poll)/events/health; POST approve|deny is the only write"
      },
      {
        "id": "goal-progress",
        "kind": "exec (Swift)",
        "role": "example adapter: goals_progress roll-up"
      },
      {
        "id": "mac-operator",
        "kind": "exec (Swift, inside signed 'Local Harness Operator.app')",
        "role": "Mac actions; methods accessibility -> applescript -> shortcuts -> ocr_cgevent; writes tool_calls.*.method_used + attempts; read_ui auto-approved, everything else needs approval in state"
      },
      {
        "id": "sandbox",
        "kind": "python",
        "role": "isolated build/test: copy-on-write clone per run (APFS clonefile / reflink / copy); engines sandbox-exec (macOS: no network, writes only in the task root, secret paths unreadable), bwrap (Linux), Tart VM, container (--network none); diff + output + exit code to state.sandboxes and artifacts/; sandbox__promote always needs approval, backs up originals, refuses on conflict"
      },
      {
        "id": "step-timeline",
        "kind": "python",
        "role": "ordered numbered steps per task in state.steps.<request_id> (seq, adapter, action, method, status, start/end, duration_ms, summary); rendered live by the Swift StepTimeline view"
      }
    ],
    "viewers": [
      "Local Harness.app (macOS SwiftUI monitor)",
      "iOS/iPadOS monitor (ios/LocalHarnessMonitorApp.swift + MonitorUI library)",
      "harness-cli"
    ],
    "state_keys": [
      "core",
      "adapters",
      "agent",
      "goals",
      "goals_progress",
      "requests",
      "conversations",
      "llm_calls",
      "tool_calls",
      "mcp",
      "models",
      "index",
      "notifications",
      "sandboxes",
      "steps"
    ]
  },
  "public_copy_note": "Sanitized for public release: Google Drive IDs, absolute personal paths, and owner identity details were removed. Architecture and harness specs remain."
}
__LH_EOF_5__
mkdir -p "$S/."
cat > "$S/requirements.txt" <<'__LH_EOF_6__'
mcp==2.3.0
watchdog==6.0.0
__LH_EOF_6__
mkdir -p "$S/."
cat > "$S/README.md" <<'__LH_EOF_7__'
# Local Harness

Local Harness is a **state-driven agent** that runs on your own computer. It talks to a local language model (Ollama by default), uses tools through MCP, and shows what it is doing in a native monitor app — a Siri-style orb and a Grok-style event thread, with Approve / Deny cards when something needs your say-so.

Nothing has to leave your machine. The HTTP API listens on `127.0.0.1` only. Secrets stay in a local `.env` / `.api_token` file that is never written into config and should never be committed.

This public copy is the project source plus Linux test results. Runtime data, API tokens, and personal file indexes are not included.

## What it does

- Runs a small **core** whose only job is to store state, append an event log, and tell adapters about changes.
- Everything else is a hot-loaded **adapter**: the model, file search, the approval-gated action agent, a sandbox, a Mac operator, and the local HTTP API.
- Includes a **SwiftUI monitor** for macOS (and a MonitorUI library you can put in an iPhone / iPad app), plus a `harness-cli` command-line tool.
- Uses a VerifiedAction-style pipeline: a request is only marked done when there is real evidence (at least one successful tool call).

## Architecture (brief)

```
 adapters/*  --react(change, state) -->  CORE (kernel.py + state.py)  -->  state.json
     ^                                         |                          events.jsonl
     +---- changed paths matching "subscribes" +
```

- `state.json` is the single source of truth. `state.schema.json` describes its shape. `events.jsonl` is an append-only log (one event per change).
- The core is closed for modification. It diffs each change into dotted paths (for example `tool_calls.ab12.status`) and sends them to adapters whose `subscribes` globs match. It also sends `core.started` and a short `tick`.
- Adapters live in `adapters/<id>/` and declare themselves in `adapter.json`. They can only change state by returning mutations (`set`, `merge`, `append`, `delete`) on paths listed in their `writes` globs. The core rejects anything outside those globs.
- Saving an adapter manifest reloads it; deleting the folder unloads it.

| Adapter | Kind | Job |
|---|---|---|
| `ollama` | Python | Talks to any OpenAI-compatible local server (Ollama by default; LM Studio and mlx_lm also work) |
| `mcp-stdio` | Python | MCP client. Publishes tools and runs queued or approved `tool_calls` |
| `file-index` | Python | Indexes chosen folders into SQLite (FTS5 + local embeddings) and serves search/read tools over MCP |
| `verified-action-agent` | Python | Request state machine: seeds goals, runs ready requests, approval gate, evidence gate, retries |
| `inbox-folder` | Python | Drop a JSON request into `requests/inbox/` to start work |
| `http-api` | Python | Read API on `127.0.0.1:8767`. The only write is approve/deny, with a bearer token |
| `sandbox` | Python | Isolated build/test before real files change. Promoting changes always needs approval |
| `step-timeline` | Python | Numbered live steps for the current task |
| `goal-progress` | Swift exec | Example adapter: rolls up goal progress |
| `mac-operator` | Swift exec | Operates Mac apps (Accessibility, then AppleScript, Shortcuts, or OCR + click). Risky actions need approval |

To write your own adapter, copy `adapters/_template/` to `adapters/<id>/` and edit `adapter.json`.

## Folder layout

```
local-harness/
  app.py, kernel.py, state.py   Python core and CLI
  state.schema.json             Schema for state.json
  harness.config.json           Core settings (no secrets)
  generate_config.py            Fills model defaults and example goals from inventory.json
  inventory.json                Public, sanitized inventory used to generate config
  install.sh / uninstall.sh     macOS installer / uninstaller
  requirements.txt              Python packages (mcp, watchdog)
  tests/                        Python end-to-end tests
  adapters/                     One folder per adapter
  data/                         Runtime file index goes here (not in git)
  LocalHarnessApp/              Swift package
    Sources/HarnessCore         Shared Swift models and HTTP client
    Sources/MonitorUI           SwiftUI monitor views (macOS / iOS)
    Sources/LocalHarness        macOS monitor app
    Sources/harness-cli         Command-line tool
    Sources/goal-progress-adapter
    Sources/mac-operator-adapter
    Sources/HarnessMCP          MCP client used by the CLI
    Tests/HarnessCoreTests      Swift unit tests
    ios/                        iPhone / iPad monitor app entry point
  TEST_RESULTS.md               Latest test run (date and counts)
```

At runtime on a Mac, `install.sh` also creates `~/LocalHarness/` with `state.json`, `events.jsonl`, `.env`, `.api_token`, logs, the sandbox, and the inbox. Those files stay on your machine.

## How to run it on a Mac (Xcode / Swift)

You need a Mac with macOS 15 or later, Xcode (or the Command Line Tools, so `swift` works), Homebrew, Python 3.12, and [Ollama](https://ollama.com).

**Option A — one installer**

```bash
bash install.sh          # safe to re-run; preview first with DRY_RUN=1
```

The installer:

1. Copies the project into `~/LocalHarness`
2. Creates a Python virtual environment and installs `requirements.txt`
3. Writes config (picks `qwen3.8:27b` if the Mac has 48 GB of RAM or more, otherwise `qwen3.5:9b`; override with `HARNESS_MODEL=...`)
4. Pulls the model and `nomic-embed-text` unless you set `SKIP_PULL=1`
5. Builds the Swift products: **Local Harness.app** (the monitor), **Local Harness Operator.app**, `harness-cli`, and the Swift adapters
6. Starts a launchd agent (`com.dain.localharness`) that runs `app.py serve` on `127.0.0.1:8767`

Then open **Local Harness** from `~/Applications`. The first time, grant Accessibility and Screen Recording to **Local Harness Operator** in System Settings › Privacy & Security (macOS will not let the installer do this for you).

**Option B — open the Swift package in Xcode**

```bash
cd LocalHarnessApp
open Package.swift        # or: xed .
# or from a terminal:
swift build -c release
swift test
```

Xcode will build the `LocalHarness` executable (the monitor), `MonitorUI` (for an iOS app), `harness-cli`, and the two exec adapters. The Python core must still be running (`python app.py serve`) for the monitor to have something to talk to.

**Useful commands** once it is running:

```bash
# Python CLI (from the harness home)
python app.py submit "your goal"
python app.py state
python app.py approve <tool_call_id>
python app.py deny <tool_call_id>

# Swift CLI
harness-cli status
harness-cli watch
harness-cli approve <id>
harness-cli deny <id>
```

To view the monitor on an iPhone or iPad away from home, you can serve port 8767 over Tailscale, add the `*.ts.net` host to `allowed_hosts` in `adapters/http-api/adapter.json`, and paste the token from `~/LocalHarness/.api_token`. Non-loopback reads also need the token.

**Uninstall:** `bash uninstall.sh` removes the launchd agent and both apps. It keeps `~/LocalHarness` and any Ollama models.

## How to run the Python parts and the tests (Linux or Mac)

You do not need a real language model for the tests. They start a mock OpenAI-compatible server.

```bash
# 1. Python environment
python3 -m venv .venv
.venv/bin/pip install -U pip
.venv/bin/pip install -r requirements.txt

# 2. (Optional, for the full 16 Python tests) build the Swift CLI and exec adapters
#    On Linux, make sure `swift` is on your PATH (Swift 6.0+).
#    The macOS-only UI is stubbed and is not required for these tests.
export LD_LIBRARY_PATH="${LD_LIBRARY_PATH:-}"   # only if your Swift install needs extra libs
cd LocalHarnessApp
swift build -c release --product harness-cli \
                    --product goal-progress-adapter \
                    --product mac-operator-adapter
cd ..

# 3. Python end-to-end tests
.venv/bin/python -m unittest discover -s tests -v

# 4. Swift unit tests (HarnessCore)
cd LocalHarnessApp && swift test
```

The Python suite uses the real core and adapters, a real MCP stdio server, and (when present) bubblewrap for the sandbox tests. Tests that need Swift binaries, `harness-cli`, or `bwrap` are skipped automatically if those tools are missing.

On macOS you can also run `xcrun swift test` from `LocalHarnessApp`, or use Xcode's Test command.

## Test results

See [TEST_RESULTS.md](TEST_RESULTS.md) for the latest run, including the date and the exact pass counts. Those numbers are taken from a real test run; they are not estimates.

## Current status and limitations

- This is a working local prototype, not a packaged App Store product.
- The monitor UI, Accessibility / Screen Recording, and `sandbox-exec` are **macOS-only**. On Linux the Swift package still builds the core, CLI, and exec adapters, and the Python core runs, but there is no native monitor window and no Mac operator.
- The installer (`install.sh`) is written for a Mac with Homebrew and launchd. On Linux, run `app.py serve` yourself after creating a venv.
- A real model (Ollama or another OpenAI-compatible server on loopback) is required for live use. The tests mock the model.
- Approvals: a tool call is auto-approved only if it matches `auto_approve` in the agent manifest (by default `files__*`, `mac__read_ui`, `sandbox__run`, `sandbox__discard`). Everything else appears as an approval card. `sandbox__promote` always needs approval, even if a caller marks it queued.
- Keep `.env` and `.api_token` private (file mode 600). Do not commit them. The HTTP API is loopback-only; if you expose it (for example over Tailscale), every non-loopback request needs the token.

## Licence and provenance

The code in this repository is published as-is for inspection and local use. `inventory.json` in this public copy has been sanitized: Google Drive identifiers, absolute personal paths, and runtime data were removed before publication.
__LH_EOF_7__
mkdir -p "$S/."
cat > "$S/install.sh" <<'__LH_EOF_8__'
#!/bin/bash
# Local Harness installer for macOS 15+ (Apple silicon). Non-interactive and safe to re-run.
#  1 Homebrew (if missing)  2 Python 3.12 + Ollama (brew services, 127.0.0.1:11434)
#  3 copy core + adapters to ~/LocalHarness (your adapter.json edits, .env, state and data are kept)
#  4 venv (mcp 2.3.0, watchdog 6.0.0) + harness.config.json + model choice by RAM (>=48 GB: qwen3.8:27b, else qwen3.5:9b)
#  5 ollama pull <model> + nomic-embed-text
#  6 swift build -c release: Local Harness.app (monitor), Local Harness Operator.app (mac-operator adapter), harness-cli, goal-progress-adapter
#  7 launchd agent com.dain.localharness: `app.py serve` (core + adapters; API on 127.0.0.1:8767 only)
#  8 verify (health, adapters, MCP tools), first index, open the monitor
# Options: DRY_RUN=1 · HARNESS_MODEL=<ollama tag> · SKIP_PULL=1 · SKIP_APP=1
set -euo pipefail
SRC="$(cd "$(dirname "$0")" && pwd)"
DEST="${HARNESS_HOME:-$HOME/LocalHarness}"
LABEL="com.dain.localharness"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
APP="$HOME/Applications/Local Harness.app"
OPAPP="$HOME/Applications/Local Harness Operator.app"
PORT=8767
DRY="${DRY_RUN:-0}"
run() { echo "+ $*"; [ "$DRY" = 1 ] || "$@"; }
say() { printf '\n==> %s\n' "$*"; }
[ "$(uname -s)" = Darwin ] || [ "$DRY" = 1 ] || { echo "This installer is for macOS."; exit 1; }

say "1/8 Homebrew"
for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do command -v brew >/dev/null 2>&1 || { [ -x "$b" ] && eval "$("$b" shellenv)"; }; done
if ! command -v brew >/dev/null 2>&1; then
  if [ "$DRY" = 1 ]; then echo "+ NONINTERACTIVE=1 /bin/bash -c \"\$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)\""
  else NONINTERACTIVE=1 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"; fi
  [ "$DRY" = 1 ] || eval "$(/opt/homebrew/bin/brew shellenv)"
fi

say "2/8 Python 3.12 + Ollama"
for f in python@3.12 ollama; do brew list --formula "$f" >/dev/null 2>&1 || run brew install "$f"; done
run brew services start ollama
PY="$(brew --prefix python@3.12 2>/dev/null || echo /opt/homebrew/opt/python@3.12)/bin/python3.12"

say "3/8 Copy core + adapters to $DEST"
run mkdir -p "$DEST/requests/inbox" "$DEST/requests/ingested" "$DEST/data" "$DEST/logs" "$DEST/tests" "$DEST/bin" "$DEST/adapters"
for f in kernel.py state.py app.py generate_config.py state.schema.json inventory.json requirements.txt README.md install.sh uninstall.sh tests/test_harness.py; do
  [ -f "$SRC/$f" ] && { [ "$SRC/$f" -ef "$DEST/$f" ] || run cp "$SRC/$f" "$DEST/$f"; }
done
if [ ! "$SRC" -ef "$DEST" ]; then
  run rsync -a --exclude adapter.json --exclude __pycache__ "$SRC/adapters/" "$DEST/adapters/"                       # adapter code: always updated
  run rsync -a --ignore-existing --include '*/' --include adapter.json --exclude '*' "$SRC/adapters/" "$DEST/adapters/"  # manifests: only if new
  run rsync -a --delete --exclude .build "$SRC/LocalHarnessApp/" "$DEST/LocalHarnessApp/"
fi
run chmod +x "$DEST/adapters/mac-operator/run.sh"
[ -e "$DEST/.env" ] || { run touch "$DEST/.env"; run chmod 600 "$DEST/.env"; }

say "4/8 Python venv + config"
[ -x "$DEST/.venv/bin/python" ] || run "$PY" -m venv "$DEST/.venv"
run "$DEST/.venv/bin/pip" install -q --upgrade pip
run "$DEST/.venv/bin/pip" install -q -r "$DEST/requirements.txt"
[ -f "$DEST/harness.config.json" ] || run sh -c "cd '$DEST' && '$DEST/.venv/bin/python' generate_config.py"
if [ -n "${HARNESS_MODEL:-}" ] && ! grep -q '^LLM_MODEL=' "$DEST/.env" 2>/dev/null; then run sh -c "echo 'LLM_MODEL=$HARNESS_MODEL' >> '$DEST/.env'"; fi

say "5/8 Pull local models (one-time download)"
if [ "${SKIP_PULL:-0}" != 1 ] && [ "$DRY" != 1 ]; then
  for i in $(seq 1 30); do curl -fs http://127.0.0.1:11434/api/tags >/dev/null && break; sleep 1; done
  MODEL="${HARNESS_MODEL:-$(grep '^LLM_MODEL=' "$DEST/.env" 2>/dev/null | cut -d= -f2)}"
  [ -n "$MODEL" ] || MODEL="$("$DEST/.venv/bin/python" -c 'import json,re,sys;m=json.load(open(sys.argv[1]))["config"]["model"];print(re.sub(r"^\$\{[A-Z_]+:-(.*)\}$",r"\1",m))' "$DEST/adapters/ollama/adapter.json")"
  ollama pull "$MODEL"
  ollama pull nomic-embed-text
else echo "+ ollama pull <model> && ollama pull nomic-embed-text (skipped)"; fi

bundle() {  # bundle <app path> <executable> <bundle id> <name> <extra plist keys>
  run mkdir -p "$1/Contents/MacOS"
  run cp "$BIN/$2" "$1/Contents/MacOS/$2"
  if [ "$DRY" != 1 ]; then cat > "$1/Contents/Info.plist" <<INFO
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>$4</string><key>CFBundleDisplayName</key><string>$4</string>
  <key>CFBundleIdentifier</key><string>$3</string><key>CFBundleExecutable</key><string>$2</string>
  <key>CFBundlePackageType</key><string>APPL</string><key>CFBundleShortVersionString</key><string>1.0</string><key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string><key>NSHighResolutionCapable</key><true/>
  <key>LSEnvironment</key><dict><key>HARNESS_HOME</key><string>$DEST</string></dict>
  $5
</dict></plist>
INFO
  fi
  run codesign --force --sign - "$1"     # ad-hoc signature for a locally built app
}

say "6/8 Build Swift products (swift build -c release)"
if [ "${SKIP_APP:-0}" != 1 ]; then
  if [ "$DRY" = 1 ] || xcrun --find swift >/dev/null 2>&1; then
    run sh -c "cd '$DEST/LocalHarnessApp' && xcrun swift build -c release"
    BIN="$DEST/LocalHarnessApp/.build/release"
    [ "$DRY" = 1 ] || BIN="$(cd "$DEST/LocalHarnessApp" && xcrun swift build -c release --show-bin-path)"
    run mkdir -p "$HOME/Applications"
    for b in harness-cli goal-progress-adapter mac-operator-adapter; do run cp "$BIN/$b" "$DEST/bin/$b"; done
    bundle "$APP" LocalHarness com.dain.localharness.app "Local Harness" ""
    bundle "$OPAPP" mac-operator-adapter com.dain.localharness.operator "Local Harness Operator" \
      "<key>LSUIElement</key><true/><key>NSAppleEventsUsageDescription</key><string>Local Harness Operator runs approved actions in your apps.</string>"
  else
    echo "BLOCKED: no Swift toolchain (install Xcode from the App Store, then re-run). Backend still installs; Swift adapters stay unloaded."
  fi
fi

say "7/8 Backend launchd agent ($LABEL, 127.0.0.1:$PORT)"
if [ "$DRY" != 1 ]; then
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$DEST/.venv/bin/python</string><string>$DEST/app.py</string><string>serve</string></array>
  <key>EnvironmentVariables</key><dict><key>HARNESS_HOME</key><string>$DEST</string><key>PATH</key><string>$DEST/.venv/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string></dict>
  <key>WorkingDirectory</key><string>$DEST</string>
  <key>RunAtLoad</key><true/><key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$DEST/logs/harness.log</string><key>StandardErrorPath</key><string>$DEST/logs/harness.log</string>
</dict></plist>
PLIST
fi
run launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
run launchctl bootstrap "gui/$(id -u)" "$PLIST"

say "8/8 Verify"
if [ "$DRY" != 1 ]; then
  for i in $(seq 1 30); do curl -fs "http://127.0.0.1:$PORT/api/health" >/dev/null && break; sleep 1; done
  curl -fs "http://127.0.0.1:$PORT/api/health" && echo
  if [ -x "$DEST/bin/harness-cli" ]; then HARNESS_HOME="$DEST" "$DEST/bin/harness-cli" status || true; HARNESS_HOME="$DEST" "$DEST/bin/harness-cli" adapters || true; fi
  echo "Listening sockets (expect 127.0.0.1 only):"; lsof -nP -iTCP:$PORT -sTCP:LISTEN || true
  [ -d "$APP" ] && open "$APP" || true
fi
cat <<DONE

Local Harness installed. Monitor: $APP · API: http://127.0.0.1:$PORT · state: $DEST/state.json · log: $DEST/events.jsonl
mac-operator: macOS only lets you grant these, once, to "Local Harness Operator" (System Settings > Privacy & Security):
  Accessibility (needed for the AX method + CGEvent clicks) · Screen Recording (OCR fallback) · Automation prompts appear on first AppleScript use.
  Until granted, mac-operator records each method as failed in state and the request reports BLOCKED/FAILED with that reason.
DONE
[ "$DRY" = 1 ] || [ ! -d "$OPAPP" ] || open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility" || true
__LH_EOF_8__
mkdir -p "$S/."
cat > "$S/uninstall.sh" <<'__LH_EOF_9__'
#!/bin/bash
# Stops the Local Harness backend agent and removes both app bundles. Keeps ~/LocalHarness (state, events, adapters, data) and Ollama models.
set -eu
LABEL="com.dain.localharness"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
rm -rf "$HOME/Applications/Local Harness.app" "$HOME/Applications/Local Harness Operator.app"
echo "Local Harness service and apps removed. Data kept in ${HARNESS_HOME:-$HOME/LocalHarness}."
__LH_EOF_9__
mkdir -p "$S/tests"
cat > "$S/tests/test_harness.py" <<'__LH_EOF_10__'
"""End-to-end tests: real core (kernel.py) + real adapters (Python + the Swift exec adapters if built) + real MCP stdio server.
The model is a MOCK OpenAI-compatible server (not a real LLM). Run: .venv/bin/python -m unittest discover -s tests -v"""
import json, os, shutil, socket, subprocess, sys, tempfile, threading, time, unittest, urllib.request, urllib.error
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HOME = tempfile.mkdtemp(prefix="lh-test-")
for f in ("kernel.py", "state.py", "app.py", "generate_config.py", "inventory.json", "state.schema.json"):
    shutil.copy(os.path.join(ROOT, f), HOME)
shutil.copytree(os.path.join(ROOT, "adapters"), os.path.join(HOME, "adapters"))
os.makedirs(os.path.join(HOME, "docs")); os.makedirs(os.path.join(HOME, "bin"))
open(os.path.join(HOME, "docs", "swift.md"), "w").write("Swift reproducer: next step compile Landmarks in Xcode.")
PROJ = os.path.join(HOME, "sandbox-sources", "proj"); os.makedirs(os.path.join(PROJ, ".ai-spec"))
open(os.path.join(PROJ, "a.txt"), "w").write("old value\n"); open(os.path.join(PROJ, "gone.txt"), "w").write("delete me\n")
json.dump({"name": "proj", "test_command": "test -f a.txt && echo tests-ok"}, open(os.path.join(PROJ, ".ai-spec", "project.json"), "w"))
SWIFT_BIN = os.environ.get("SWIFT_BIN") or next((p for p in (os.path.join(ROOT, "LocalHarnessApp", ".build", "release"), os.path.join(ROOT, "LocalHarnessApp", ".build", "debug")) if os.path.exists(os.path.join(p, "goal-progress-adapter"))), "")
for b in ("goal-progress-adapter", "mac-operator-adapter", "harness-cli"):
    if os.path.exists(os.path.join(SWIFT_BIN, b)):
        shutil.copy(os.path.join(SWIFT_BIN, b), os.path.join(HOME, "bin", b))
HAVE_SWIFT = os.path.exists(os.path.join(HOME, "bin", "goal-progress-adapter"))
subprocess.run([sys.executable, "generate_config.py", "--ram-gb", "16"], cwd=HOME, check=True, capture_output=True)
SCRIPT = []

class Mock(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self): self._j({"data": [{"id": "mock"}]})
    def do_POST(self):
        self.rfile.read(int(self.headers["Content-Length"]))
        if self.path.endswith("/embeddings"): return self._j({"error": "none"}, 404)
        item = SCRIPT.pop(0) if SCRIPT else "ERR"
        if item == "ERR": return self._j({"error": "model down"}, 500)
        self._j({"choices": [{"message": item}]})
    def _j(self, o, code=200):
        b = json.dumps(o).encode(); self.send_response(code); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)

MOCK = ThreadingHTTPServer(("127.0.0.1", 0), Mock); threading.Thread(target=MOCK.serve_forever, daemon=True).start()
def patch(aid, fn):
    p = os.path.join(HOME, "adapters", aid, "adapter.json"); m = json.load(open(p)); fn(m); json.dump(m, open(p, "w"))
patch("file-index", lambda m: m["config"].update(roots=[os.path.join(HOME, "docs")]))
patch("mcp-stdio", lambda m: m["config"]["servers"]["files"].update(command=sys.executable))
patch("verified-action-agent", lambda m: m["config"].update(seed_requests_on_first_start=False, retry_backoff_s=0, max_attempts=2))
s = socket.socket(); s.bind(("127.0.0.1", 0)); PORT = s.getsockname()[1]; s.close()
MOCKURL = f"http://127.0.0.1:{MOCK.server_address[1]}/v1"
os.environ.update(HARNESS_HOME=HOME, HARNESS_PORT=str(PORT), LLM_BASE_URL=MOCKURL, LLM_MODEL="mock", EMBED_BASE_URL=MOCKURL)
sys.path.insert(0, HOME); sys.path.insert(0, os.path.join(HOME, "adapters", "_lib"))
import kernel, lh  # noqa: E402

def tc(name, args): return {"role": "assistant", "content": "", "tool_calls": [{"id": "c1", "type": "function", "function": {"name": name, "arguments": json.dumps(args)}}]}
def final(status): return {"role": "assistant", "content": json.dumps({"status": status, "actual_result": "r", "next_action": "n", "evidence": []})}

class T(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.k = kernel.Kernel(HOME, tick_s=0.5, poll_s=0.2)
        threading.Thread(target=cls.k.run, daemon=True).start()
        cls.core = cls.k.core
        cls.until(lambda st: st["index"]["status"] == "ok" and st.get("mcp", {}).get("files", {}).get("status") == "ok", 60)
    @classmethod
    def until(cls, pred, timeout=30):
        end = time.time() + timeout
        while time.time() < end:
            st = cls.core.read()
            if pred(st): return st
            time.sleep(0.2)
        raise AssertionError("timeout; state=" + json.dumps(cls.core.read())[:3000])
    def submit(self, goal):
        r = lh.new_request(goal); self.core.mutate("cli", [lh.mut("set", f"requests.{r['id']}", r)], "request.created"); return r["id"]
    def api(self, path, method="GET", token=None):
        h = {"Authorization": "Bearer " + token} if token else {}
        req = urllib.request.Request(f"http://127.0.0.1:{PORT}{path}", method=method, headers=h, data=b"" if method == "POST" else None)
        try:
            with urllib.request.urlopen(req) as r: return r.status, json.loads(r.read())
        except urllib.error.HTTPError as e: return e.code, json.loads(e.read())

    def test_01_adapters_discovered_and_core_only_stores(self):
        st = self.core.read()
        expected = {"ollama", "mcp-stdio", "file-index", "verified-action-agent", "inbox-folder", "http-api"} | ({"goal-progress", "mac-operator"} if HAVE_SWIFT else set())
        self.assertTrue(expected <= {k for k, v in st["adapters"].items() if v["status"] == "loaded"}, st["adapters"])
        self.assertEqual(st["core"]["status"], "running"); self.assertEqual(len(st["goals"]), 4)
        self.assertEqual(st["index"]["files_total"], 1); self.assertEqual(st["mcp"]["honcho"]["status"], "disabled")
    @unittest.skipUnless(HAVE_SWIFT, "Swift exec adapters not built")
    def test_02_swift_exec_adapters(self):
        st = self.until(lambda s: "goals_progress" in s and "mac" in s["mcp"])
        self.assertIn("personal-model", st["goals_progress"])
        self.assertEqual(st["mcp"]["mac"]["status"], "error")   # Linux: operator reports macOS-only
    def test_03_request_done_with_evidence(self):
        SCRIPT[:] = [tc("files__search_files", {"query": "Swift reproducer"}), final("DONE")]
        rid = self.submit("find swift notes")
        st = self.until(lambda s: s["requests"][rid]["status"] in ("DONE", "FAILED"))
        self.assertEqual(st["requests"][rid]["status"], "DONE"); self.assertIn("swift.md", " ".join(st["requests"][rid]["evidence"]))
        types = [e["type"] for e in self.core.events(0, 100000) if e["data"].get("request_id") == rid]
        for t in ("request.created", "request.running", "llm.done", "tool.done", "agent.step", "request.finished"):
            self.assertIn(t, types)
    def test_04_done_without_evidence_rejected(self):
        SCRIPT[:] = [final("DONE")]
        rid = self.submit("claim done")
        st = self.until(lambda s: s["requests"][rid]["status"] in ("DONE", "FAILED"))
        self.assertEqual(st["requests"][rid]["status"], "FAILED")
    @unittest.skipUnless(HAVE_SWIFT, "mac-operator not built")
    def test_05_mac_operator_approval_via_api(self):
        SCRIPT[:] = [tc("mac__press", {"app": "Finder", "role": "AXButton", "title": "Back"})]
        rid = self.submit("press back in Finder")
        st = self.until(lambda s: s["requests"][rid]["status"] == "BLOCKED")
        tid = st["requests"][rid]["waiting_tools"][0]
        self.assertEqual(st["tool_calls"][tid]["status"], "needs_approval"); self.assertEqual(st["agent"]["status"], "waiting_approval")
        tok = open(os.path.join(HOME, ".api_token")).read().strip()
        self.assertEqual(self.api(f"/api/approvals/{tid}/approve", "POST")[0], 401)
        self.assertEqual(self.api("/api/requests", "POST", tok)[0], 405)
        SCRIPT[:] = [final("FAILED")]
        self.assertEqual(self.api(f"/api/approvals/{tid}/approve", "POST", tok)[0], 200)
        st = self.until(lambda s: s["tool_calls"][tid]["status"] in ("done", "failed") and s["requests"][rid]["status"] == "FAILED")
        t = st["tool_calls"][tid]
        self.assertEqual([a["method"] for a in t["attempts"]], ["accessibility", "applescript", "shortcuts", "ocr_cgevent"])
        self.assertIsNone(t["method_used"]); self.assertTrue(t["decided_by"].startswith("Dain via"))
    @unittest.skipUnless(HAVE_SWIFT, "mac-operator not built")
    def test_06_mac_operator_refuses_unapproved_risky(self):
        self.core.mutate("cli", [lh.mut("set", "tool_calls.rogue1", {"id": "rogue1", "request_id": None, "call_id": "x", "server": "mac", "tool": "type", "arguments": {"value": "rm -rf"}, "status": "queued"})])
        st = self.until(lambda s: s["tool_calls"]["rogue1"]["status"] != "queued")
        self.assertEqual(st["tool_calls"]["rogue1"]["status"], "needs_approval")
    def test_07_deny_via_cli(self):
        SCRIPT[:] = [tc("mac__open_app", {"app": "Terminal"})] if HAVE_SWIFT else [tc("other__x", {})]
        rid = self.submit("open terminal")
        st = self.until(lambda s: s["requests"][rid]["status"] == "BLOCKED")
        tid = st["requests"][rid]["waiting_tools"][0]
        r = subprocess.run([sys.executable, "app.py", "deny", tid], cwd=HOME, capture_output=True, text=True, env=os.environ); self.assertEqual(r.returncode, 0, r.stderr)
        st = self.until(lambda s: s["requests"][rid]["status"] == "FAILED")
        self.assertIn("Denied", st["requests"][rid]["next_action"])
    def test_08_writes_enforced(self):
        with self.assertRaises(PermissionError):
            self.core.mutate("http-api", [lh.mut("set", "requests.x.status", "DONE")])
    def test_09_hot_load_and_unload(self):
        dst = os.path.join(HOME, "adapters", "my-adapter"); shutil.copytree(os.path.join(HOME, "adapters", "_template"), dst)
        self.until(lambda s: s["adapters"].get("my-adapter", {}).get("status") == "loaded")
        shutil.rmtree(dst)
        self.until(lambda s: s["adapters"]["my-adapter"]["status"] == "unloaded")
    def test_10_infra_error_retry_then_report(self):
        SCRIPT[:] = ["ERR", "ERR"]
        rid = self.submit("model is down")
        st = self.until(lambda s: s["requests"][rid]["attempts"] == 2 and s["requests"][rid]["status"] == "FAILED" and not s["requests"][rid].get("retry_after"))
        self.assertTrue(any(rid in n["text"] for n in st["notifications"]))
    def test_11_event_log_append_only(self):
        evs = self.core.events(0, 100000); seqs = [e["seq"] for e in evs]
        self.assertEqual(seqs, sorted(set(seqs))); self.assertEqual(seqs[-1], self.core.read()["revision"])
    def test_12_read_api(self):
        code, st = self.api("/api/state"); self.assertEqual(code, 200); self.assertNotIn("conversations", st)
        code, evs = self.api("/api/events?after=0&limit=5"); self.assertEqual((code, len(evs)), (200, 5))

    @unittest.skipUnless(os.path.exists(os.path.join(HOME, "bin", "harness-cli")), "harness-cli not built")
    def test_16_swift_cli_reads_live_state(self):
        env = dict(os.environ, HARNESS_URL=f"http://127.0.0.1:{PORT}")
        out = subprocess.run([os.path.join(HOME, "bin", "harness-cli"), "status"], env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr); self.assertIn("core=running", out.stdout); self.assertIn("sandbox", out.stdout)
        out = subprocess.run([os.path.join(HOME, "bin", "harness-cli"), "tools"], env=env, capture_output=True, text=True, timeout=60)
        self.assertIn("files__search_files", out.stdout, out.stdout + out.stderr)
        out = subprocess.run([os.path.join(HOME, "bin", "harness-cli"), "state"], env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual(out.returncode, 0, out.stderr[-2000:]); self.assertIn('"steps"', out.stdout)

    def test_99_state_events_manifests_match_schema(self):
        try: import jsonschema
        except ImportError: self.skipTest("jsonschema not installed")
        sch = json.load(open(os.path.join(HOME, "state.schema.json")))
        jsonschema.validate(self.core.read(), sch)
        for e in self.core.events(0, 100000): jsonschema.validate(e, {**sch["$defs"]["event"], "$defs": sch["$defs"]})
        for d in os.listdir(os.path.join(HOME, "adapters")):
            mp = os.path.join(HOME, "adapters", d, "adapter.json")
            if os.path.exists(mp) and not d.startswith("_lib"): jsonschema.validate(json.load(open(mp)), sch["$defs"]["adapter_manifest"])

    def tool(self, tid, server, tool, args, rid=None):
        self.core.mutate("cli", [lh.mut("set", f"tool_calls.{tid}", {"id": tid, "request_id": rid, "call_id": tid, "server": server, "tool": tool, "arguments": args, "status": "queued", "requested_at": lh.now()})])
        return self.until(lambda s: s["tool_calls"][tid]["status"] not in ("queued", "running", "approved"), 120)["tool_calls"][tid]

    @unittest.skipUnless(shutil.which("bwrap"), "bubblewrap not installed")
    def test_14_sandbox_run_diff_isolation_and_approved_promotion(self):
        st = self.core.read(); self.assertEqual(st["mcp"]["sandbox"]["engine"], "bwrap")
        cmd = ("sed -i s/old/new/ a.txt && rm gone.txt && echo hi > new.txt && "
               "(python3 -c \"import socket;socket.create_connection(('1.1.1.1',53),3)\" 2>/dev/null && echo NET-OPEN || echo NET-BLOCKED) && "
               f"(touch {PROJ}/escape.txt 2>/dev/null && echo WRITE-ESCAPED || echo WRITE-BLOCKED) && "
               f"(cat {HOME}/.api_token 2>/dev/null | wc -c)")
        t = self.tool("sb1", "sandbox", "run", {"source": PROJ, "command": cmd})
        self.assertEqual(t["status"], "done", t.get("result")); self.assertEqual(t["method_used"], "bwrap")
        r = json.loads(t["result"]); sb = self.core.read()["sandboxes"][r["sandbox_id"]]
        self.assertIn("NET-BLOCKED", sb["output_tail"]); self.assertIn("WRITE-BLOCKED", sb["output_tail"]); self.assertNotIn("ESCAPED", sb["output_tail"])
        self.assertEqual(sb["output_tail"].strip().splitlines()[-1].strip(), "0")          # .api_token hidden inside the sandbox
        self.assertEqual((sb["diff"]["added"], sb["diff"]["modified"], sb["diff"]["deleted"]), (["new.txt"], ["a.txt"], ["gone.txt"]))
        self.assertIn("+new value", open(os.path.join(sb["artifact_dir"], "diff.patch")).read())
        self.assertEqual(open(os.path.join(PROJ, "a.txt")).read(), "old value\n")               # real files untouched
        self.assertFalse(os.path.exists(os.path.join(PROJ, "escape.txt")))
        p = self.tool("sb2", "sandbox", "promote", {"sandbox_id": sb["id"]})
        self.assertEqual(p["status"], "needs_approval")                                         # promotion always needs approval
        self.assertEqual(open(os.path.join(PROJ, "a.txt")).read(), "old value\n")
        tok = open(os.path.join(HOME, ".api_token")).read().strip()
        self.assertEqual(self.api("/api/approvals/sb2/approve", "POST", tok)[0], 200)
        st = self.until(lambda s: s["tool_calls"]["sb2"]["status"] in ("done", "failed"))
        self.assertEqual(st["tool_calls"]["sb2"]["status"], "done", st["tool_calls"]["sb2"].get("result"))
        self.assertEqual(open(os.path.join(PROJ, "a.txt")).read(), "new value\n")
        self.assertTrue(os.path.exists(os.path.join(PROJ, "new.txt"))); self.assertFalse(os.path.exists(os.path.join(PROJ, "gone.txt")))
        self.assertEqual(open(os.path.join(st["sandboxes"][sb["id"]]["promotion"]["backup"], "a.txt")).read(), "old value\n")
        # promoting a sandbox whose source changed underneath it is refused
        t3 = self.tool("sb3", "sandbox", "run", {"source": PROJ, "command": "echo x >> a.txt"})
        sid3 = json.loads(t3["result"])["sandbox_id"]; open(os.path.join(PROJ, "a.txt"), "a").write("edited by Dain\n")
        self.core.mutate("cli", [lh.mut("set", "tool_calls.sb4", {"id": "sb4", "request_id": None, "call_id": "sb4", "server": "sandbox", "tool": "promote", "arguments": {"sandbox_id": sid3}, "status": "approved", "decided_by": "test"})])
        st = self.until(lambda s: s["tool_calls"]["sb4"]["status"] in ("done", "failed"))
        self.assertEqual(st["tool_calls"]["sb4"]["status"], "failed"); self.assertEqual(st["sandboxes"][sid3]["promotion"]["status"], "conflict")

    @unittest.skipUnless(shutil.which("bwrap"), "bubblewrap not installed")
    def test_15_ordered_step_timeline(self):
        SCRIPT[:] = [tc("files__search_files", {"query": "Swift reproducer"}), tc("sandbox__run", {"source": PROJ}), final("DONE")]
        rid = self.submit("search notes then test the project in a sandbox")
        st = self.until(lambda s: s["requests"][rid]["status"] in ("DONE", "FAILED") and len((s.get("steps") or {}).get(rid, [])) >= 6, 60)
        steps = st["steps"][rid]
        self.assertEqual([s["seq"] for s in steps], list(range(1, len(steps) + 1)))
        self.assertEqual([s["action"] for s in steps], ["model step 1", "files__search_files", "model step 2", "sandbox__run", "model step 3", "finish DONE"])
        self.assertEqual([s["adapter"] for s in steps], ["ollama", "mcp-stdio", "ollama", "sandbox", "ollama", "verified-action-agent"])
        self.assertEqual(steps[3]["method"], "bwrap"); self.assertTrue(all(s["status"] == "done" for s in steps))
        self.assertTrue(all(s["ended_at"] and s["duration_ms"] is not None for s in steps))

if __name__ == "__main__":
    unittest.main()
__LH_EOF_10__
mkdir -p "$S/LocalHarnessApp"
cat > "$S/LocalHarnessApp/Package.swift" <<'__LH_EOF_11__'
// swift-tools-version:6.0
// Local Harness: STATE-IS-TRUTH monitor. SwiftUI app (macOS) + MonitorUI library (macOS/iOS/iPadOS) + Swift core + MCP diagnostics CLI.
import PackageDescription

let package = Package(
    name: "LocalHarness",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .executable(name: "LocalHarness", targets: ["LocalHarness"]),
        .executable(name: "harness-cli", targets: ["harness-cli"]),
        .executable(name: "goal-progress-adapter", targets: ["goal-progress-adapter"]),   // example exec adapter
        .executable(name: "mac-operator-adapter", targets: ["mac-operator-adapter"]),     // Mac operation adapter (AX -> AppleScript -> Shortcuts -> OCR+CGEvent)
        .library(name: "HarnessCore", targets: ["HarnessCore"]),
        .library(name: "MonitorUI", targets: ["MonitorUI"]),   // add this to an iPhone/iPad app target
    ],
    dependencies: [
        // Official MCP Swift SDK, https://github.com/modelcontextprotocol/swift-sdk (used by harness-cli for MCP diagnostics; macOS/Linux only)
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "0.12.1"),
        .package(url: "https://github.com/apple/swift-system.git", from: "1.0.0"),
    ],
    targets: [
        .target(name: "HarnessCore"),
        .target(name: "MonitorUI", dependencies: ["HarnessCore"]),
        .target(name: "HarnessMCP", dependencies: ["HarnessCore", .product(name: "MCP", package: "swift-sdk"), .product(name: "SystemPackage", package: "swift-system")]),
        .executableTarget(name: "harness-cli", dependencies: ["HarnessCore", "HarnessMCP"]),
        .executableTarget(name: "goal-progress-adapter", dependencies: ["HarnessCore"]),
        .executableTarget(name: "mac-operator-adapter", dependencies: ["HarnessCore"]),
        .executableTarget(name: "LocalHarness", dependencies: ["HarnessCore", "MonitorUI"]),
        .testTarget(name: "HarnessCoreTests", dependencies: ["HarnessCore"]),
    ]
)
__LH_EOF_11__
mkdir -p "$S/LocalHarnessApp"
cat > "$S/LocalHarnessApp/Package.resolved" <<'__LH_EOF_12__'
{
  "originHash" : "897114af5237499a6a105b29502a60f1e94e903d27a302d18d4f520e6866419f",
  "pins" : [
    {
      "identity" : "eventsource",
      "kind" : "remoteSourceControl",
      "location" : "https://github.com/mattt/eventsource.git",
      "state" : {
        "revision" : "c3c9534a38895f13a6fd929ea18619c97f889631",
        "version" : "1.6.1"
      }
    },
    {
      "identity" : "swift-atomics",
      "kind" : "remoteSourceControl",
      "location" : "https://github.com/apple/swift-atomics.git",
      "state" : {
        "revision" : "0442cb5a3f98ab802acb777929fdb446bda11a34",
        "version" : "1.3.1"
      }
    },
    {
      "identity" : "swift-collections",
      "kind" : "remoteSourceControl",
      "location" : "https://github.com/apple/swift-collections.git",
      "state" : {
        "revision" : "88754449ab766a739610b660e117762115fabc9c",
        "version" : "1.7.6"
      }
    },
    {
      "identity" : "swift-log",
      "kind" : "remoteSourceControl",
      "location" : "https://github.com/apple/swift-log.git",
      "state" : {
        "revision" : "c7413d967b97aae67c46452bf7645bdb7b200e8e",
        "version" : "1.17.2"
      }
    },
    {
      "identity" : "swift-nio",
      "kind" : "remoteSourceControl",
      "location" : "https://github.com/apple/swift-nio.git",
      "state" : {
        "revision" : "b003027fc38b649a43e9aad77c3d4e4a2c5b6997",
        "version" : "2.105.2"
      }
    },
    {
      "identity" : "swift-sdk",
      "kind" : "remoteSourceControl",
      "location" : "https://github.com/modelcontextprotocol/swift-sdk.git",
      "state" : {
        "revision" : "a0ae212ebf6eab5f754c3129608bc5557637e605",
        "version" : "0.12.1"
      }
    },
    {
      "identity" : "swift-system",
      "kind" : "remoteSourceControl",
      "location" : "https://github.com/apple/swift-system.git",
      "state" : {
        "revision" : "640e5755b5826f4437eaeedd366fd776737db62c",
        "version" : "1.9.0"
      }
    }
  ],
  "version" : 3
}
__LH_EOF_12__
mkdir -p "$S/adapters/_lib"
cat > "$S/adapters/_lib/lh.py" <<'__LH_EOF_13__'
"""Shared helpers for the bundled Python adapters (NOT part of the core). HTTP, file index, MCP stdio client."""
import asyncio, fnmatch, json, math, os, re, sqlite3, struct, time, urllib.request
from contextlib import AsyncExitStack

HOME = os.environ.get("HARNESS_HOME") or os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

def http_json(url, payload=None, headers=None, timeout=600):
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(url, data=data, headers={"Content-Type": "application/json", **(headers or {})})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read())

def glob_any(patterns, s):
    return any(fnmatch.fnmatchcase(s, p) for p in patterns)

# ---------- file index (SQLite + local embeddings, keyword fallback) ----------
def db(path):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    c = sqlite3.connect(path, timeout=30)
    c.execute("PRAGMA journal_mode=WAL")
    c.execute("CREATE TABLE IF NOT EXISTS files(path TEXT PRIMARY KEY, mtime REAL)")
    c.execute("CREATE TABLE IF NOT EXISTS chunks(id INTEGER PRIMARY KEY, path TEXT, idx INT, text TEXT, vec BLOB)")
    c.execute("CREATE VIRTUAL TABLE IF NOT EXISTS fts USING fts5(text, path UNINDEXED, chunk_id UNINDEXED)")
    return c

def embed(e, texts):
    try:
        r = http_json(e["base_url"].rstrip("/") + "/embeddings", {"model": e["model"], "input": texts}, timeout=120)
        return [d["embedding"] for d in r["data"]]
    except Exception:
        return None

def pack(v): return struct.pack(f"{len(v)}f", *v)
def unpack(b): return struct.unpack(f"{len(b)//4}f", b)

def iter_files(ix):
    n = 0
    for root in ix["roots"]:
        if not os.path.isdir(root):
            continue
        for d, dirs, files in os.walk(root):
            dirs[:] = [x for x in dirs if x not in ix["skip_dirs"] and not x.startswith(".")]
            for f in files:
                p = os.path.join(d, f)
                if os.path.splitext(f)[1].lower() in ix["extensions"] and os.path.getsize(p) <= ix["max_bytes"]:
                    yield p; n += 1
                    if n >= ix["max_files"]:
                        return

def build_index(ix, emb, dbpath):
    c = db(dbpath); t0 = time.time(); added = skipped = 0; used = None; seen = set()
    for p in iter_files(ix):
        seen.add(p); m = os.path.getmtime(p)
        row = c.execute("SELECT mtime FROM files WHERE path=?", (p,)).fetchone()
        if row and row[0] == m:
            skipped += 1; continue
        try:
            text = open(p, encoding="utf-8", errors="ignore").read()
        except OSError:
            continue
        size = ix["chunk_chars"]
        chunks = [text[i:i + size] for i in range(0, max(len(text), 1), size)] or [""]
        vecs = embed(emb, chunks) if used is not False else None
        if used is None:
            used = vecs is not None
        ids = [r[0] for r in c.execute("SELECT id FROM chunks WHERE path=?", (p,))]
        c.executemany("DELETE FROM fts WHERE chunk_id=?", [(i,) for i in ids]); c.execute("DELETE FROM chunks WHERE path=?", (p,))
        for i, ch in enumerate(chunks):
            cur = c.execute("INSERT INTO chunks(path, idx, text, vec) VALUES(?,?,?,?)", (p, i, ch, pack(vecs[i]) if vecs else None))
            c.execute("INSERT INTO fts(text, path, chunk_id) VALUES(?,?,?)", (ch, p, cur.lastrowid))
        c.execute("INSERT OR REPLACE INTO files VALUES(?,?)", (p, m)); added += 1
    for (p,) in c.execute("SELECT path FROM files").fetchall():
        if p not in seen:
            ids = [r[0] for r in c.execute("SELECT id FROM chunks WHERE path=?", (p,))]
            c.executemany("DELETE FROM fts WHERE chunk_id=?", [(i,) for i in ids])
            c.execute("DELETE FROM chunks WHERE path=?", (p,)); c.execute("DELETE FROM files WHERE path=?", (p,))
    c.commit()
    return {"indexed_or_updated": added, "unchanged": skipped, "files_total": c.execute("SELECT COUNT(*) FROM files").fetchone()[0],
            "embeddings": bool(used), "seconds": round(time.time() - t0, 2)}

def search(emb, dbpath, query, k=5):
    c = db(dbpath); out = []
    qv = embed(emb, [query])
    if qv:
        q = qv[0]; qn = math.sqrt(sum(x * x for x in q)) or 1; scored = []
        for p, i, t, v in c.execute("SELECT path, idx, text, vec FROM chunks WHERE vec IS NOT NULL").fetchall():
            v = unpack(v); scored.append((sum(a * b for a, b in zip(q, v)) / (qn * (math.sqrt(sum(x * x for x in v)) or 1)), p, i, t))
        scored.sort(reverse=True)
        out = [{"path": p, "chunk": i, "score": round(s, 4), "snippet": t[:400], "mode": "embedding"} for s, p, i, t in scored[:k]]
    if not out:
        terms = " OR ".join('"%s"' % w.replace('"', "") for w in re.findall(r"\w+", query)) or '""'
        out = [{"path": p, "chunk": i, "snippet": t[:400], "mode": "keyword"} for p, i, t in
               c.execute("SELECT c.path, c.idx, c.text FROM fts JOIN chunks c ON c.id = fts.chunk_id WHERE fts MATCH ? ORDER BY rank LIMIT ?", (terms, k)).fetchall()]
    return out

# ---------- MCP stdio client (official mcp SDK) ----------
async def _with_session(spec, fn):
    from mcp import ClientSession, StdioServerParameters
    from mcp.client.stdio import stdio_client
    params = StdioServerParameters(command=spec["command"], args=spec.get("args", []), env={**os.environ, **spec.get("env", {})})
    async with AsyncExitStack() as st:
        r, w = await st.enter_async_context(stdio_client(params))
        s = await st.enter_async_context(ClientSession(r, w))
        await s.initialize()
        return await fn(s)

def list_tools(spec):
    async def go():
        res = await _with_session(spec, lambda s: s.list_tools())
        return [{"name": t.name, "description": t.description or "", "input_schema": getattr(t, "input_schema", None) or getattr(t, "inputSchema", None)} for t in res.tools]
    return asyncio.run(asyncio.wait_for(go(), 60))

def call_tool(spec, tool, arguments):
    async def go():
        r = await _with_session(spec, lambda s: s.call_tool(tool, arguments or {}))
        text = "\n".join(getattr(c, "text", "") for c in getattr(r, "content", []) or [])
        return {"is_error": bool(getattr(r, "isError", False) or getattr(r, "is_error", False)), "text": text}
    return asyncio.run(asyncio.wait_for(go(), 120))

def mut(op, path, value=None, event=None, data=None, **kw):
    """Build one mutation for Core.mutate(). Event data via data={...} and/or keyword args."""
    data = {**(data or {}), **kw}
    m = {"op": op, "path": path, "value": value}
    if event:
        m["event"] = event
    if data:
        m["data"] = data
    return m

def now(): return time.strftime("%Y-%m-%dT%H:%M:%S%z")


# Request shape (Dain's VerifiedAction + harness bookkeeping), shared by request sources and the agent.
import uuid
def new_request(goal, primitive="DECIDE NEXT", goal_id=None, source=None, rid=None, **extra):
    r = {"id": rid or uuid.uuid4().hex[:8], "primitive": primitive, "goal_id": goal_id, "goal": goal, "current_state": "No evidence collected yet.",
         "known_solution": None, "source": source, "required_inputs": [], "action": None, "expected_result": "A VerifiedAction record with evidence and one next_action.",
         "actual_result": None, "status": "READY", "evidence": [], "next_action": None, "attempts": 0, "retry_after": None, "last_error": None,
         "waiting_tools": [], "step": 0, "ok_calls": 0, "nudged": False, "created_at": now(), "updated_at": now()}
    r.update({k: v for k, v in extra.items() if v is not None})
    return r
__LH_EOF_13__
mkdir -p "$S/adapters/_template"
cat > "$S/adapters/_template/README.md" <<'__LH_EOF_14__'
# Writing a Local Harness adapter

The core (`kernel.py` + `state.py`) is closed: it only stores state, runs the reactive loop and writes the event log. Every capability is an adapter in `adapters/<id>/`:

| file | purpose |
|---|---|
| `adapter.json` | manifest: `id` (= folder name), `kind` (`python` or `exec`), `entry`, `subscribes` (state-key globs plus `core.started` / `tick`), `writes` (path globs the core will allow), `config` (`${ENV}` expanded), `enabled` |
| `adapter.py` | `kind: python`: `class Adapter(manifest, core)` with `react(change, state) -> [mutation]` and optional `start()` / `stop()` |
| any executable | `kind: exec`: a long-running process. The core writes one JSON line per change to stdin, `{"change": {...}, "state": {...}}`, and reads one JSON line back, `{"mutations": [...]}`. The manifest `config` arrives in the `ADAPTER_CONFIG` env var. Any language works. Swift: implement `HarnessCore.Adapter` and call `ExecAdapterHost.run(MyAdapter())`. See `adapters/goal-progress`. |

Mutations: `{"op": "set" | "merge" | "append" | "delete", "path": "requests.ab12.status", "value": ..., "event": "type", "data": {...}}`.
The core applies each batch atomically, bumps `revision` and appends one event to `events.jsonl`. If a path isn't allowed by `writes`, the batch is rejected and `adapters.<id>.status` becomes `error`.

Hot reload: when you save `adapter.json`, the adapter reloads within `tick_s`. Removing the folder unloads it. An adapter that throws errors is marked `error` in state, and the core keeps running.
__LH_EOF_14__
mkdir -p "$S/adapters/_template"
cat > "$S/adapters/_template/adapter.json" <<'__LH_EOF_15__'
{
  "id": "my-adapter",
  "version": "0.1.0",
  "kind": "python",
  "entry": "adapter.py",
  "provides": ["what-this-adds"],
  "description": "Copy this folder to adapters/<id>/ (folder name == id). Folders starting with _ are ignored. Saving adapter.json hot-(re)loads it.",
  "subscribes": ["core.started", "tick", "requests.*.status"],
  "writes": ["notifications"],
  "enabled": true,
  "config": {"example_setting": "${MY_ENV_VAR:-default}"}
}
__LH_EOF_15__
mkdir -p "$S/adapters/_template"
cat > "$S/adapters/_template/adapter.py" <<'__LH_EOF_16__'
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
__LH_EOF_16__
mkdir -p "$S/adapters/file-index"
cat > "$S/adapters/file-index/adapter.json" <<'__LH_EOF_17__'
{
  "id": "file-index",
  "version": "1.0.0",
  "kind": "python",
  "entry": "adapter.py",
  "provides": ["index"],
  "description": "Indexes Dain's files into SQLite with local nomic-embed-text embeddings (keyword fallback). Runs when state.index.status is never/requested. Search is exposed to models through files_mcp_server.py (via mcp-stdio).",
  "subscribes": ["core.started", "index.status"],
  "writes": ["index", "index.*"],
  "config": {
    "db": "${HARNESS_HOME}/data/index.sqlite",
    "embeddings": {"base_url": "${EMBED_BASE_URL:-http://127.0.0.1:11434/v1}", "model": "${EMBED_MODEL:-nomic-embed-text}"},
    "roots": ["${HOME}/Documents", "${HOME}/code", "${HOME}/Desktop"],
    "extensions": [".md", ".txt", ".py", ".swift", ".ts", ".js", ".json", ".yaml", ".yml", ".toml", ".html", ".sh"],
    "skip_dirs": ["node_modules", ".git", ".venv", "venv", "dist", "build", "DerivedData", "Library"],
    "max_files": 5000, "max_bytes": 400000, "chunk_chars": 1500
  }
}
__LH_EOF_17__
mkdir -p "$S/adapters/file-index"
cat > "$S/adapters/file-index/adapter.py" <<'__LH_EOF_18__'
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
__LH_EOF_18__
mkdir -p "$S/adapters/file-index"
cat > "$S/adapters/file-index/files_mcp_server.py" <<'__LH_EOF_19__'
"""Read-only MCP server over the file index + canonical state. Started by the mcp-stdio adapter."""
import json, os, sys
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(HERE), "_lib"))
sys.path.insert(0, os.path.dirname(os.path.dirname(HERE)))
import lh
from state import expand_env
from mcp.server.mcpserver import MCPServer

HOME = os.environ.get("HARNESS_HOME") or os.path.dirname(os.path.dirname(HERE))
os.environ.setdefault("HARNESS_HOME", HOME)
def cfg(): return expand_env(json.load(open(os.path.join(HERE, "adapter.json")))["config"])
server = MCPServer("local-harness-files")

@server.tool()
def search_files(query: str, k: int = 5) -> str:
    """Search Dain's indexed files (local embeddings, keyword fallback). Returns path + snippet."""
    c = cfg(); return json.dumps(lh.search(c["embeddings"], c["db"], query, min(max(k, 1), 20)), indent=1)

@server.tool()
def read_file(path: str, max_chars: int = 8000) -> str:
    """Read a text file, only inside the configured index roots."""
    real = os.path.realpath(os.path.expanduser(path))
    roots = [os.path.realpath(r) for r in cfg()["roots"]]
    if not any(real == r or real.startswith(r + os.sep) for r in roots):
        return "DENIED: path is outside the allowed roots"
    if any(s in os.path.basename(real).lower() for s in (".env", "key", "secret", "token", "passw", "credential")):
        return "DENIED: secret-looking file"
    return open(real, encoding="utf-8", errors="ignore").read()[:max_chars]

@server.tool()
def list_requests() -> str:
    """List requests from the canonical state (state.json) with their status."""
    st = json.load(open(os.path.join(HOME, "state.json")))
    return json.dumps([{"id": r["id"], "status": r["status"], "goal": r["goal"], "next_action": r.get("next_action")} for r in st["requests"].values()], indent=1)

if __name__ == "__main__":
    server.run()
__LH_EOF_19__
mkdir -p "$S/adapters/goal-progress"
cat > "$S/adapters/goal-progress/adapter.json" <<'__LH_EOF_20__'
{
  "id": "goal-progress",
  "version": "1.0.0",
  "kind": "exec",
  "entry": ["${HARNESS_HOME}/bin/goal-progress-adapter"],
  "provides": ["goal-progress"],
  "description": "EXAMPLE exec adapter written in Swift (LocalHarnessApp/Sources/goal-progress-adapter). Rolls request statuses up per goal into state.goals_progress for the monitor.",
  "subscribes": ["core.started", "requests.*.status", "goals"],
  "writes": ["goals_progress"],
  "config": {}
}
__LH_EOF_20__
mkdir -p "$S/adapters/http-api"
cat > "$S/adapters/http-api/adapter.json" <<'__LH_EOF_21__'
{
  "id": "http-api",
  "version": "1.0.0",
  "kind": "python",
  "entry": "adapter.py",
  "provides": ["viewer-api"],
  "description": "Read-mostly API for the SwiftUI monitors (Mac, iPhone, iPad). Binds 127.0.0.1 only; use `tailscale serve` for away-from-home viewing. The only write: approve/deny a tool call.",
  "subscribes": [],
  "writes": ["tool_calls.*.status", "tool_calls.*.decided_at", "tool_calls.*.decided_by"],
  "config": {
    "host": "127.0.0.1",
    "port": 8767,
    "allowed_hosts": ["127.0.0.1", "localhost"],
    "token_file": "${HARNESS_HOME}/.api_token"
  }
}
__LH_EOF_21__
mkdir -p "$S/adapters/http-api"
cat > "$S/adapters/http-api/adapter.py" <<'__LH_EOF_22__'
"""GET /api/health · GET /api/state[?since=REV&wait=25] · GET /api/events[?after=SEQ&limit=N]
POST /api/approvals/<tool_call_id>/approve|deny  (token required) - the only write."""
import hmac, json, os, secrets, sys, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "_lib"))
from lh import mut, now

def token(path):
    if not os.path.exists(path):
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write(secrets.token_urlsafe(32))
    with open(path) as f:
        return f.read().strip()

class Adapter:
    def __init__(self, manifest, core):
        self.id, self.cfg, self.core, self.srv = manifest["id"], manifest["config"], core, None

    def react(self, change, state):
        return []

    def start(self):
        if self.cfg["host"] not in ("127.0.0.1", "localhost"):
            raise ValueError("http-api refuses non-loopback binds; use `tailscale serve` instead")
        adapter = self; tok = token(self.cfg["token_file"])
        class H(BaseHTTPRequestHandler):
            def log_message(self, *a): pass
            def send(self, code, obj):
                b = json.dumps(obj, default=str).encode()
                self.send_response(code); self.send_header("Content-Type", "application/json"); self.send_header("Cache-Control", "no-store")
                self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
            def guard(self, write):
                host = (self.headers.get("Host") or "").rsplit(":", 1)[0].strip("[]")
                allowed = set(adapter.cfg["allowed_hosts"])
                if host not in allowed:
                    self.send(403, {"error": f"host '{host}' not in allowed_hosts"}); return False
                o = self.headers.get("Origin")
                if o and urlparse(o).hostname not in allowed:
                    self.send(403, {"error": "cross-origin refused"}); return False
                if write or host not in ("127.0.0.1", "localhost"):
                    got = (self.headers.get("Authorization") or "").removeprefix("Bearer ").strip()
                    if not hmac.compare_digest(got, tok):
                        self.send(401, {"error": "token required"}); return False
                return True
            def do_GET(self):
                if not self.guard(False): return
                u = urlparse(self.path); q = parse_qs(u.query)
                if u.path in ("/", "/api/health"):
                    st = adapter.core.read()
                    return self.send(200, {"ok": True, "revision": st["revision"], "core": st.get("core"), "agent": st.get("agent"), "time": now()})
                if u.path == "/api/state":
                    since, wait = int(q.get("since", ["-1"])[0]), min(float(q.get("wait", ["0"])[0]), 30)
                    st = adapter.core.wait(since, wait) if since >= 0 and wait > 0 else adapter.core.read()
                    st = {k: v for k, v in st.items() if k != "conversations"}   # full model transcripts stay on the Mac
                    return self.send(200, st)
                if u.path == "/api/events":
                    return self.send(200, adapter.core.events(int(q.get("after", ["0"])[0]), min(int(q.get("limit", ["200"])[0]), 1000)))
                self.send(404, {"error": "not found"})
            def do_POST(self):
                if not self.guard(True): return
                p = urlparse(self.path).path.strip("/").split("/")
                if len(p) == 4 and p[:2] == ["api", "approvals"] and p[3] in ("approve", "deny"):
                    tc = adapter.core.read()["tool_calls"].get(p[2])
                    if not tc:
                        return self.send(404, {"error": "no such approval"})
                    if tc["status"] != "needs_approval":
                        return self.send(409, {"error": f"already {tc['status']}"})
                    by = "Dain via " + (self.headers.get("Tailscale-User-Login") or self.headers.get("X-Client") or "monitor")
                    status = "approved" if p[3] == "approve" else "denied"
                    ev = adapter.core.mutate(adapter.id, [mut("set", f"tool_calls.{p[2]}.status", status, f"approval.{status}", approval_id=p[2], request_id=tc["request_id"], tool=f"{tc['server']}__{tc['tool']}"),
                                                          mut("set", f"tool_calls.{p[2]}.decided_at", now()), mut("set", f"tool_calls.{p[2]}.decided_by", by)])
                    return self.send(200, {"ok": True, "status": status, "event": ev})
                self.send(405, {"error": "read-only API: the only write is POST /api/approvals/<id>/approve|deny"})
        self.srv = ThreadingHTTPServer((self.cfg["host"], int(os.environ.get("HARNESS_PORT", self.cfg["port"]))), H)
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()

    def stop(self):
        if self.srv:
            self.srv.shutdown(); self.srv.server_close()
__LH_EOF_22__
mkdir -p "$S/adapters/inbox-folder"
cat > "$S/adapters/inbox-folder/adapter.json" <<'__LH_EOF_23__'
{
  "id": "inbox-folder",
  "version": "1.0.0",
  "kind": "python",
  "entry": "adapter.py",
  "provides": ["request-source"],
  "description": "Request source: drop a JSON file {\"goal\": ..., \"primitive\": ...} into ~/LocalHarness/requests/inbox and it becomes a READY request in state. (A Shortcuts action can write such a file.)",
  "subscribes": ["tick", "core.started"],
  "writes": ["requests.*", "notifications"],
  "config": {"dir": "${HARNESS_HOME}/requests/inbox"}
}
__LH_EOF_23__
mkdir -p "$S/adapters/inbox-folder"
cat > "$S/adapters/inbox-folder/adapter.py" <<'__LH_EOF_24__'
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
__LH_EOF_24__
mkdir -p "$S/adapters/mac-operator"
cat > "$S/adapters/mac-operator/adapter.json" <<'__LH_EOF_25__'
{
  "id": "mac-operator",
  "version": "1.0.0",
  "kind": "exec",
  "entry": ["run.sh"],
  "provides": ["tools:mac"],
  "description": "Operates the Mac for tool_calls on server 'mac'. Method order: Accessibility (AXUIElement) -> AppleScript/JXA -> Shortcuts CLI -> ScreenCaptureKit + Vision OCR + CGEvent. Records attempts + method_used per call. Anything except read_ui needs status 'approved' in state. Runs inside the signed 'Local Harness Operator.app' so Accessibility / Screen Recording permissions belong to that app.",
  "subscribes": ["core.started", "tool_calls.*.status"],
  "writes": ["mcp.mac", "tool_calls.*"],
  "config": {
    "methods": ["accessibility", "applescript", "shortcuts", "ocr_cgevent"],
    "enabled_actions": ["read_ui", "press", "set_value", "type", "open_app", "run_shortcut"],
    "shortcut_fallbacks": {},
    "app_bundle": "${HOME}/Applications/Local Harness Operator.app",
    "binary_fallback": "${HARNESS_HOME}/bin/mac-operator-adapter"
  }
}
__LH_EOF_25__
mkdir -p "$S/adapters/mac-operator"
cat > "$S/adapters/mac-operator/run.sh" <<'__LH_EOF_26__'
#!/bin/bash
# Bridges the core's stdin/stdout to the operator. On macOS the binary runs as "Local Harness Operator.app" via
# LaunchServices (`open --stdin/--stdout` with FIFOs) so macOS attributes Accessibility + Screen Recording to that app,
# not to python/launchd. Elsewhere (or if the app is missing) the plain binary is used.
set -u
CFG="${ADAPTER_CONFIG:-{\}}"
APP="$(printf '%s' "$CFG" | /usr/bin/python3 -c 'import json,sys;print(json.load(sys.stdin).get("app_bundle",""))' 2>/dev/null)"
BIN="$(printf '%s' "$CFG" | /usr/bin/python3 -c 'import json,sys;print(json.load(sys.stdin).get("binary_fallback",""))' 2>/dev/null)"
if [ "$(uname -s)" = Darwin ] && [ -d "$APP" ]; then
  D="$(mktemp -d)"; mkfifo "$D/in" "$D/out"
  trap 'kill $OPEN_PID $CAT_PID 2>/dev/null; rm -rf "$D"' EXIT
  /usr/bin/open -W -n -a "$APP" --stdin "$D/in" --stdout "$D/out" --env "ADAPTER_CONFIG=$CFG" & OPEN_PID=$!
  cat > "$D/in" & CAT_PID=$!
  cat "$D/out"
else
  exec "$BIN"
fi
__LH_EOF_26__
mkdir -p "$S/adapters/mcp-stdio"
cat > "$S/adapters/mcp-stdio/adapter.json" <<'__LH_EOF_27__'
{
  "id": "mcp-stdio",
  "version": "1.0.0",
  "kind": "python",
  "entry": "adapter.py",
  "provides": ["tools"],
  "description": "Runs stdio MCP servers with the official MCP Python SDK: publishes their tool catalogue to state.mcp and executes tool_calls that are queued (auto-approved) or approved by Dain.",
  "subscribes": ["core.started", "tick", "tool_calls.*.status"],
  "writes": ["mcp.*", "tool_calls.*"],
  "config": {
    "check_every_s": 600,
    "servers": {
      "files": {"enabled": true, "command": "${HARNESS_HOME}/.venv/bin/python", "args": ["${HARNESS_HOME}/adapters/file-index/files_mcp_server.py"], "env": {"HARNESS_HOME": "${HARNESS_HOME}"}, "source": "bundled with the file-index adapter (read-only)"},
      "honcho": {"enabled": false, "command": "npx", "args": ["-y", "mcp-remote", "https://mcp.honcho.dev", "--header", "Authorization:${AUTH_HEADER}", "--header", "X-Honcho-Workspace-ID:dain"], "env": {"AUTH_HEADER": "Bearer ${HONCHO_API_KEY}"}, "source": "inventory: /workspace/honcho-src/mcp (cloud; off = local-only)"},
      "context-graph": {"enabled": false, "command": "${HOME}/context-graph/venv/bin/python", "args": ["${HOME}/context-graph/mcp_server.py"], "env": {}, "source": "inventory: /workspace/context-graph"}
    }
  }
}
__LH_EOF_27__
mkdir -p "$S/adapters/mcp-stdio"
cat > "$S/adapters/mcp-stdio/adapter.py" <<'__LH_EOF_28__'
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
__LH_EOF_28__
mkdir -p "$S/adapters/ollama"
cat > "$S/adapters/ollama/adapter.json" <<'__LH_EOF_29__'
{
  "id": "ollama",
  "version": "1.0.0",
  "kind": "python",
  "entry": "adapter.py",
  "provides": [
    "model"
  ],
  "description": "Model provider for any OpenAI-compatible local server: Ollama (default), LM Studio, mlx_lm.server. Answers llm_calls.",
  "subscribes": [
    "core.started",
    "tick",
    "llm_calls.*.status"
  ],
  "writes": [
    "llm_calls.*",
    "models.*"
  ],
  "config": {
    "base_url": "${LLM_BASE_URL:-http://127.0.0.1:11434/v1}",
    "api_key": "${LLM_API_KEY:-ollama}",
    "model": "${LLM_MODEL:-qwen3.8:27b}",
    "num_ctx": 32768,
    "health_every_s": 60
  }
}
__LH_EOF_29__
mkdir -p "$S/adapters/ollama"
cat > "$S/adapters/ollama/adapter.py" <<'__LH_EOF_30__'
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
__LH_EOF_30__
mkdir -p "$S/adapters/sandbox"
cat > "$S/adapters/sandbox/adapter.json" <<'__LH_EOF_31__'
{
  "id": "sandbox",
  "version": "1.0.0",
  "kind": "python",
  "entry": "adapter.py",
  "provides": ["tools:sandbox"],
  "description": "Build/test in isolation before anything touches real files. sandbox__run clones the source dir copy-on-write (APFS clonefile via cp -c; reflink/copy elsewhere) into a per-task workspace and runs the command under an engine: sandbox-exec profile on macOS (no network, writes only inside the task root), bubblewrap on Linux, or optional Tart VM / container engines. Diff, output and exit code go to state.sandboxes.<id> and artifacts/<timestamp-id>/. sandbox__promote copies the changes back to the real files and ALWAYS needs an approval in state (originals backed up first; refused if the real files changed since the snapshot).",
  "subscribes": ["core.started", "tool_calls.*.status"],
  "writes": ["mcp.sandbox", "tool_calls.*", "sandboxes.*"],
  "config": {
    "engine": "auto",
    "engine_order": ["sandbox-exec", "bwrap", "tart", "container"],
    "allowed_roots": ["${HOME}/code", "${HOME}/Documents", "${HOME}/Desktop", "${HARNESS_HOME}/sandbox-sources"],
    "work_dir": "${HARNESS_HOME}/sandboxes",
    "artifacts_dir": "${HARNESS_HOME}/artifacts",
    "ignore": [".git", "node_modules", ".build", ".venv", "__pycache__", ".DS_Store", "DerivedData"],
    "deny_read": ["${HOME}/.ssh", "${HOME}/.aws", "${HOME}/.gnupg", "${HOME}/Library/Keychains", "${HARNESS_HOME}/.env", "${HARNESS_HOME}/.api_token"],
    "timeout_s": 900,
    "max_patch_bytes": 400000,
    "tart": {"base_vm": "${TART_BASE_VM:-}", "user": "admin"},
    "container": {"runtime": "${CONTAINER_RUNTIME:-}", "image": "${SANDBOX_IMAGE:-python:3.12-slim}"}
  }
}
__LH_EOF_31__
mkdir -p "$S/adapters/sandbox"
cat > "$S/adapters/sandbox/adapter.py" <<'__LH_EOF_32__'
"""sandbox adapter: isolated build/test workspaces; promotion to real files only after an approval in state.
Tools (served for tool_calls with server "sandbox"):
  run      {source, command?, network?, timeout_s?}  -> clone source, run command in the engine, record diff/output/exit code
  promote  {sandbox_id}                              -> copy the sandbox's changes into the real source (needs approval)
  discard  {sandbox_id}                              -> delete the workspace (state + artifacts are kept)
If `command` is omitted, the source's .ai-spec/project.json test_command/build_command is used (Dain's AI-Optimized Project Structure)."""
import difflib, hashlib, json, os, platform, shutil, subprocess, sys, time, uuid
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "_lib"))
from lh import mut, now

TOOLS = [
    {"name": "run", "description": "Copy a project folder into an isolated sandbox (no network, writes only inside the sandbox) and run a build/test command there. Real files are never changed. Returns sandbox_id, exit_code, output tail and the diff of what the command changed.",
     "input_schema": {"type": "object", "properties": {"source": {"type": "string", "description": "absolute path of the project folder"}, "command": {"type": "string", "description": "shell command, e.g. 'swift build && swift test'; default: .ai-spec/project.json test/build command"},
                                                      "network": {"type": "boolean", "description": "allow network (needs approval)"}, "timeout_s": {"type": "integer"}}, "required": ["source"]}},
    {"name": "promote", "description": "Apply a finished sandbox's file changes to the real project folder. Always requires Dain's approval.",
     "input_schema": {"type": "object", "properties": {"sandbox_id": {"type": "string"}}, "required": ["sandbox_id"]}},
    {"name": "discard", "description": "Delete a sandbox workspace without applying it.", "input_schema": {"type": "object", "properties": {"sandbox_id": {"type": "string"}}, "required": ["sandbox_id"]}},
]

def sha(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""): h.update(b)
    return h.hexdigest()

def walk(root, ignore):
    out = {}
    for d, dirs, files in os.walk(root):
        dirs[:] = [x for x in dirs if x not in ignore]
        for f in files:
            if f in ignore: continue
            p = os.path.join(d, f)
            if os.path.islink(p) or not os.path.isfile(p): continue
            out[os.path.relpath(p, root)] = sha(p)
    return out

def which(x): return shutil.which(x) is not None

class Adapter:
    def __init__(self, manifest, core):
        self.id, self.cfg, self.core = manifest["id"], manifest["config"], core
        self.ignore = set(self.cfg.get("ignore", []))

    # ---- engines ----
    def engines(self):
        avail = {"sandbox-exec": platform.system() == "Darwin" and os.path.exists("/usr/bin/sandbox-exec"),
                 "bwrap": platform.system() == "Linux" and which("bwrap"),
                 "tart": which("tart") and bool(self.cfg.get("tart", {}).get("base_vm")),
                 "container": bool(self.container_runtime())}
        return avail

    def container_runtime(self):
        r = self.cfg.get("container", {}).get("runtime")
        if r: return r if which(r) else None
        for c in ("container", "podman", "docker"):   # Apple `container` CLI first on macOS 26+
            if which(c): return c
        return None

    def pick(self):
        want, avail = self.cfg.get("engine", "auto"), self.engines()
        if want != "auto": return want if avail.get(want) else None
        return next((e for e in self.cfg.get("engine_order", []) if avail.get(e)), None)

    def wrap(self, engine, root, ws, command, network, sid):
        env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin") + ":/opt/homebrew/bin:/usr/local/bin", "HOME": os.path.join(root, "home"), "TMPDIR": os.path.join(root, "tmp"),
               "XDG_CACHE_HOME": os.path.join(root, "home", ".cache"), "LANG": "en_US.UTF-8", "SANDBOX_ID": sid, "CI": "1"}
        if engine == "sandbox-exec":
            deny = " ".join(f'(subpath "{os.path.realpath(p)}")' for p in self.cfg.get("deny_read", []) if p)
            prof = "\n".join(["(version 1)", "(allow default)",
                              "" if network else '(deny network-outbound (remote ip))\n(deny network-inbound (local ip))',
                              "(deny file-write*)",
                              '(allow file-write* (subpath (param "ROOT")) (literal "/dev/null") (literal "/dev/zero") (literal "/dev/dtracehelper") (regex #"^/dev/tty") (regex #"^/dev/fd/"))',
                              f"(deny file-read* {deny})" if deny else ""])
            pf = os.path.join(root, "profile.sb"); open(pf, "w").write(prof)
            return ["/usr/bin/sandbox-exec", "-f", pf, "-D", f"ROOT={os.path.realpath(root)}", "/bin/sh", "-c", command], env, ws
        if engine == "bwrap":
            cmd = ["bwrap", "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc", "--tmpfs", "/tmp", "--bind", root, root, "--unshare-pid", "--die-with-parent", "--chdir", ws]
            if not network: cmd.append("--unshare-net")
            for p in self.cfg.get("deny_read", []):
                if p and os.path.isdir(p): cmd += ["--tmpfs", p]
                elif p and os.path.isfile(p): cmd += ["--ro-bind", "/dev/null", p]
            return cmd + ["/bin/sh", "-c", command], env, ws
        if engine == "container":
            rt, img = self.container_runtime(), self.cfg["container"]["image"]
            cmd = [rt, "run", "--rm", "-v", f"{ws}:/work", "-w", "/work"] + ([] if network else ["--network", "none"]) + [img, "/bin/sh", "-c", command]
            return cmd, env, ws
        if engine == "tart":   # throwaway clone of a base VM; workspace shared with virtiofs; runs via `tart exec` (guest agent)
            t, vm = self.cfg["tart"], f"lh-{sid}"
            script = (f'tart clone "{t["base_vm"]}" {vm} && (tart run --no-graphics --dir=work:"{ws}" {vm} & ) && sleep 20 && '
                      f'tart exec {vm} /bin/sh -c {json.dumps("cd \"/Volumes/My Shared Files/work\" && " + command)}; rc=$?; tart stop {vm}; tart delete {vm}; exit $rc')
            return ["/bin/sh", "-c", script], env, ws
        raise RuntimeError(f"unknown engine {engine}")

    # ---- tools ----
    def run(self, tid, tc):
        a = tc.get("arguments") or {}
        src = os.path.realpath(os.path.expanduser(a.get("source", "")))
        roots = [os.path.realpath(r) for r in self.cfg.get("allowed_roots", []) if r]
        if not os.path.isdir(src) or not any(src == r or src.startswith(r + os.sep) for r in roots):
            return False, f"source must be an existing folder under {roots}", {}
        command = a.get("command")
        spec = os.path.join(src, ".ai-spec", "project.json")
        if not command and os.path.exists(spec):
            p = json.load(open(spec)); command = p.get("test_command") or p.get("build_command")
        if not command: return False, "no command given and no .ai-spec/project.json build/test command", {}
        engine = self.pick()
        if not engine: return False, f"no sandbox engine available (checked {self.cfg.get('engine_order')}); refusing to run unsandboxed", {}
        sid = time.strftime("%Y%m%d-%H%M%S") + "-" + uuid.uuid4().hex[:6]
        root = os.path.join(self.cfg["work_dir"], sid); ws = os.path.join(root, "ws")
        for d in ("home", "tmp"): os.makedirs(os.path.join(root, d), exist_ok=True)
        clone = "apfs-clone" if platform.system() == "Darwin" else "reflink-or-copy"
        cp = ["cp", "-c", "-R", src, ws] if platform.system() == "Darwin" else ["cp", "-a", "--reflink=auto", src, ws]
        if subprocess.run(cp, capture_output=True).returncode != 0:
            shutil.copytree(src, ws, symlinks=True); clone = "copy"
        snap = walk(ws, self.ignore)
        rec = {"id": sid, "request_id": tc.get("request_id"), "tool_call_id": tid, "source": src, "workspace": ws, "engine": engine, "clone": clone,
               "network": bool(a.get("network")), "command": command, "status": "running", "started_at": now(), "promotion": {"status": "none"}}
        self.core.mutate(self.id, [mut("set", f"sandboxes.{sid}", rec, "sandbox.running", request_id=tc.get("request_id"), sandbox_id=sid, engine=engine)])
        argv, env, cwd = self.wrap(engine, root, ws, command, bool(a.get("network")), sid)
        t0 = time.time()
        try:
            p = subprocess.run(argv, cwd=cwd, env=env, capture_output=True, text=True, timeout=int(a.get("timeout_s") or self.cfg["timeout_s"]))
            code, out = p.returncode, (p.stdout or "") + (("\n[stderr]\n" + p.stderr) if p.stderr else "")
        except subprocess.TimeoutExpired as e:
            code, out = 124, f"TIMEOUT after {e.timeout}s\n" + str(e.stdout or "")
        dur = int((time.time() - t0) * 1000)
        after = walk(ws, self.ignore)
        added = sorted(set(after) - set(snap)); deleted = sorted(set(snap) - set(after)); modified = sorted(k for k in after if k in snap and after[k] != snap[k])
        patch = []
        for rel in modified + added:
            try:
                old = open(os.path.join(src, rel), errors="replace").read().splitlines(True) if rel in snap else []
                new = open(os.path.join(ws, rel), errors="replace").read().splitlines(True)
                patch += difflib.unified_diff(old, new, f"a/{rel}", f"b/{rel}")
            except Exception: patch.append(f"Binary or unreadable: {rel}\n")
        patch += [f"deleted: {rel}\n" for rel in deleted]
        patch = "".join(patch)[: self.cfg["max_patch_bytes"]]
        art = os.path.join(self.cfg["artifacts_dir"], f"{sid}-sandbox"); os.makedirs(art, exist_ok=True)
        open(os.path.join(art, "diff.patch"), "w").write(patch); open(os.path.join(art, "output.txt"), "w").write(out)
        meta = {"sandbox_id": sid, "source": src, "engine": engine, "command": command, "exit_code": code, "duration_ms": dur,
                "added": added, "modified": modified, "deleted": deleted, "snapshot": {k: snap[k] for k in modified + deleted}, "created_at": now()}
        json.dump(meta, open(os.path.join(art, "metadata.json"), "w"), indent=2)
        res = {"status": "done" if code == 0 else "failed", "exit_code": code, "duration_ms": dur, "finished_at": now(), "artifact_dir": art,
               "output_tail": out[-4000:], "diff": {"added": added[:200], "modified": modified[:200], "deleted": deleted[:200],
                                                     "files_changed": len(added) + len(modified) + len(deleted), "patch_head": patch[:4000]}}
        self.core.mutate(self.id, [mut("merge", f"sandboxes.{sid}", res, "sandbox.finished", request_id=tc.get("request_id"), sandbox_id=sid, exit_code=code)])
        summary = {"sandbox_id": sid, "engine": engine, "exit_code": code, "duration_ms": dur, "files_changed": res["diff"]["files_changed"],
                   "added": added[:30], "modified": modified[:30], "deleted": deleted[:30], "output_tail": out[-2000:],
                   "next": f"sandbox__promote {{\"sandbox_id\": \"{sid}\"}} applies these changes after Dain approves" if res["diff"]["files_changed"] else "no file changes"}
        return code == 0, json.dumps(summary, indent=1), {"method_used": engine}

    def promote(self, tid, tc, state):
        sid = (tc.get("arguments") or {}).get("sandbox_id", "")
        sb = state.get("sandboxes", {}).get(sid)
        if not sb or sb.get("status") not in ("done", "failed"): return False, f"sandbox {sid} not found or not finished", {}
        if sb.get("promotion", {}).get("status") == "promoted": return False, f"sandbox {sid} already promoted", {}
        meta = json.load(open(os.path.join(sb["artifact_dir"], "metadata.json")))
        src, ws = sb["source"], sb["workspace"]
        conflicts = [r for r, h in meta["snapshot"].items() if not os.path.exists(os.path.join(src, r)) or sha(os.path.join(src, r)) != h]
        conflicts += [r for r in meta["added"] if os.path.exists(os.path.join(src, r))]
        if conflicts:
            self.core.mutate(self.id, [mut("merge", f"sandboxes.{sid}.promotion", {"status": "conflict", "at": now(), "files": conflicts[:50]}, "sandbox.conflict", sandbox_id=sid)])
            return False, f"real files changed since the sandbox snapshot, nothing applied: {conflicts[:20]}", {}
        backup = os.path.join(sb["artifact_dir"], "backup")
        for r in meta["modified"] + meta["deleted"]:
            os.makedirs(os.path.dirname(os.path.join(backup, r)), exist_ok=True); shutil.copy2(os.path.join(src, r), os.path.join(backup, r))
        for r in meta["modified"] + meta["added"]:
            os.makedirs(os.path.dirname(os.path.join(src, r)) or src, exist_ok=True); shutil.copy2(os.path.join(ws, r), os.path.join(src, r))
        for r in meta["deleted"]: os.remove(os.path.join(src, r))
        files = meta["modified"] + meta["added"] + meta["deleted"]
        self.core.mutate(self.id, [mut("merge", f"sandboxes.{sid}.promotion", {"status": "promoted", "at": now(), "by": tc.get("decided_by"), "files": files[:200], "backup": backup},
                                       "sandbox.promoted", request_id=tc.get("request_id"), sandbox_id=sid, files=len(files))])
        return True, json.dumps({"sandbox_id": sid, "applied_to": src, "files": files[:50], "backup_of_originals": backup}), {"method_used": "copy"}

    def discard(self, tid, tc, state):
        sid = (tc.get("arguments") or {}).get("sandbox_id", "")
        sb = state.get("sandboxes", {}).get(sid)
        if not sb: return False, f"sandbox {sid} not found", {}
        shutil.rmtree(os.path.dirname(sb["workspace"]), ignore_errors=True)
        self.core.mutate(self.id, [mut("merge", f"sandboxes.{sid}", {"status": "discarded"}, "sandbox.discarded", sandbox_id=sid)])
        return True, f"discarded {sid}", {}

    # ---- adapter protocol ----
    def react(self, change, state):
        out = []
        if "core.started" in change["keys"]:
            e = self.pick()
            out.append(mut("set", "mcp.sandbox", {"enabled": True, "status": "ok" if e else "error", "tools": [t["name"] for t in TOOLS], "tool_schemas": TOOLS,
                                                  "engine": e, "engines": self.engines(), "adapter": self.id, "error": None if e else "no sandbox engine available"}, "mcp.status", server="sandbox"))
        for tid, tc in state.get("tool_calls", {}).items():
            if tc.get("server") != "sandbox" or tc.get("status") not in ("queued", "approved"): continue
            tool, a = tc.get("tool"), tc.get("arguments") or {}
            risky = tool == "promote" or (tool == "run" and a.get("network"))
            if risky and tc["status"] != "approved":   # never trust the caller: promotion/network needs an approval in state
                why = "apply sandbox changes to your real files" if tool == "promote" else "run a sandbox WITH network access"
                out.append(mut("merge", f"tool_calls.{tid}", {"status": "needs_approval", "reason": f"sandbox: {why}"}, "approval.requested",
                               request_id=tc.get("request_id"), tool=f"sandbox__{tool}", arguments=a))
                continue
            self.core.mutate(self.id, [mut("set", f"tool_calls.{tid}.status", "running", "tool.running", request_id=tc.get("request_id"), tool=f"sandbox__{tool}")])
            try:
                ok, text, extra = self.run(tid, tc) if tool == "run" else self.promote(tid, tc, state) if tool == "promote" else self.discard(tid, tc, state) if tool == "discard" else (False, f"unknown tool {tool}", {})
            except Exception as e:
                ok, text, extra = False, f"ERROR {type(e).__name__}: {e}", {}
            out.append(mut("merge", f"tool_calls.{tid}", {"status": "done" if ok else "failed", "result": text[:4000], "finished_at": now(), **extra},
                           "tool.done" if ok else "tool.failed", request_id=tc.get("request_id"), tool=f"sandbox__{tool}", result=text[:200], **({"method_used": extra["method_used"]} if extra.get("method_used") else {})))
        return out
__LH_EOF_32__
mkdir -p "$S/adapters/step-timeline"
cat > "$S/adapters/step-timeline/adapter.json" <<'__LH_EOF_33__'
{
  "id": "step-timeline",
  "version": "1.0.0",
  "kind": "python",
  "entry": "adapter.py",
  "provides": ["steps"],
  "description": "Ordered step timeline per task (like a tool-use step list): watches llm_calls, tool_calls, sandboxes and requests and keeps state.steps.<request_id> = [{seq, adapter, action, method, status pending|running|done|failed, started_at, ended_at, duration_ms, summary, ref}]. Other adapters need no changes; the Swift monitor renders it as a numbered live timeline.",
  "subscribes": ["llm_calls.*.status", "llm_calls.*.step", "tool_calls.*.status", "sandboxes.*.status", "requests.*.status"],
  "writes": ["steps.*"],
  "config": {"summary_chars": 160}
}
__LH_EOF_33__
mkdir -p "$S/adapters/step-timeline"
cat > "$S/adapters/step-timeline/adapter.py" <<'__LH_EOF_34__'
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
__LH_EOF_34__
mkdir -p "$S/adapters/verified-action-agent"
cat > "$S/adapters/verified-action-agent/adapter.json" <<'__LH_EOF_35__'
{
  "id": "verified-action-agent",
  "version": "1.0.0",
  "kind": "python",
  "entry": "adapter.py",
  "provides": [
    "request-processing",
    "approvals"
  ],
  "description": "Dain's Intent-to-Action pipeline as a state machine: READY request -> llm_call -> tool_calls (auto or needs_approval) -> ... -> DONE/FAILED/BLOCKED with evidence. Never talks to models or MCP directly; only writes state.",
  "subscribes": [
    "core.started",
    "tick",
    "requests.*.status",
    "llm_calls.*.status",
    "tool_calls.*.status"
  ],
  "writes": [
    "goals",
    "requests.*",
    "conversations.*",
    "llm_calls.*",
    "tool_calls.*",
    "agent",
    "notifications"
  ],
  "config": {
    "auto_approve": [
      "files__*",
      "mac__read_ui",
      "sandbox__run",
      "sandbox__discard"
    ],
    "max_steps": 8,
    "max_attempts": 3,
    "retry_backoff_s": 30,
    "model_provider": "ollama",
    "seed_requests_on_first_start": true,
    "rules": [
      "Inspect state before recommending action",
      "Search for existing working implementations before custom building",
      "Never mark DONE without observable evidence",
      "If blocked, state the exact blocker and viable alternative",
      "Preserve state so the user never has to restate the project"
    ],
    "goals": [
      {
        "id": "personal-model",
        "name": "Personal Model",
        "goal": "fine-tune -> evaluate -> app"
      },
      {
        "id": "mac-storage-recovery",
        "name": "Mac Storage Recovery",
        "goal": "Measure storage -> identify safe reclaim targets -> act reversibly -> verify free space and system health."
      },
      {
        "id": "broken-computer-recovery",
        "name": "Broken Computer Recovery",
        "goal": "Capture symptoms/evidence -> establish boot/hardware/software state -> choose recovery path -> verify stable operation."
      },
      {
        "id": "swift-reproducer",
        "name": "Swift Reproducer",
        "goal": "Select working Swift repo/app -> reproduce exact baseline -> compile/run -> learn encountered concepts -> modify one capability -> verify."
      }
    ]
  }
}
__LH_EOF_35__
mkdir -p "$S/adapters/verified-action-agent"
cat > "$S/adapters/verified-action-agent/adapter.py" <<'__LH_EOF_36__'
"""VerifiedAction request processor. Pure state machine: reads state, writes state. Models (llm_calls) and tools
(tool_calls) are served by other adapters; approvals are tool_calls with status needs_approval."""
import json, os, re, sys, time, uuid
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(HERE), "_lib"))
from lh import mut, now, glob_any, new_request

FIELDS = ["goal", "current_state", "known_solution", "action", "expected_result", "actual_result", "status", "next_action"]
SETTLED = ("done", "failed", "denied")

class Adapter:
    def __init__(self, manifest, core):
        self.id, self.cfg, self.core = manifest["id"], manifest["config"], core
        self.prompts = json.load(open(os.path.join(HERE, "prompts.json")))

    def react(self, change, state):
        if "core.started" in change["keys"] and "core.started" in change.get("events", []):
            self.recover()
        for _ in range(50):   # level-triggered: act until nothing is left to do
            act = self.next_action(self.core.read())
            if not act:
                break
            event, muts = act
            self.core.mutate(self.id, muts, event)
        return []

    def recover(self):
        st = self.core.read(); muts = []
        for cid, c in st["llm_calls"].items():
            if c.get("status") == "running":
                muts.append(mut("set", f"llm_calls.{cid}.status", "pending"))
        for tid, t in st["tool_calls"].items():
            if t.get("status") == "running":
                muts.append(mut("set", f"tool_calls.{tid}.status", "queued" if glob_any(self.cfg["auto_approve"], f"{t['server']}__{t['tool']}") else "needs_approval"))
        if muts:
            self.core.mutate(self.id, muts, "agent.recovered")

    def tools(self, st):
        return [{"type": "function", "function": {"name": f"{s}__{t['name']}", "description": (t.get("description") or "")[:1000],
                 "parameters": t.get("input_schema") or {"type": "object", "properties": {}}}}
                for s, m in sorted(st.get("mcp", {}).items()) if m.get("status") == "ok" for t in m.get("tool_schemas", [])]

    def llm_call(self, st, rid, step):
        return mut("set", f"llm_calls.{rid}", {"request_id": rid, "conversation": rid, "step": step, "status": "pending", "provider": self.cfg["model_provider"],
                                               "tools": self.tools(st), "consumed": False, "created_at": now()})

    def next_action(self, st):
        reqs, calls, tcs = st["requests"], st["llm_calls"], st["tool_calls"]
        # 1. seed goals / requests from Dain's Intent-to-Action harness
        if not st["goals"] and self.cfg.get("goals"):
            muts = [mut("set", "goals", [dict(g, request_ids=[g["id"]] if self.cfg.get("seed_requests_on_first_start") else []) for g in self.cfg["goals"]])]
            if self.cfg.get("seed_requests_on_first_start") and not reqs:
                for g in self.cfg["goals"]:
                    muts.append(mut("set", f"requests.{g['id']}", new_request(g["goal"], "DECIDE NEXT", g["id"], "Google Drive: dain_intent_action_harness", g["id"],
                                                                              action="Snapshot state with read-only tools and propose the single highest-value next action.")))
            return "goals.seeded", muts
        # 2. an approval was granted -> the request is running again
        for tid, t in tcs.items():
            r = reqs.get(t["request_id"])
            if t["status"] == "approved" and r and r["status"] == "BLOCKED":
                return "request.resumed", [mut("merge", f"requests.{r['id']}", {"status": "RUNNING", "next_action": f"Approved: running {t['server']}__{t['tool']}", "updated_at": now()}, request_id=r["id"])]
        # 3. all tool calls of a step settled -> feed results back to the model
        for rid, r in reqs.items():
            w = r.get("waiting_tools") or []
            if r["status"] in ("RUNNING", "BLOCKED") and w and all(tcs.get(t, {}).get("status") in SETTLED for t in w):
                denied = [tcs[t] for t in w if tcs[t]["status"] == "denied"]
                if denied:
                    d = denied[0]
                    return "request.denied", [mut("merge", f"requests.{rid}", {"status": "FAILED", "waiting_tools": [], "updated_at": now(),
                                                                                "next_action": f"Denied by {d.get('decided_by') or 'Dain'}: {d['server']}__{d['tool']} was not run."}, request_id=rid)]
                msgs, ev, ok = [], [], 0
                for t in w:
                    tc = tcs[t]; name = f"{tc['server']}__{tc['tool']}"
                    msgs.append({"role": "tool", "tool_call_id": tc["call_id"], "name": name, "content": (tc.get("result") or "")[:12000]})
                    ev.append(f"{tc.get('finished_at') or now()} {'APPROVED ' if tc.get('decided_by') else ''}{name}({json.dumps(tc.get('arguments'))[:200]}) -> {(tc.get('result') or '')[:300]}")
                    ok += tc["status"] == "done"
                step = r["step"] + 1
                muts = [mut("append", f"conversations.{rid}.messages", msgs), mut("append", f"requests.{rid}.evidence", ev)]
                if step >= self.cfg["max_steps"]:
                    muts.append(mut("merge", f"requests.{rid}", {"status": "FAILED", "waiting_tools": [], "ok_calls": r["ok_calls"] + ok, "step": step, "next_action": "Hit max_steps; narrow the goal.", "updated_at": now()}))
                    return "request.finished", muts
                muts += [mut("merge", f"requests.{rid}", {"status": "RUNNING", "waiting_tools": [], "ok_calls": r["ok_calls"] + ok, "step": step, "updated_at": now()}), self.llm_call(st, rid, step)]
                return "agent.step", muts
        # 4. model replied
        for rid, c in calls.items():
            r = reqs.get(c["request_id"])
            if not r or c.get("consumed") or r["status"] != "RUNNING":
                continue
            if c["status"] == "error":
                return self.infra_error(r, c["error"])
            if c["status"] != "done":
                continue
            reply = c["reply"]; tcalls = reply.get("tool_calls") or []
            assistant = {"role": "assistant", "content": reply.get("content") or "", **({"tool_calls": tcalls} if tcalls else {})}
            muts = [mut("set", f"llm_calls.{rid}.consumed", True), mut("append", f"conversations.{rid}.messages", [assistant])]
            if tcalls:
                tids, blocked = [], None
                for call in tcalls:
                    name = call["function"]["name"]; args = call["function"].get("arguments") or "{}"
                    try:
                        args = json.loads(args) if isinstance(args, str) else args
                    except ValueError:
                        args = {"_raw": args}
                    server, _, tool = name.partition("__"); tid = uuid.uuid4().hex[:8]; tids.append(tid)
                    auto = glob_any(self.cfg["auto_approve"], name)
                    muts.append(mut("set", f"tool_calls.{tid}", {"id": tid, "request_id": rid, "call_id": call.get("id") or name, "server": server, "tool": tool,
                                                               "arguments": args, "status": "queued" if auto else "needs_approval",
                                                               "reason": f"Request '{r['goal'][:120]}' wants to run {name}", "requested_at": now(),
                                                               "decided_at": None, "decided_by": None, "result": None}, data={"tool": name, "arguments": args}))
                    if not auto and not blocked:
                        blocked = (tid, name)
                upd = {"waiting_tools": tids, "updated_at": now()}
                if blocked:
                    upd.update(status="BLOCKED", next_action=f"Waiting for your approval of {blocked[1]}")
                muts.append(mut("merge", f"requests.{rid}", upd))
                return ("approval.requested" if blocked else "agent.tool_calls"), muts
            out = {}
            m = re.search(r"\{.*\}", reply.get("content") or "", re.S)
            try:
                out = json.loads(m.group(0)) if m else {}
            except ValueError:
                pass
            stt = {"SUCCESS": "DONE", "COMPLETED": "DONE", "COMPLETE": "DONE", "ERROR": "FAILED"}.get(str(out.get("status") or "").upper(), str(out.get("status") or "").upper())
            if not r.get("nudged") and stt in ("", "RUNNING", "READY"):
                muts += [mut("append", f"conversations.{rid}.messages", [{"role": "user", "content": "Finish now. Reply with the final JSON only: fill actual_result from the tool results, set status to DONE (only if the evidence proves it), FAILED or BLOCKED, and give one concrete next_action."}]),
                         mut("merge", f"requests.{rid}", {"nudged": True, "step": r["step"] + 1}), self.llm_call(st, rid, r["step"] + 1)]
                return "agent.step", muts
            upd = {k: (out[k] if isinstance(out[k], str) else json.dumps(out[k])) for k in ("actual_result", "action", "next_action", "known_solution") if out.get(k) is not None}
            upd.update(status=stt if stt in ("DONE", "FAILED", "BLOCKED") else "FAILED", model_reply=(reply.get("content") or "")[:2000], last_error=None, updated_at=now())
            if upd["status"] == "DONE" and r["ok_calls"] == 0:   # Dain's finish rule: no observable evidence -> not DONE
                upd.update(status="FAILED", next_action="Model claimed DONE without any successful tool evidence; re-run.")
            upd.setdefault("next_action", "Review the evidence and model reply.")
            muts += [mut("append", f"requests.{rid}.evidence", [str(e) for e in out.get("evidence", [])][:20]), mut("merge", f"requests.{rid}", upd, data={"status": upd["status"]})]
            return "request.finished", muts
        # 5. retry window passed
        t = now()
        for rid, r in reqs.items():
            if r["status"] == "FAILED" and r.get("retry_after") and r["retry_after"] <= t:
                return "request.retry", [mut("merge", f"requests.{rid}", {"status": "READY", "retry_after": None}, request_id=rid, attempt=r["attempts"] + 1)]
        # 6. start the oldest READY request (one at a time keeps a 16 GB Mac responsive)
        if not any(r["status"] == "RUNNING" for r in reqs.values()):
            for r in sorted(reqs.values(), key=lambda x: x["created_at"]):
                if r["status"] == "READY":
                    return self.begin(st, r)
        # 7. agent headline for the orb
        pend = [x for x in tcs.values() if x["status"] == "needs_approval"]
        running = [r for r in reqs.values() if r["status"] == "RUNNING"]
        if pend:
            a = {"status": "waiting_approval", "headline": f"Waiting for your approval: {pend[0]['server']}__{pend[0]['tool']}", "current_request": pend[0]["request_id"]}
        elif running:
            a = {"status": "working", "headline": f"Working on: {running[0]['goal'][:80]}", "current_request": running[0]["id"]}
        else:
            done = sum(r["status"] == "DONE" for r in reqs.values()); failed = sum(r["status"] == "FAILED" for r in reqs.values())
            a = {"status": "idle", "headline": f"Idle · {done} done · {failed} failed · {len(reqs)} requests", "current_request": None}
        if any(st["agent"].get(k) != v for k, v in a.items()):
            return "agent." + a["status"], [mut("merge", "agent", a)]
        return None

    def begin(self, st, r):
        rid, prim = r["id"], r.get("primitive") or "DECIDE NEXT"
        system = (f"You are Local Harness running on Dain's own Mac. Operating prompt ({prim}): {self.prompts.get(prim, self.prompts['DECIDE NEXT'])}\n"
                  "Rules: " + "; ".join(self.cfg.get("rules", [])) + ".\nUse the tools to gather evidence. When finished, reply with ONLY a JSON object with keys "
                  + ", ".join(FIELDS) + ", evidence (list of strings). status must be one of DONE, FAILED, BLOCKED.")
        user = {k: r.get(k) for k in ("goal", "current_state", "known_solution", "action", "expected_result")}
        user["evidence_so_far"] = r["evidence"][-10:]
        return "request.running", [
            mut("set", f"conversations.{rid}", {"messages": [{"role": "system", "content": system}, {"role": "user", "content": json.dumps(user)}]}),
            mut("merge", f"requests.{rid}", {"status": "RUNNING", "attempts": r["attempts"] + 1, "step": 0, "ok_calls": 0, "nudged": False, "waiting_tools": [], "next_action": None, "updated_at": now()}, request_id=rid),
            self.llm_call(st, rid, 0)]

    def infra_error(self, r, err):
        rid = r["id"]; retry = r["attempts"] < self.cfg["max_attempts"]
        upd = {"status": "FAILED", "last_error": err, "updated_at": now(),
               "retry_after": time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime(time.time() + self.cfg["retry_backoff_s"] * r["attempts"])) if retry else None,
               "next_action": "Will retry automatically." if retry else f"Gave up after {r['attempts']} attempts: check the model server."}
        muts = [mut("set", f"llm_calls.{rid}.consumed", True), mut("merge", f"requests.{rid}", upd, request_id=rid, error=err[:300])]
        if not retry:
            muts.append(mut("append", "notifications", [{"at": now(), "level": "error", "text": f"Request {rid} failed {r['attempts']} times: {err[:200]}"}]))
            return "report", muts
        return "request.error", muts
__LH_EOF_36__
mkdir -p "$S/adapters/verified-action-agent"
cat > "$S/adapters/verified-action-agent/prompts.json" <<'__LH_EOF_37__'
{
  "BUILD": "Outcome: build the requested thing. Inspect current state first. Find the closest working implementation before creating new infrastructure. Reproduce a known-working baseline, then add only the missing capability. Execute what is available. Verify the observable result. Return DONE only with evidence; otherwise FAILED or BLOCKED with the exact next action.",
  "FIX": "Infer the fault from supplied evidence and current machine state. Search current known failures and working fixes before proposing changes. Choose the least destructive reversible action. Verify after every change. Stop on uncertainty that could cause damage and state the missing evidence.",
  "AUTOMATE": "Identify the repeated manual transition. Find an existing automation primitive first. Implement the smallest reliable loop: trigger -> inspect state -> act -> verify -> record -> next action. Do not automate an unverified manual process.",
  "LEARN / REPRODUCE": "Start from a real working implementation. Reproduce it exactly. Explain only the concept required for the current step. Require a visible success condition before advancing. Then change one thing and show what changed and why.",
  "RESEARCH / FIND": "Translate the desired outcome into the industry terms silently. Search current implementations, primary documentation, issue trackers, and real failure reports. Return the best working path, what exists, what does not exist, and the evidence.",
  "DECIDE NEXT": "Read goal + current state + evidence. Predict the highest-value next action. Prefer actions that unblock execution, reduce uncertainty, preserve reversibility, or produce income. Do not create work merely to create progress."
}
__LH_EOF_37__
mkdir -p "$S/LocalHarnessApp/ios"
cat > "$S/LocalHarnessApp/ios/LocalHarnessMonitorApp.swift" <<'__LH_EOF_38__'
// iPhone/iPad monitor. In Xcode: File > New > Project > iOS App ("Local Harness Monitor", SwiftUI),
// File > Add Package Dependencies > Add Local… > select LocalHarnessApp, add the "MonitorUI" library to the app target,
// replace the generated App file with this one. Viewing from away needs `tailscale serve` on the Mac (see README).
import SwiftUI
import HarnessCore
import MonitorUI

@main
struct LocalHarnessMonitorApp: App {
    @AppStorage("serverURL") private var url = "https://your-mac.your-tailnet.ts.net"
    @State private var token = TokenKeychain.load() ?? ""
    @State private var model: MonitorModel?
    var body: some Scene {
        WindowGroup {
            NavigationStack {
                if let model { MonitorRootView(model: model).toolbar { Button("Server") { self.model = nil } } }
                else {
                    ConnectionSettings(url: $url, token: $token)
                        .toolbar { Button("Connect") { TokenKeychain.save(token); if let u = URL(string: url) { model = MonitorModel(client: StateClient(base: u, token: token)) } } }
                        .navigationTitle("Local Harness")
                }
            }
            .onAppear { if model == nil, !token.isEmpty, let u = URL(string: url) { model = MonitorModel(client: StateClient(base: u, token: token)) } }
        }
    }
}
__LH_EOF_38__
mkdir -p "$S/LocalHarnessApp/Sources/HarnessCore"
cat > "$S/LocalHarnessApp/Sources/HarnessCore/Adapter.swift" <<'__LH_EOF_39__'
import Foundation

/// A state change delivered by the core: which subscribed keys changed, at which revision, from which events.
public struct StateChange: Codable, Sendable { public var keys: [String]; public var revision: Int; public var events: [String]? }

/// A write request. The core checks `path` against the manifest's `writes` globs, applies the batch atomically and logs one event.
public struct StateMutation: Codable, Sendable {
    public enum Op: String, Codable, Sendable { case set, merge, append, delete }
    public var op: Op; public var path: String; public var value: JSONValue?; public var event: String?; public var data: JSONValue?
    public init(_ op: Op, _ path: String, _ value: JSONValue? = nil, event: String? = nil, data: JSONValue? = nil) {
        self.op = op; self.path = path; self.value = value; self.event = event; self.data = data
    }
}

/// The one protocol every Local Harness extension implements. The core stays closed; capabilities are adapters.
public protocol Adapter: Sendable {
    var id: String { get }
    /// State-key globs (e.g. "requests.*.status") plus the synthetic keys "core.started" and "tick".
    var subscribes: [String] { get }
    func react(change: StateChange, state: JSONValue) async -> [StateMutation]
}

/// Hosts a Swift adapter as a `kind: exec` process: one JSON line in per change, one JSON line out.
public enum ExecAdapterHost {
    struct Input: Decodable { var change: StateChange; var state: JSONValue }
    struct Output: Encodable { var mutations: [StateMutation] }

    public static func run(_ adapter: some Adapter) async {
        let enc = JSONEncoder()
        while let line = readLine(strippingNewline: true) {
            var muts: [StateMutation] = []
            if let input = try? JSONDecoder().decode(Input.self, from: Data(line.utf8)) {
                muts = await adapter.react(change: input.change, state: input.state)
            }
            let out = (try? enc.encode(Output(mutations: muts))).map { String(decoding: $0, as: UTF8.self) } ?? #"{"mutations":[]}"#
            FileHandle.standardOutput.write(Data((out + "\n").utf8))
        }
    }

    /// Manifest `config`, passed by the core in ADAPTER_CONFIG.
    public static var config: JSONValue { ProcessInfo.processInfo.environment["ADAPTER_CONFIG"].flatMap(JSONValue.parse) ?? .object([:]) }
}
__LH_EOF_39__
mkdir -p "$S/LocalHarnessApp/Sources/HarnessCore"
cat > "$S/LocalHarnessApp/Sources/HarnessCore/Config.swift" <<'__LH_EOF_40__'
import Foundation

public struct MCPServerSpec: Codable, Sendable, Hashable {
    public var enabled: Bool?
    public var command: String
    public var args: [String]?
    public var env: [String: String]?
    public var source: String?
}

/// harness.config.json: core settings only (everything else lives in adapters/<id>/adapter.json).
public struct HarnessConfig: Codable, Sendable {
    public struct Core: Codable, Sendable { public var tick_s: Double?; public var poll_s: Double?; public var adapters_dir: String?; public var state_file: String?; public var event_log: String? }
    public var name: String
    public var api_url: String?
    public var core: Core?
    public init(name: String, api_url: String? = nil, core: Core? = nil) { self.name = name; self.api_url = api_url; self.core = core }
    public var backendURL: URL { URL(string: api_url ?? "http://127.0.0.1:8767") ?? URL(string: "http://127.0.0.1:8767")! }
}

/// adapters/<id>/adapter.json (the extension manifest).
public struct AdapterManifest: Codable, Sendable {
    public var id: String
    public var version: String?
    public var kind: String
    public var entry: JSONValue?
    public var provides: [String]?
    public var subscribes: [String]?
    public var writes: [String]?
    public var config: JSONValue?
}

public enum ConfigLoader {
    /// ~/LocalHarness unless HARNESS_HOME is set.
    public static func harnessHome(_ env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let h = env["HARNESS_HOME"], !h.isEmpty { return URL(fileURLWithPath: h) }
        #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("LocalHarness")
        #else
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("LocalHarness")
        #endif
    }

    /// Process env + HARNESS_HOME/.env (process env wins). Values never logged.
    public static func environment(home: URL) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["HARNESS_HOME"] = home.path
        if let text = try? String(contentsOf: home.appendingPathComponent(".env"), encoding: .utf8) {
            for line in text.split(separator: "\n") {
                let l = line.trimmingCharacters(in: .whitespaces)
                guard !l.hasPrefix("#"), let eq = l.firstIndex(of: "=") else { continue }
                let k = String(l[..<eq]).trimmingCharacters(in: .whitespaces)
                let v = String(l[l.index(after: eq)...]).trimmingCharacters(in: CharacterSet(charactersIn: " \""))
                if env[k] == nil { env[k] = v }
            }
        }
        return env
    }

    /// Expands ${VAR} and ${VAR:-default} like the Python backend does.
    public static func expand(_ s: String, env: [String: String]) -> String {
        var out = ""; var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "$", s.index(after: i) < s.endIndex, s[s.index(after: i)] == "{", let close = s[i...].firstIndex(of: "}") {
                let body = String(s[s.index(i, offsetBy: 2)..<close])
                let parts = body.components(separatedBy: ":-")
                let v = env[parts[0]].flatMap { $0.isEmpty ? nil : $0 } ?? (parts.count > 1 ? parts[1...].joined(separator: ":-") : "")
                out += v; i = s.index(after: close)
            } else { out.append(s[i]); i = s.index(after: i) }
        }
        return out
    }

    static func expandJSON(_ v: JSONValue, env: [String: String]) -> JSONValue {
        switch v {
        case .string(let s): return .string(expand(s, env: env))
        case .array(let a): return .array(a.map { expandJSON($0, env: env) })
        case .object(let o): return .object(o.mapValues { expandJSON($0, env: env) })
        default: return v
        }
    }

    public static func load(home: URL = harnessHome()) throws -> HarnessConfig {
        let env = environment(home: home)
        let raw = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: home.appendingPathComponent("harness.config.json")))
        return try expandJSON(raw, env: env).to(HarnessConfig.self)
    }

    public static func manifest(_ id: String, home: URL = harnessHome()) throws -> AdapterManifest {
        let raw = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: home.appendingPathComponent("adapters/\(id)/adapter.json")))
        return try expandJSON(raw, env: environment(home: home)).to(AdapterManifest.self)
    }

    /// Enabled stdio MCP servers from the mcp-stdio adapter manifest.
    public static func mcpServers(home: URL = harnessHome()) throws -> [String: MCPServerSpec] {
        let m = try manifest("mcp-stdio", home: home)
        let all = try (m.config?["servers"] ?? .object([:])).to([String: MCPServerSpec].self)
        return all.filter { $0.value.enabled ?? false }
    }
}
__LH_EOF_40__
mkdir -p "$S/LocalHarnessApp/Sources/HarnessCore"
cat > "$S/LocalHarnessApp/Sources/HarnessCore/JSONValue.swift" <<'__LH_EOF_41__'
import Foundation

/// Minimal JSON value used for tool schemas, arguments and model messages.
public enum JSONValue: Codable, Hashable, Sendable {
    case null, bool(Bool), number(Double), string(String), array([JSONValue]), object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): if n == n.rounded(), abs(n) < 1e15 { try c.encode(Int64(n)) } else { try c.encode(n) }
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }
    public subscript(key: String) -> JSONValue? { if case .object(let o) = self { return o[key] }; return nil }
    public var string: String? { if case .string(let s) = self { return s }; return nil }
    public var array: [JSONValue]? { if case .array(let a) = self { return a }; return nil }
    public var bool: Bool? { if case .bool(let b) = self { return b }; return nil }

    /// Re-decode any Codable (e.g. MCP `Value`) through JSON.
    public static func from<T: Encodable>(_ v: T) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(v))
    }
    public func to<T: Decodable>(_ t: T.Type) throws -> T { try JSONDecoder().decode(t, from: JSONEncoder().encode(self)) }
    public static func parse(_ s: String) -> JSONValue? { s.data(using: .utf8).flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) } }
    public var compact: String { (try? String(decoding: JSONEncoder().encode(self), as: UTF8.self)) ?? "null" }
}
__LH_EOF_41__
mkdir -p "$S/LocalHarnessApp/Sources/HarnessCore"
cat > "$S/LocalHarnessApp/Sources/HarnessCore/ModelClient.swift" <<'__LH_EOF_42__'
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct ToolSpec: Sendable, Hashable {
    public var server: String, name: String, description: String, inputSchema: JSONValue
    public init(server: String, name: String, description: String, inputSchema: JSONValue) {
        self.server = server; self.name = name; self.description = description; self.inputSchema = inputSchema
    }
    /// Model-facing name, e.g. files__search_files (same convention as the Python backend).
    public var qualifiedName: String { "\(server)__\(name)" }
    public var openAI: JSONValue {
        .object(["type": .string("function"), "function": .object([
            "name": .string(qualifiedName), "description": .string(String(description.prefix(1000))),
            "parameters": inputSchema == .null ? .object(["type": .string("object"), "properties": .object([:])]) : inputSchema])])
    }
}

public struct ToolCall: Sendable, Hashable { public var id: String; public var name: String; public var arguments: JSONValue }
public struct ChatReply: Sendable { public var content: String; public var toolCalls: [ToolCall]; public var raw: JSONValue }

public enum HTTP {
    public static func json(_ url: URL, method: String = "GET", body: JSONValue? = nil, headers: [String: String] = [:], timeout: TimeInterval = 600) async throws -> JSONValue {
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
        if let body { req.httpBody = try JSONEncoder().encode(body) }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else { throw HarnessError.http(code, String(decoding: data.prefix(400), as: UTF8.self)) }
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }
}

public enum HarnessError: Error, CustomStringConvertible {
    case http(Int, String), badReply(String), notEnabled(String)
    public var description: String {
        switch self {
        case .http(let c, let b): return "HTTP \(c): \(b)"
        case .badReply(let s): return "bad model reply: \(s)"
        case .notEnabled(let s): return "MCP server '\(s)' is not enabled"
        }
    }
}

/// OpenAI-compatible chat client (Ollama at 127.0.0.1:11434/v1 by default).
public struct ModelClient: Sendable {
    public var baseURL: String, apiKey: String, model: String, numCtx: Int
    public init(baseURL: String, apiKey: String = "local", model: String, numCtx: Int = 16384) { self.baseURL = baseURL; self.apiKey = apiKey; self.model = model; self.numCtx = numCtx }

    public func chat(_ messages: [JSONValue], tools: [ToolSpec] = []) async throws -> ChatReply {
        var body: [String: JSONValue] = ["model": .string(model), "messages": .array(messages), "temperature": .number(0.2),
                                         "options": .object(["num_ctx": .number(Double(numCtx))])]
        if !tools.isEmpty { body["tools"] = .array(tools.map(\.openAI)) }
        let url = URL(string: baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/chat/completions")!
        let r = try await HTTP.json(url, method: "POST", body: .object(body), headers: ["Authorization": "Bearer \(apiKey)"])
        guard let msg = r["choices"]?.array?.first?["message"] else { throw HarnessError.badReply(r.compact.prefix(300).description) }
        let calls: [ToolCall] = (msg["tool_calls"]?.array ?? []).compactMap { c in
            guard let f = c["function"], let name = f["name"]?.string else { return nil }
            let args: JSONValue = f["arguments"]?.string.flatMap(JSONValue.parse) ?? f["arguments"] ?? .object([:])
            return ToolCall(id: c["id"]?.string ?? name, name: name, arguments: args)
        }
        return ChatReply(content: msg["content"]?.string ?? "", toolCalls: calls, raw: msg)
    }

    public func reachable() async -> Bool {
        let url = URL(string: baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/models")!
        return (try? await HTTP.json(url, timeout: 5)) != nil
    }
}
__LH_EOF_42__
mkdir -p "$S/LocalHarnessApp/Sources/HarnessCore"
cat > "$S/LocalHarnessApp/Sources/HarnessCore/StateClient.swift" <<'__LH_EOF_43__'
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Talks to the backend's read-mostly API. Reads: state (long-poll), events. The only write: approve/deny.
public struct StateClient: Sendable {
    public var base: URL
    public var token: String?
    public init(base: URL, token: String? = nil) { self.base = base; self.token = token }

    var headers: [String: String] { token.map { ["Authorization": "Bearer \($0)", "X-Client": "LocalHarnessMonitor"] } ?? [:] }

    /// Returns as soon as revision > since (server waits up to `wait` seconds).
    public func state(since: Int = -1, wait: Int = 25) async throws -> HarnessState {
        var c = URLComponents(url: base.appendingPathComponent("api/state"), resolvingAgainstBaseURL: false)!
        if since >= 0 { c.queryItems = [URLQueryItem(name: "since", value: String(since)), URLQueryItem(name: "wait", value: String(wait))] }
        return try await HTTP.json(c.url!, headers: headers, timeout: TimeInterval(wait + 10)).to(HarnessState.self)
    }

    public func events(after: Int = 0, limit: Int = 300) async throws -> [HarnessEvent] {
        var c = URLComponents(url: base.appendingPathComponent("api/events"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "after", value: String(after)), URLQueryItem(name: "limit", value: String(limit))]
        return try await HTTP.json(c.url!, headers: headers, timeout: 20).to([HarnessEvent].self)
    }

    /// approvalID = the tool_call id with status needs_approval.
    public func decide(approvalID: String, approve: Bool) async throws {
        _ = try await HTTP.json(base.appendingPathComponent("api/approvals/\(approvalID)/\(approve ? "approve" : "deny")"), method: "POST", body: .object([:]), headers: headers, timeout: 20)
    }
}
__LH_EOF_43__
mkdir -p "$S/LocalHarnessApp/Sources/HarnessCore"
cat > "$S/LocalHarnessApp/Sources/HarnessCore/StateModels.swift" <<'__LH_EOF_44__'
import Foundation

/// Swift mirror of state.schema.json (v2). STATE IS TRUTH: clients only render this and send approve/deny.
/// Everything not owned by the core is optional so new adapters can add keys without breaking old clients.
public struct HarnessState: Codable, Sendable, Equatable {
    public var schema_version: Int
    public var revision: Int
    public var updated_at: String
    public var core: CoreStatus?
    public var adapters: [String: AdapterStatus]?
    public var agent: AgentStatus?
    public var goals: [Goal]?
    public var goals_progress: [String: GoalProgress]?
    public var requests: [String: RequestRecord]?
    public var tool_calls: [String: ToolCallRecord]?
    public var mcp: [String: MCPStatus]?
    public var models: [String: ModelStatus]?
    public var index: IndexStatus?
    public var notifications: [Notice]?
    public var steps: [String: [Step]]?
    public var sandboxes: [String: SandboxRecord]?

    /// Approval cards = tool calls the agent (or mac-operator) parked as needs_approval.
    public var pendingApprovals: [ToolCallRecord] { (tool_calls ?? [:]).values.filter { $0.status == "needs_approval" }.sorted { ($0.requested_at ?? "") < ($1.requested_at ?? "") } }
    public var sortedRequests: [RequestRecord] { (requests ?? [:]).values.sorted { ($0.updated_at ?? "") > ($1.updated_at ?? "") } }
    /// The task the numbered step timeline follows: the running request, else the most recently updated one with steps.
    public var focusRequestID: String? {
        if let c = agent?.current_request, steps?[c] != nil { return c }
        return sortedRequests.first { !(steps?[$0.id] ?? []).isEmpty }?.id
    }
    public var modelName: String? { models?.values.first(where: { $0.reachable == true })?.model ?? models?.values.first?.model }
}

public struct CoreStatus: Codable, Sendable, Equatable { public var status: String; public var watch_mode: String?; public var started_at: String?; public var pid: Int? }
public struct AdapterStatus: Codable, Sendable, Equatable {
    public var status: String; public var kind: String?; public var version: String?; public var provides: [String]?; public var error: String?; public var loaded_at: String?
}
public struct AgentStatus: Codable, Sendable, Equatable {
    public var status: String          // idle | working | waiting_approval | error | offline
    public var headline: String?
    public var current_request: String?
}
public struct Goal: Codable, Sendable, Equatable, Identifiable { public var id: String; public var name: String; public var goal: String; public var request_ids: [String]? }
public struct GoalProgress: Codable, Sendable, Equatable { public var name: String?; public var total: Double; public var done: Double; public var percent: Double }

public struct RequestRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var primitive: String?
    public var goal_id: String?
    public var goal: String
    public var current_state: String?
    public var action: String?
    public var expected_result: String?
    public var actual_result: String?
    public var status: String          // READY | RUNNING | DONE | FAILED | BLOCKED
    public var evidence: [String]
    public var next_action: String?
    public var attempts: Int
    public var last_error: String?
    public var waiting_tools: [String]?
    public var updated_at: String?
}

/// One tool call. Status: queued | needs_approval | approved | running | done | failed | denied.
public struct ToolCallRecord: Codable, Sendable, Equatable, Identifiable {
    public struct Attempt: Codable, Sendable, Equatable { public var method: String; public var ok: Bool; public var detail: String? }
    public var id: String
    public var request_id: String?
    public var server: String
    public var tool: String
    public var arguments: JSONValue?
    public var reason: String?
    public var status: String
    public var requested_at: String?
    public var decided_at: String?
    public var decided_by: String?
    public var result: String?
    public var method_used: String?    // mac-operator: accessibility | applescript | shortcuts | ocr_cgevent
    public var attempts: [Attempt]?
    public var qualifiedName: String { "\(server)__\(tool)" }
}

public struct MCPStatus: Codable, Sendable, Equatable { public var enabled: Bool?; public var status: String; public var tools: [String]?; public var error: String?; public var adapter: String? }
public struct ModelStatus: Codable, Sendable, Equatable { public var model: String?; public var reachable: Bool?; public var base_url: String?; public var checked_at: String? }
public struct IndexStatus: Codable, Sendable, Equatable {
    public var status: String; public var files_total: Int?; public var embeddings: Bool?; public var roots: [String]?; public var last_run_at: String?; public var error: String?
}
/// One numbered step of a task (written by the step-timeline adapter).
public struct Step: Codable, Sendable, Equatable, Identifiable {
    public var seq: Int
    public var ref: String
    public var adapter: String?
    public var action: String
    public var method: String?
    public var status: String          // pending | running | done | failed
    public var started_at: String
    public var ended_at: String?
    public var duration_ms: Int?
    public var summary: String?
    public var tool_call_id: String?
    public var id: String { ref }
    public var durationText: String? {
        guard let d = duration_ms else { return nil }
        return d < 1000 ? "\(d) ms" : String(format: "%.1f s", Double(d) / 1000)
    }
}

/// sandbox adapter record: isolated run + diff; promotion needs approval.
public struct SandboxRecord: Codable, Sendable, Equatable, Identifiable {
    public struct Diff: Codable, Sendable, Equatable { public var added: [String]?; public var modified: [String]?; public var deleted: [String]?; public var files_changed: Int?; public var patch_head: String? }
    public struct Promotion: Codable, Sendable, Equatable { public var status: String; public var at: String?; public var files: [String]? }
    public var id: String
    public var request_id: String?
    public var source: String
    public var engine: String
    public var command: String?
    public var status: String
    public var exit_code: Int?
    public var duration_ms: Int?
    public var output_tail: String?
    public var diff: Diff?
    public var promotion: Promotion?
}

public struct Notice: Codable, Sendable, Equatable { public var at: String?; public var level: String?; public var text: String }

/// One line of the append-only events.jsonl audit log.
public struct HarnessEvent: Codable, Sendable, Equatable, Identifiable {
    public var seq: Int; public var ts: String; public var type: String; public var actor: String; public var data: JSONValue
    public var id: Int { seq }
    func s(_ k: String) -> String { data[k]?.string ?? "" }
    func clip(_ k: String) -> String { String(s(k).prefix(140)) }

    /// Grok-Bot-style thread text for an event; nil = not shown in the timeline (model polls, per-step noise).
    public var timelineText: String? {
        let rid = s("request_id")
        switch type {
        case "request.created": return "New request \(rid)"
        case "request.running": return "Started \(rid)"
        case "request.resumed": return "Resumed \(rid)"
        case "request.finished": return "Finished \(rid): \(s("status"))"
        case "request.error": return "Error on \(rid)"
        case "request.retry": return "Retrying \(rid)"
        case "request.denied": return "\(rid) stopped: you denied the tool call"
        case "tool.done": return "\(s("tool")) → \(clip("result"))" + (data["method_used"]?.string.map { " (via \($0))" } ?? "")
        case "tool.failed": return "\(s("tool")) failed: \(clip("result"))"
        case "approval.requested": return "Needs your approval: \(s("tool")) \(data["arguments"]?.compact ?? "")"
        case "approval.approved": return "You approved \(s("tool")) (\(actor))"
        case "approval.denied": return "You denied \(s("tool")) (\(actor))"
        case "index.ok": return "Indexed files: \(data["files_total"].map { $0.compact } ?? "?") total"
        case "index.error": return "File index failed"
        case "adapter.loaded": return "Adapter loaded: \(s("adapter"))"
        case "adapter.unloaded": return "Adapter unloaded: \(s("adapter"))"
        case "adapter.error": return "Adapter error: \(s("adapter"))"
        case "sandbox.finished": return "Sandbox \(s("sandbox_id")) finished (exit \(data["exit_code"].map { $0.compact } ?? "?"))"
        case "sandbox.promoted": return "Sandbox \(s("sandbox_id")) applied to your files"
        case "sandbox.conflict": return "Sandbox \(s("sandbox_id")) not applied: files changed since snapshot"
        case "goals.seeded": return "Goals loaded from your harness"
        case "core.started": return "Core started (\(s("watch_mode")))"
        case "core.stopped": return "Core stopped"
        case "report": return "⚠︎ \(s("text").isEmpty ? s("message") : s("text"))"
        default: return nil
        }
    }
}

public enum OrbState: String, Sendable { case idle, working, waiting, error, offline
    public init(_ s: HarnessState?, reachable: Bool) {
        guard reachable, let s else { self = .offline; return }
        if !s.pendingApprovals.isEmpty { self = .waiting; return }
        if s.core?.status == "stopped" { self = .offline; return }
        switch s.agent?.status { case "working": self = .working; case "error": self = .error; case "offline": self = .offline; default: self = .idle }
    }
}
__LH_EOF_44__
mkdir -p "$S/LocalHarnessApp/Sources/HarnessCore"
cat > "$S/LocalHarnessApp/Sources/HarnessCore/Tools.swift" <<'__LH_EOF_45__'
import Foundation

/// Anything that can list and call MCP tools (implemented by HarnessMCP.MCPHub).
public protocol ToolProvider: Sendable {
    func listTools() async -> (tools: [ToolSpec], errors: [String: String])
    func callTool(server: String, tool: String, arguments: JSONValue) async throws -> (text: String, isError: Bool)
}

public enum Glob {
    /// fnmatch-style match supporting * and ? (same rule as approval.auto_approve in the backend).
    public static func match(_ pattern: String, _ s: String) -> Bool {
        let p = Array(pattern), t = Array(s)
        func m(_ i: Int, _ j: Int) -> Bool {
            if i == p.count { return j == t.count }
            if p[i] == "*" { return m(i + 1, j) || (j < t.count && m(i, j + 1)) }
            return j < t.count && (p[i] == "?" || p[i] == t[j]) && m(i + 1, j + 1)
        }
        return m(0, 0)
    }
}
__LH_EOF_45__
mkdir -p "$S/LocalHarnessApp/Sources/HarnessMCP"
cat > "$S/LocalHarnessApp/Sources/HarnessMCP/MCPHub.swift" <<'__LH_EOF_46__'
import Foundation
import HarnessCore
import MCP
#if canImport(System)
import System
#else
@preconcurrency import SystemPackage
#endif

/// Spawns the stdio MCP servers listed in adapters/mcp-stdio/adapter.json and talks to them with the official MCP Swift SDK.
public actor MCPHub: ToolProvider {
    struct Session { let client: Client; let process: Process; let stdin: Pipe; let stdout: Pipe }
    let servers: [String: MCPServerSpec]
    let env: [String: String]
    var sessions: [String: Session] = [:]
    var cache: (tools: [ToolSpec], errors: [String: String])?

    public init(servers: [String: MCPServerSpec], env: [String: String] = ProcessInfo.processInfo.environment) { self.servers = servers; self.env = env }

    func session(_ name: String) async throws -> Session {
        if let s = sessions[name], s.process.isRunning { return s }
        guard let spec = servers[name] else { throw HarnessError.notEnabled(name) }
        let p = Process(), inPipe = Pipe(), outPipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = [spec.command] + (spec.args ?? [])
        var e = env.merging(spec.env ?? [:]) { $1 }
        e["PATH"] = (e["PATH"].map { $0 + ":" } ?? "") + "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"   // GUI apps start with a minimal PATH
        p.environment = e
        p.standardInput = inPipe; p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice
        try p.run()
        let transport = StdioTransport(input: FileDescriptor(rawValue: outPipe.fileHandleForReading.fileDescriptor),
                                       output: FileDescriptor(rawValue: inPipe.fileHandleForWriting.fileDescriptor))
        let client = Client(name: "local-harness", version: "1.0.0")
        _ = try await client.connect(transport: transport)
        let s = Session(client: client, process: p, stdin: inPipe, stdout: outPipe)
        sessions[name] = s
        return s
    }

    public func listTools() async -> (tools: [ToolSpec], errors: [String: String]) {
        if let cache { return cache }
        var tools: [ToolSpec] = [], errors: [String: String] = [:]
        for name in servers.keys.sorted() {
            do {
                let s = try await session(name)
                var cursor: String? = nil
                repeat {
                    let page = try await s.client.listTools(cursor: cursor)
                    for t in page.tools {
                        tools.append(ToolSpec(server: name, name: t.name, description: t.description ?? "", inputSchema: (try? JSONValue.from(t.inputSchema)) ?? .null))
                    }
                    cursor = page.nextCursor
                } while cursor != nil
            } catch { errors[name] = "\(error)" }
        }
        cache = (tools, errors)
        return (tools, errors)
    }

    public func callTool(server: String, tool: String, arguments: JSONValue) async throws -> (text: String, isError: Bool) {
        let s = try await session(server)
        let args = try arguments.to([String: Value].self)
        let result: (content: [Tool.Content], isError: Bool?) = try await s.client.callTool(name: tool, arguments: args)
        let text = result.content.map { c -> String in
            if case .text(let t, _, _) = c { return t }
            return "[non-text content]"
        }.joined(separator: "\n")
        return (text, result.isError ?? false)
    }

    public func refresh() { cache = nil }

    public func shutdown() async {
        for (_, s) in sessions { await s.client.disconnect(); if s.process.isRunning { s.process.terminate() } }
        sessions = [:]
    }
}
__LH_EOF_46__
mkdir -p "$S/LocalHarnessApp/Sources/LocalHarness"
cat > "$S/LocalHarnessApp/Sources/LocalHarness/LocalHarnessApp.swift" <<'__LH_EOF_47__'
#if canImport(SwiftUI) && os(macOS)
import SwiftUI
import AppKit
import HarnessCore
import MonitorUI

/// macOS monitor. Reads the token from ~/LocalHarness/.api_token so approve/deny works without setup.
@main
struct LocalHarnessApp: App {
    let model: MonitorModel
    init() {
        NSApplication.shared.setActivationPolicy(.regular)
        let home = ConfigLoader.harnessHome()
        let cfg = try? ConfigLoader.load(home: home)
        let token = (try? String(contentsOf: home.appendingPathComponent(".api_token"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        model = MonitorModel(client: StateClient(base: cfg?.backendURL ?? URL(string: "http://127.0.0.1:8767")!, token: token))
    }
    var body: some Scene {
        WindowGroup("Local Harness") { MonitorRootView(model: model).frame(minWidth: 420, minHeight: 640) }
            .windowStyle(.hiddenTitleBar)
    }
}
#else
@main
struct LocalHarnessStub {
    static func main() { print("Local Harness monitor UI requires macOS 15+ (iPhone/iPad: see ios/LocalHarnessMonitorApp.swift). Use harness-cli here.") }
}
#endif
__LH_EOF_47__
mkdir -p "$S/LocalHarnessApp/Sources/MonitorUI"
cat > "$S/LocalHarnessApp/Sources/MonitorUI/Keychain.swift" <<'__LH_EOF_48__'
#if canImport(Security)
import Foundation
import Security

/// Minimal Keychain storage for the API token on iPhone/iPad.
public enum TokenKeychain {
    static let service = "com.dain.localharness.monitor"
    public static func save(_ token: String) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        SecItemDelete(base as CFDictionary)
        var add = base; add[kSecValueData as String] = Data(token.utf8); add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
    public static func load() -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecReturnData as String: true]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(decoding: d, as: UTF8.self)
    }
}
#endif
__LH_EOF_48__
mkdir -p "$S/LocalHarnessApp/Sources/MonitorUI"
cat > "$S/LocalHarnessApp/Sources/MonitorUI/MonitorModel.swift" <<'__LH_EOF_49__'
import Foundation
import HarnessCore
#if canImport(Observation)
import Observation
#endif

/// Live mirror of the backend state. Long-polls /api/state and pulls new events into one timeline.
@MainActor @Observable
public final class MonitorModel {
    public var state: HarnessState?
    public var events: [HarnessEvent] = []
    public var reachable = false
    public var lastError: String?
    public var deciding: Set<String> = []
    public var client: StateClient
    private var task: Task<Void, Never>?

    public init(client: StateClient) { self.client = client }

    public var orb: OrbState { OrbState(state, reachable: reachable) }
    public var timeline: [HarnessEvent] { events.filter { $0.timelineText != nil } }

    public func start() {
        task?.cancel()
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    let s = try await self.client.state(since: self.state?.revision ?? -1, wait: 25)
                    if s.revision != self.state?.revision {
                        let new = try await self.client.events(after: self.events.last?.seq ?? max(0, s.revision - 300))
                        self.events.append(contentsOf: new)
                        if self.events.count > 1000 { self.events.removeFirst(self.events.count - 1000) }
                        self.state = s
                    }
                    self.reachable = true; self.lastError = nil
                } catch {
                    self.reachable = false; self.lastError = "\(error)"
                    try? await Task.sleep(for: .seconds(3))
                }
            }
        }
    }

    public func stop() { task?.cancel() }

    /// The only write a monitor can make.
    public func decide(_ a: ToolCallRecord, approve: Bool) async {
        deciding.insert(a.id); defer { deciding.remove(a.id) }
        do { try await client.decide(approvalID: a.id, approve: approve) } catch { lastError = "\(error)" }
    }
}
__LH_EOF_49__
mkdir -p "$S/LocalHarnessApp/Sources/MonitorUI"
cat > "$S/LocalHarnessApp/Sources/MonitorUI/MonitorViews.swift" <<'__LH_EOF_50__'
#if canImport(SwiftUI)
import SwiftUI
import HarnessCore

/// Siri-style glowing orb: colour = state, motion = activity.
public struct StatusOrb: View {
    var state: OrbState
    @State private var spin = false
    @State private var pulse = false
    public init(state: OrbState) { self.state = state }
    var colors: [Color] {
        switch state {
        case .idle: [.blue, .purple, .cyan, .blue]
        case .working: [.cyan, .purple, .pink, .blue, .cyan]
        case .waiting: [.orange, .yellow, .pink, .orange]
        case .error: [.red, .pink, .orange, .red]
        case .offline: [.gray, .gray.opacity(0.5), .gray]
        }
    }
    public var body: some View {
        ZStack {
            Circle().fill(AngularGradient(colors: colors, center: .center)).blur(radius: 28).opacity(0.85)
                .scaleEffect(pulse ? 1.15 : 0.95)
            Circle().fill(AngularGradient(colors: colors, center: .center)).blur(radius: 6)
                .rotationEffect(.degrees(spin ? 360 : 0)).scaleEffect(0.78)
            Circle().fill(.ultraThinMaterial).scaleEffect(0.62).blendMode(.overlay)
        }
        .frame(width: 140, height: 140)
        .onAppear { animate() }
        .onChange(of: state) { _, _ in animate() }
        .accessibilityLabel("Agent \(state.rawValue)")
    }
    func animate() {
        let speed: Double = state == .working ? 2.5 : (state == .offline ? 0 : 9)
        if speed > 0 { withAnimation(.linear(duration: speed).repeatForever(autoreverses: false)) { spin = true } } else { spin = false }
        withAnimation(.easeInOut(duration: state == .waiting ? 0.8 : 2.2).repeatForever(autoreverses: true)) { pulse = state != .offline }
    }
}

/// Grok-Bot-style approval card: the only action in the app.
public struct ApprovalCard: View {
    let approval: ToolCallRecord
    let busy: Bool
    let decide: (Bool) -> Void
    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Needs your approval", systemImage: "hand.raised.fill").font(.headline).foregroundStyle(.orange)
            Text(approval.qualifiedName).font(.system(.body, design: .monospaced))
            Text(approval.arguments?.compact ?? "{}").font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(4)
            if let r = approval.reason { Text(r).font(.callout) }
            HStack {
                Button(role: .destructive) { decide(false) } label: { Text("Deny").frame(maxWidth: .infinity) }.buttonStyle(.bordered)
                Button { decide(true) } label: { Text("Approve").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent)
            }.disabled(busy).controlSize(.large)
        }
        .padding(16).background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(.orange.opacity(0.4)))
    }
}

/// Numbered tool-use steps of one task, updated live from state.steps.
public struct StepTimeline: View {
    let steps: [Step]
    let title: String
    public init(steps: [Step], title: String) { self.steps = steps; self.title = title }
    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.subheadline.weight(.semibold)).lineLimit(2).padding(.bottom, 8)
            ForEach(steps) { s in
                HStack(alignment: .top, spacing: 10) {
                    ZStack {
                        Circle().fill(color(s).opacity(0.18)).frame(width: 26, height: 26)
                        if s.status == "running" { ProgressView().controlSize(.mini) }
                        else { Text("\(s.seq)").font(.caption.monospacedDigit().bold()).foregroundStyle(color(s)) }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(s.action).font(.callout.monospaced())
                            Image(systemName: icon(s)).foregroundStyle(color(s)).font(.caption)
                            Spacer(minLength: 0)
                            if let d = s.durationText { Text(d).font(.caption2.monospacedDigit()).foregroundStyle(.secondary) }
                        }
                        Text([s.adapter, s.method].compactMap { $0 }.joined(separator: " · ")).font(.caption2).foregroundStyle(.secondary)
                        if let sum = s.summary, !sum.isEmpty { Text(sum).font(.caption).foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled) }
                    }
                }
                .padding(.vertical, 5)
                .animation(.easeInOut, value: s.status)
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.gray.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
    }
    func color(_ s: Step) -> Color { switch s.status { case "done": .green; case "failed": .red; case "running": .blue; default: .orange } }
    func icon(_ s: Step) -> String { switch s.status { case "done": "checkmark.circle.fill"; case "failed": "xmark.octagon.fill"; case "running": "circle.dotted"; default: "clock" } }
}

struct TimelineRow: View {
    let event: HarnessEvent
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Circle().fill(color).frame(width: 8, height: 8).padding(.top, 6)
            VStack(alignment: .leading, spacing: 2) {
                Text(event.timelineText ?? event.type).font(.callout).textSelection(.enabled)
                Text("\(String(event.ts.dropFirst(11).prefix(8))) · \(event.actor)").font(.caption2).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(10).background(Color.gray.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
    }
    var color: Color {
        if event.type.hasPrefix("approval") { return .orange }
        if event.type.contains("error") || event.type == "report" || event.type.hasSuffix("failed") { return .red }
        if event.type == "request.finished" || event.type == "tool.done" { return .green }
        return .blue
    }
}

/// One screen: orb + headline, pending approval cards, one ongoing thread. Read-mostly.
public struct MonitorRootView: View {
    @State var model: MonitorModel
    @State private var showDetails = false
    public init(model: MonitorModel) { _model = State(initialValue: model) }
    public var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 16) {
                    StatusOrb(state: model.orb).padding(.top, 24)
                    Text(model.reachable ? (model.state?.agent?.headline ?? "…") : "Can't reach Local Harness").font(.title3.weight(.medium)).multilineTextAlignment(.center)
                    chips
                    ForEach(model.state?.pendingApprovals ?? []) { a in
                        ApprovalCard(approval: a, busy: model.deciding.contains(a.id)) { ok in Task { await model.decide(a, approve: ok) } }
                    }
                    if let st = model.state, let rid = st.focusRequestID, let steps = st.steps?[rid] {
                        StepTimeline(steps: steps, title: "\(st.requests?[rid]?.goal ?? rid) · \(st.requests?[rid]?.status ?? "")")
                    }
                    LazyVStack(spacing: 8) { ForEach(model.timeline) { TimelineRow(event: $0).id($0.seq) } }
                    if let e = model.lastError, !model.reachable { Text(e).font(.caption2).foregroundStyle(.secondary) }
                }.padding()
            }
            .onChange(of: model.events.last?.seq) { _, s in if let s { withAnimation { proxy.scrollTo(s, anchor: .bottom) } } }
        }
        .toolbar { Button { showDetails = true } label: { Image(systemName: "list.bullet.rectangle") } }
        .sheet(isPresented: $showDetails) { DetailsView(state: model.state).frame(minWidth: 420, minHeight: 480) }
        .task { model.start() }
    }
    var chips: some View {
        HStack(spacing: 8) {
            chip("cpu", model.state?.modelName ?? "model ?")
            chip("wrench.and.screwdriver", "MCP \((model.state?.mcp ?? [:]).values.filter { $0.status == "ok" }.count)/\((model.state?.mcp ?? [:]).values.filter { $0.enabled ?? true }.count)")
            chip("puzzlepiece.extension", "\((model.state?.adapters ?? [:]).values.filter { $0.status == "loaded" }.count) adapters")
            chip("doc.text.magnifyingglass", "\(model.state?.index?.files_total ?? 0) files")
            chip("number", "rev \(model.state?.revision ?? 0)")
        }.font(.caption)
    }
    func chip(_ icon: String, _ text: String) -> some View {
        Label(text, systemImage: icon).padding(.horizontal, 10).padding(.vertical, 5).background(.thinMaterial, in: Capsule())
    }
}

/// Read-only drill-down: requests (VerifiedAction), goals, MCP and index status straight from state.
struct DetailsView: View {
    let state: HarnessState?
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section("Requests") {
                    ForEach(state?.sortedRequests ?? []) { r in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack { Text(r.status).bold().foregroundStyle(r.status == "DONE" ? .green : r.status == "FAILED" ? .red : r.status == "BLOCKED" ? .orange : .blue); Text(r.id).foregroundStyle(.secondary) }
                            Text(r.goal)
                            if let n = r.next_action { Text("Next: \(n)").font(.caption) }
                            Text("\(r.evidence.count) evidence · attempt \(r.attempts) · \(state?.steps?[r.id]?.count ?? 0) steps").font(.caption2).foregroundStyle(.secondary)
                            if let steps = state?.steps?[r.id], !steps.isEmpty {
                                DisclosureGroup("Steps") { StepTimeline(steps: steps, title: r.id) }.font(.caption)
                            }
                        }
                    }
                }
                Section("Goals") {
                    ForEach(state?.goals ?? []) { g in
                        VStack(alignment: .leading) {
                            Text(g.name).bold(); Text(g.goal).font(.caption)
                            if let p = state?.goals_progress?[g.id] { ProgressView(value: p.percent, total: 100) { Text("\(Int(p.done))/\(Int(p.total)) done").font(.caption2) } }
                        }
                    }
                }
                Section("Recent tool calls") {
                    ForEach((state?.tool_calls ?? [:]).values.sorted { ($0.requested_at ?? "") > ($1.requested_at ?? "") }.prefix(20)) { t in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack { Text(t.qualifiedName).font(.callout.monospaced()); Spacer(); Text(t.status).font(.caption) }
                            if let m = t.method_used { Text("via \(m)").font(.caption2).foregroundStyle(.secondary) }
                        }
                    }
                }
                Section("Sandboxes") {
                    ForEach((state?.sandboxes ?? [:]).values.sorted { $0.id > $1.id }.prefix(10)) { b in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack { Text(b.id).font(.caption.monospaced()); Spacer(); Text("\(b.engine) · exit \(b.exit_code.map(String.init) ?? "…")").font(.caption) }
                            Text("\(b.diff?.files_changed ?? 0) files changed · \(b.promotion?.status ?? "none")").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                Section("Adapters") {
                    ForEach((state?.adapters ?? [:]).sorted { $0.key < $1.key }, id: \.key) { k, v in
                        LabeledContent(k, value: v.error.map { "error: \($0.prefix(60))" } ?? "\(v.status) · \(v.kind ?? "")")
                    }
                }
                Section("MCP servers") {
                    ForEach((state?.mcp ?? [:]).sorted { $0.key < $1.key }, id: \.key) { k, v in
                        LabeledContent(k, value: (v.enabled ?? true) ? "\(v.status) · \((v.tools ?? []).count) tools" : "off")
                    }
                }
                Section("File index") {
                    LabeledContent("Status", value: state?.index?.status ?? "?")
                    LabeledContent("Files", value: "\(state?.index?.files_total ?? 0)")
                    LabeledContent("Embeddings", value: (state?.index?.embeddings ?? false) ? "local" : "keyword only")
                }
            }
            .navigationTitle("State")
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}

/// iPhone/iPad connection settings (URL + token kept in the Keychain).
public struct ConnectionSettings: View {
    @Binding var url: String
    @Binding var token: String
    public init(url: Binding<String>, token: Binding<String>) { _url = url; _token = token }
    public var body: some View {
        Form {
            TextField("https://your-mac.tailnet.ts.net", text: $url)
            SecureField("API token (cat ~/LocalHarness/.api_token)", text: $token)
        }
    }
}
#endif
__LH_EOF_50__
mkdir -p "$S/LocalHarnessApp/Sources/goal-progress-adapter"
cat > "$S/LocalHarnessApp/Sources/goal-progress-adapter/main.swift" <<'__LH_EOF_51__'
import Foundation
import HarnessCore

/// EXAMPLE adapter (kind: exec, written in Swift): rolls request statuses up per goal into state.goals_progress.
struct GoalProgress: Adapter {
    let id = "goal-progress"
    let subscribes = ["core.started", "requests.*.status", "goals"]

    func react(change: StateChange, state: JSONValue) async -> [StateMutation] {
        guard case .object(let requests)? = state["requests"], let goals = state["goals"]?.array else { return [] }
        var progress: [String: JSONValue] = [:]
        for g in goals {
            guard let gid = g["id"]?.string else { continue }
            var counts: [String: Double] = [:]
            for (_, r) in requests where r["goal_id"]?.string == gid { counts[r["status"]?.string ?? "?", default: 0] += 1 }
            let total = counts.values.reduce(0, +), done = counts["DONE"] ?? 0
            progress[gid] = .object(["name": g["name"] ?? .null, "total": .number(total), "done": .number(done),
                                     "by_status": .object(counts.mapValues { .number($0) }), "percent": .number(total > 0 ? (done / total * 100).rounded() : 0)])
        }
        let new = JSONValue.object(progress)
        return state["goals_progress"] == new ? [] : [StateMutation(.set, "goals_progress", new, event: "goals.progress")]
    }
}

await ExecAdapterHost.run(GoalProgress())
__LH_EOF_51__
mkdir -p "$S/LocalHarnessApp/Sources/harness-cli"
cat > "$S/LocalHarnessApp/Sources/harness-cli/main.swift" <<'__LH_EOF_52__'
import Foundation
import HarnessCore
import HarnessMCP

// harness-cli (macOS/Linux):
//   status | state | watch [seconds] | approve <tool_call_id> | deny <tool_call_id>   (state API; approve/deny is the only write)
//   adapters                                                                        (adapter manifests on disk vs. loaded in state)
//   tools | call <server> <tool> '<json>'                                           (direct MCP diagnostics via the official MCP Swift SDK)
let args = Array(CommandLine.arguments.dropFirst())
let home = ConfigLoader.harnessHome()
let env = ConfigLoader.environment(home: home)
let config = (try? ConfigLoader.load(home: home)) ?? HarnessConfig(name: "Local Harness", api_url: nil, core: nil)
let token = (try? String(contentsOf: home.appendingPathComponent(".api_token"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
let api = StateClient(base: env["HARNESS_URL"].flatMap(URL.init(string:)) ?? config.backendURL, token: env["HARNESS_TOKEN"] ?? token)

func line(_ s: HarnessState) -> String {
    let loaded = (s.adapters ?? [:]).filter { $0.value.status == "loaded" }.keys.sorted()
    let mcp = (s.mcp ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key):\($0.value.status)" }
    return "rev=\(s.revision) core=\(s.core?.status ?? "?") agent=\(s.agent?.status ?? "?") \"\(s.agent?.headline ?? "")\" model=\(s.modelName ?? "?") requests=\(s.requests?.count ?? 0) pending_approvals=\(s.pendingApprovals.map(\.id)) index=\(s.index?.status ?? "?")/\(s.index?.files_total ?? 0) mcp=\(mcp) adapters=\(loaded)"
}

switch args.first ?? "status" {
case "status":
    do { print(line(try await api.state())) } catch { print("backend unreachable at \(api.base): \(error)"); exit(1) }
case "state":
    let s = try await api.state(); let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
    print(String(decoding: try e.encode(s), as: UTF8.self))
case "watch":
    let until = Date().addingTimeInterval(Double(args.count > 1 ? args[1] : "60") ?? 60)
    var s = try await api.state(); var last = max(0, s.revision - 15)
    print(line(s))
    while Date() < until {
        for ev in try await api.events(after: last) { last = ev.seq; if let t = ev.timelineText { print("#\(ev.seq) \(ev.ts.dropFirst(11).prefix(8)) [\(ev.actor)] \(t)") } }
        s = try await api.state(since: s.revision, wait: Int(min(25, max(1, until.timeIntervalSinceNow))))
    }
    print(line(s))
case "approve", "deny":
    guard args.count > 1 else { print("usage: \(args[0]) <tool_call_id>"); exit(2) }
    try await api.decide(approvalID: args[1], approve: args[0] == "approve"); print("\(args[0] == "approve" ? "approved" : "denied") \(args[1])")
case "adapters":
    let dir = home.appendingPathComponent("adapters")
    let ids = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { !$0.hasPrefix("_") && !$0.hasPrefix(".") }.sorted()
    let live = (try? await api.state())?.adapters ?? [:]
    for id in ids { if let m = try? ConfigLoader.manifest(id, home: home) { print("\(id)\t\(m.kind)\t\(live[id]?.status ?? "not running")\tsubscribes=\(m.subscribes ?? [])\twrites=\(m.writes ?? [])") } }
case "tools":
    let hub = MCPHub(servers: (try? ConfigLoader.mcpServers(home: home)) ?? [:], env: env)
    let (tools, errors) = await hub.listTools()
    for t in tools { print("\(t.qualifiedName)\t\(t.description.prefix(70))") }
    for (k, v) in errors { print("ERROR \(k): \(v)") }
    await hub.shutdown()
case "call":
    guard args.count >= 3 else { print("usage: call <server> <tool> '<json>'"); exit(2) }
    let hub = MCPHub(servers: (try? ConfigLoader.mcpServers(home: home)) ?? [:], env: env)
    let r = try await hub.callTool(server: args[1], tool: args[2], arguments: JSONValue.parse(args.count > 3 ? args[3] : "{}") ?? .object([:]))
    print("isError=\(r.isError)\n\(r.text)")
    await hub.shutdown()
default:
    print("usage: harness-cli status | state | watch [seconds] | approve <id> | deny <id> | adapters | tools | call <server> <tool> '<json>'")
}
__LH_EOF_52__
mkdir -p "$S/LocalHarnessApp/Sources/mac-operator-adapter"
cat > "$S/LocalHarnessApp/Sources/mac-operator-adapter/main.swift" <<'__LH_EOF_53__'
import Foundation
import HarnessCore

// mac-operator: exec adapter that operates the Mac for tool_calls on server "mac".
// Order of methods per operation: Accessibility (AXUIElement) -> AppleScript/JXA -> Shortcuts CLI -> ScreenCaptureKit + Vision OCR + CGEvent.
// Every attempt is recorded in tool_calls.<id>.attempts and the winning method in tool_calls.<id>.method_used (and the event log).
// Risky actions are never executed without status "approved" in state (defence in depth on top of the agent's approval rule).

struct OpRequest { var action: String; var app: String?; var role: String?; var title: String?; var identifier: String?; var value: String?; var shortcut: String? }
struct Attempt { var method: String; var ok: Bool; var detail: String
    var json: JSONValue { .object(["method": .string(method), "ok": .bool(ok), "detail": .string(String(detail.prefix(600)))]) } }

let readOnlyActions: Set<String> = ["read_ui", "find", "ocr_find"]
let catalog: [(String, String)] = [
    ("read_ui", "Read the accessibility tree of an app (role/title/value), optionally filtered by role/title. Read-only."),
    ("press", "Press a button/menu item found by role+title in an app. Risky: needs approval."),
    ("set_value", "Set the value of a field found by role+title (or identifier). Risky: needs approval."),
    ("type", "Type text into the focused element of an app. Risky: needs approval."),
    ("open_app", "Open/activate an app by name. Risky: needs approval."),
    ("run_shortcut", "Run a named Shortcut (shortcuts run). Risky: needs approval."),
]

func schema(_ action: String) -> JSONValue {
    var props: [String: JSONValue] = ["app": .object(["type": .string("string"), "description": .string("App name, e.g. Finder")])]
    for k in ["role", "title", "identifier"] { props[k] = .object(["type": .string("string")]) }
    if ["set_value", "type"].contains(action) { props["value"] = .object(["type": .string("string")]) }
    if action == "run_shortcut" { props = ["shortcut": .object(["type": .string("string")]), "value": .object(["type": .string("string"), "description": .string("optional text input")])] }
    return .object(["type": .string("object"), "properties": .object(props)])
}

// MARK: - methods (macOS only; on Linux every method reports "unavailable")
#if os(macOS)
import AppKit
import ApplicationServices
import ScreenCaptureKit
import Vision

enum AX {
    static func appElement(_ name: String?) -> (AXUIElement, NSRunningApplication)? {
        guard let name else { return nil }
        guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == name || $0.bundleIdentifier == name }) else { return nil }
        return (AXUIElementCreateApplication(app.processIdentifier), app)
    }
    static func attr(_ e: AXUIElement, _ a: String) -> String? {
        var v: CFTypeRef?; guard AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success else { return nil }
        return v.map { "\($0)" }
    }
    static func children(_ e: AXUIElement) -> [AXUIElement] {
        var v: CFTypeRef?; guard AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &v) == .success else { return [] }
        return (v as? [AXUIElement]) ?? []
    }
    static func find(_ root: AXUIElement, _ op: OpRequest, limit: Int = 4000) -> AXUIElement? {
        var queue = [root], seen = 0
        while !queue.isEmpty && seen < limit {
            let e = queue.removeFirst(); seen += 1
            let roleOK = op.role.map { attr(e, kAXRoleAttribute) == $0 } ?? true
            let titleOK = op.title.map { t in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].contains { attr(e, $0)?.localizedCaseInsensitiveContains(t) == true } } ?? true
            let idOK = op.identifier.map { attr(e, kAXIdentifierAttribute) == $0 } ?? true
            if roleOK && titleOK && idOK && (op.role != nil || op.title != nil || op.identifier != nil) { return e }
            queue.append(contentsOf: children(e))
        }
        return nil
    }
    static func dump(_ root: AXUIElement, _ op: OpRequest, max: Int = 200) -> String {
        var out: [String] = [], queue: [(AXUIElement, Int)] = [(root, 0)]
        while let (e, d) = queue.first, out.count < max {
            queue.removeFirst()
            let role = attr(e, kAXRoleAttribute) ?? "?", title = attr(e, kAXTitleAttribute) ?? attr(e, kAXDescriptionAttribute) ?? ""
            if (op.role.map { $0 == role } ?? true) && (op.title.map { title.localizedCaseInsensitiveContains($0) } ?? true) {
                out.append(String(repeating: "  ", count: min(d, 8)) + "\(role) \"\(title)\"" + (attr(e, kAXValueAttribute).map { " = \($0.prefix(80))" } ?? ""))
            }
            if d < 12 { queue.append(contentsOf: children(e).map { ($0, d + 1) }) }
        }
        return out.joined(separator: "\n")
    }
    static func run(_ op: OpRequest) -> Attempt {
        guard AXIsProcessTrusted() else { return Attempt(method: "accessibility", ok: false, detail: "Accessibility permission not granted to Local Harness Operator") }
        if op.action == "open_app" { return Attempt(method: "accessibility", ok: false, detail: "not an AX operation") }
        guard let (root, app) = appElement(op.app) else { return Attempt(method: "accessibility", ok: false, detail: "app not running: \(op.app ?? "nil")") }
        switch op.action {
        case "read_ui", "find": return Attempt(method: "accessibility", ok: true, detail: dump(root, op))
        case "type":
            app.activate()
            var focused: CFTypeRef?
            guard AXUIElementCopyAttributeValue(root, kAXFocusedUIElementAttribute as CFString, &focused) == .success, let f = focused else { return Attempt(method: "accessibility", ok: false, detail: "no focused element") }
            let r = AXUIElementSetAttributeValue(f as! AXUIElement, kAXValueAttribute as CFString, (op.value ?? "") as CFString)
            return Attempt(method: "accessibility", ok: r == .success, detail: "set focused value: \(r.rawValue)")
        default:
            guard let e = find(root, op) else { return Attempt(method: "accessibility", ok: false, detail: "element not found by role/title/identifier") }
            let r = op.action == "press" ? AXUIElementPerformAction(e, kAXPressAction as CFString)
                                         : AXUIElementSetAttributeValue(e, kAXValueAttribute as CFString, (op.value ?? "") as CFString)
            return Attempt(method: "accessibility", ok: r == .success, detail: "\(op.action) -> AXError \(r.rawValue)")
        }
    }
}

enum Script {
    static func esc(_ s: String?) -> String { (s ?? "").replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
    static func run(_ op: OpRequest) -> Attempt {
        let app = esc(op.app), title = esc(op.title), value = esc(op.value)
        let src: String
        switch op.action {
        case "open_app": src = "tell application \"\(app)\" to activate"
        case "press": src = "tell application \"System Events\" to tell process \"\(app)\" to click (first UI element of entire contents of window 1 whose name is \"\(title)\")"
        case "set_value": src = "tell application \"System Events\" to tell process \"\(app)\" to set value of (first UI element of entire contents of window 1 whose name is \"\(title)\") to \"\(value)\""
        case "type": src = "tell application \"\(app)\" to activate\ntell application \"System Events\" to keystroke \"\(value)\""
        case "read_ui", "find": src = "tell application \"System Events\" to tell process \"\(app)\" to get {role, name} of entire contents of window 1"
        default: return Attempt(method: "applescript", ok: false, detail: "no script for \(op.action)")
        }
        var err: NSDictionary?
        let out = NSAppleScript(source: src)?.executeAndReturnError(&err)
        if let err { return Attempt(method: "applescript", ok: false, detail: "\(err[NSAppleScript.errorMessage] ?? err)") }
        return Attempt(method: "applescript", ok: true, detail: out?.stringValue ?? "ok")
    }
}

enum Shortcuts {
    static func run(_ op: OpRequest, map: [String: String]) -> Attempt {
        guard let name = op.action == "run_shortcut" ? op.shortcut : map[op.action] else { return Attempt(method: "shortcuts", ok: false, detail: "no Shortcut configured for \(op.action)") }
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
        var args = ["run", name]
        let input = FileManager.default.temporaryDirectory.appendingPathComponent("lh-shortcut-\(UUID().uuidString).json")
        let payload = JSONValue.object(["app": .string(op.app ?? ""), "title": .string(op.title ?? ""), "value": .string(op.value ?? "")]).compact
        if (try? payload.write(to: input, atomically: true, encoding: .utf8)) != nil { args += ["--input-path", input.path] }
        let out = Pipe(); p.arguments = args; p.standardOutput = out; p.standardError = out
        do { try p.run(); p.waitUntilExit() } catch { return Attempt(method: "shortcuts", ok: false, detail: "\(error)") }
        try? FileManager.default.removeItem(at: input)
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return Attempt(method: "shortcuts", ok: p.terminationStatus == 0, detail: "shortcuts run \(name): exit \(p.terminationStatus) \(text)")
    }
}

enum OCR {
    static func screenshot() async throws -> CGImage {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else { throw NSError(domain: "ocr", code: 1, userInfo: [NSLocalizedDescriptionKey: "no display"]) }
        let cfg = SCStreamConfiguration(); cfg.width = display.width * 2; cfg.height = display.height * 2
        return try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: display, excludingWindows: []), configuration: cfg)
    }
    static func locate(_ text: String, in image: CGImage) throws -> CGRect? {
        let req = VNRecognizeTextRequest(); req.recognitionLevel = .accurate
        try VNImageRequestHandler(cgImage: image).perform([req])
        let hit = (req.results ?? []).first { $0.topCandidates(1).first?.string.localizedCaseInsensitiveContains(text) == true }
        return hit?.boundingBox
    }
    static func click(at p: CGPoint) {
        for t in [CGEventType.leftMouseDown, .leftMouseUp] { CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap) }
    }
    static func type(_ s: String) {
        for ch in s.utf16 { for down in [true, false] { let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down); var c = ch; e?.keyboardSetUnicodeString(stringLength: 1, unicodeString: &c); e?.post(tap: .cghidEventTap) } }
    }
    static func run(_ op: OpRequest) async -> Attempt {
        guard let target = op.title, !target.isEmpty else { return Attempt(method: "ocr_cgevent", ok: false, detail: "needs a visible title to look for") }
        do {
            if let a = op.app { NSWorkspace.shared.runningApplications.first { $0.localizedName == a }?.activate() }
            let img = try await screenshot()
            guard let box = try locate(target, in: img) else { return Attempt(method: "ocr_cgevent", ok: false, detail: "text '\(target)' not found on screen") }
            let screen = NSScreen.main?.frame ?? .zero   // Vision: normalized, origin bottom-left; CGEvent: points, origin top-left
            let p = CGPoint(x: (box.midX) * screen.width, y: (1 - box.midY) * screen.height)
            if readOnlyActions.contains(op.action) { return Attempt(method: "ocr_cgevent", ok: true, detail: "found '\(target)' at \(Int(p.x)),\(Int(p.y))") }
            click(at: p)
            if ["set_value", "type"].contains(op.action) { type(op.value ?? "") }
            return Attempt(method: "ocr_cgevent", ok: true, detail: "clicked '\(target)' at \(Int(p.x)),\(Int(p.y))" + (op.value.map { " and typed \($0.count) chars" } ?? ""))
        } catch { return Attempt(method: "ocr_cgevent", ok: false, detail: "\(error)") }
    }
}

func perform(_ op: OpRequest, methods: [String], shortcutMap: [String: String]) async -> [Attempt] {
    var attempts: [Attempt] = []
    for m in methods {
        let a: Attempt
        switch m {
        case "accessibility": a = await MainActor.run { AX.run(op) }
        case "applescript": a = await MainActor.run { Script.run(op) }
        case "shortcuts": a = Shortcuts.run(op, map: shortcutMap)
        case "ocr_cgevent": a = await OCR.run(op)
        default: a = Attempt(method: m, ok: false, detail: "unknown method")
        }
        attempts.append(a)
        if a.ok { break }
    }
    return attempts
}
#else
func perform(_ op: OpRequest, methods: [String], shortcutMap: [String: String]) async -> [Attempt] {
    methods.map { Attempt(method: $0, ok: false, detail: "unavailable: macOS-only (AXUIElement/AppleScript/Shortcuts/ScreenCaptureKit)") }
}
#endif

// MARK: - adapter
struct MacOperator: Adapter {
    let id = "mac-operator"
    let subscribes = ["core.started", "tool_calls.*.status"]
    let cfg = ExecAdapterHost.config

    func react(change: StateChange, state: JSONValue) async -> [StateMutation] {
        var muts: [StateMutation] = []
        let enabled = cfg["enabled_actions"]?.array?.compactMap(\.string) ?? catalog.map(\.0)
        if change.keys.contains("core.started") {
            let tools: [JSONValue] = catalog.filter { enabled.contains($0.0) }.map { .object(["name": .string($0.0), "description": .string($0.1), "input_schema": schema($0.0)]) }
            #if os(macOS)
            let status = "ok"
            #else
            let status = "error"
            #endif
            muts.append(StateMutation(.set, "mcp.mac", .object(["enabled": .bool(true), "status": .string(status), "tools": .array(catalog.filter { enabled.contains($0.0) }.map { .string($0.0) }),
                                                                 "tool_schemas": .array(tools), "adapter": .string(id), "error": status == "ok" ? .null : .string("mac-operator only runs on macOS")]), event: "mcp.status"))
        }
        guard case .object(let calls)? = state["tool_calls"] else { return muts }
        let methods = cfg["methods"]?.array?.compactMap(\.string) ?? ["accessibility", "applescript", "shortcuts", "ocr_cgevent"]
        let shortcutMap = (cfg["shortcut_fallbacks"].flatMap { try? $0.to([String: String].self) }) ?? [:]
        for (tid, tc) in calls where tc["server"]?.string == "mac" {
            let status = tc["status"]?.string ?? "", action = tc["tool"]?.string ?? ""
            guard status == "queued" || status == "approved" else { continue }
            if !enabled.contains(action) {
                muts.append(StateMutation(.merge, "tool_calls.\(tid)", .object(["status": .string("failed"), "result": .string("action '\(action)' is not enabled in mac-operator manifest")]), event: "tool.failed")); continue
            }
            if !readOnlyActions.contains(action) && status != "approved" {   // risky without an approval in state: hold it
                muts.append(StateMutation(.merge, "tool_calls.\(tid)", .object(["status": .string("needs_approval"), "reason": .string("mac-operator: '\(action)' changes the Mac and needs your approval")]),
                                          event: "approval.requested", data: .object(["request_id": tc["request_id"] ?? .null, "tool": .string("mac__\(action)"), "arguments": tc["arguments"] ?? .null])))
                continue
            }
            let a = tc["arguments"] ?? .object([:])
            let op = OpRequest(action: action, app: a["app"]?.string, role: a["role"]?.string, title: a["title"]?.string, identifier: a["identifier"]?.string, value: a["value"]?.string, shortcut: a["shortcut"]?.string)
            let attempts = await perform(op, methods: action == "run_shortcut" ? ["shortcuts"] : methods, shortcutMap: shortcutMap)
            let win = attempts.first { $0.ok }
            muts.append(StateMutation(.merge, "tool_calls.\(tid)", .object([
                "status": .string(win == nil ? "failed" : "done"), "method_used": win.map { .string($0.method) } ?? .null,
                "attempts": .array(attempts.map(\.json)), "result": .string(win?.detail ?? attempts.map { "\($0.method): \($0.detail)" }.joined(separator: " | ")),
                "finished_at": .string(ISO8601DateFormatter().string(from: Date()))]),
                event: win == nil ? "tool.failed" : "tool.done",
                data: .object(["request_id": tc["request_id"] ?? .null, "tool": .string("mac__\(action)"), "method_used": win.map { .string($0.method) } ?? .null,
                               "result": .string(String((win?.detail ?? "all methods failed").prefix(200)))])))
        }
        return muts
    }
}

await ExecAdapterHost.run(MacOperator())
__LH_EOF_53__
mkdir -p "$S/LocalHarnessApp/Tests/HarnessCoreTests"
cat > "$S/LocalHarnessApp/Tests/HarnessCoreTests/HarnessCoreTests.swift" <<'__LH_EOF_54__'
import XCTest
@testable import HarnessCore

final class HarnessCoreTests: XCTestCase {
    func testEnvExpansion() {
        let env = ["HOME": "/Users/testuser", "EMPTY": ""]
        XCTAssertEqual(ConfigLoader.expand("${HOME}/code", env: env), "/Users/testuser/code")
        XCTAssertEqual(ConfigLoader.expand("${LLM_MODEL:-qwen3.8:27b}", env: env), "qwen3.8:27b")
        XCTAssertEqual(ConfigLoader.expand("${EMPTY:-x}", env: env), "x")
    }
    func testGlob() {
        XCTAssertTrue(Glob.match("files__*", "files__search_files"))
        XCTAssertFalse(Glob.match("files__*", "mac__press"))
    }
    func testToolSpecOpenAIShape() {
        let t = ToolSpec(server: "files", name: "search_files", description: "d", inputSchema: .null)
        XCTAssertEqual(t.openAI["function"]?["name"]?.string, "files__search_files")
    }
    func testDecodesV2StateAndOrb() throws {
        let json = #"{"schema_version":2,"revision":7,"updated_at":"t","core":{"status":"running","watch_mode":"fsevents","started_at":"t","pid":1},"adapters":{"mac-operator":{"status":"loaded","kind":"exec","version":"1.0.0","provides":["tools:mac"],"subscribes":[],"writes":[],"loaded_at":"t","error":null}},"agent":{"status":"waiting_approval","headline":"Waiting","current_request":null},"goals":[{"id":"g","name":"G","goal":"x","request_ids":[]}],"goals_progress":{"g":{"name":"G","total":2,"done":1,"by_status":{"DONE":1,"BLOCKED":1},"percent":50}},"requests":{"r1":{"id":"r1","goal":"x","status":"BLOCKED","evidence":[],"attempts":0,"waiting_tools":["t1"],"step":1}},"tool_calls":{"t1":{"id":"t1","request_id":"r1","call_id":"c","server":"mac","tool":"press","arguments":{"app":"Finder"},"status":"needs_approval","requested_at":"t"},"t0":{"id":"t0","server":"mac","tool":"read_ui","status":"done","method_used":"accessibility","attempts":[{"method":"accessibility","ok":true,"detail":"ok"}]}},"mcp":{"files":{"enabled":true,"status":"ok","tools":["search_files"],"error":null,"adapter":"mcp-stdio","tool_schemas":[]}},"models":{"ollama":{"model":"qwen3.8:27b","reachable":true}},"index":{"status":"ok","files_total":3},"notifications":[{"at":"t","level":"error","text":"x"}],"conversations":{},"steps":{"r1":[{"seq":1,"ref":"llm:r1:0","adapter":"ollama","action":"model step 1","method":"qwen3.8:27b","status":"done","started_at":"t","ended_at":"t","duration_ms":1500,"summary":"asked for 1 tool call(s)"},{"seq":2,"ref":"tool:t1","adapter":"mac-operator","action":"mac__press","method":null,"status":"pending","started_at":"t","ended_at":null,"duration_ms":null,"summary":"waiting for your approval","tool_call_id":"t1"}]},"sandboxes":{"s1":{"id":"s1","request_id":"r1","source":"/x","engine":"sandbox-exec","command":"swift test","status":"done","exit_code":0,"duration_ms":10,"diff":{"added":[],"modified":["a"],"deleted":[],"files_changed":1},"promotion":{"status":"none"}}}}"#
        let s = try JSONDecoder().decode(HarnessState.self, from: Data(json.utf8))
        XCTAssertEqual(s.pendingApprovals.map(\.id), ["t1"])
        XCTAssertEqual(s.tool_calls?["t0"]?.method_used, "accessibility")
        XCTAssertEqual(s.modelName, "qwen3.8:27b")
        XCTAssertEqual(s.goals_progress?["g"]?.percent, 50)
        XCTAssertEqual(s.focusRequestID, "r1")
        XCTAssertEqual(s.steps?["r1"]?.map(\.seq), [1, 2]); XCTAssertEqual(s.steps?["r1"]?.first?.durationText, "1.5 s")
        XCTAssertEqual(s.sandboxes?["s1"]?.diff?.files_changed, 1)
        XCTAssertEqual(OrbState(s, reachable: true), .waiting)
        XCTAssertEqual(OrbState(s, reachable: false), .offline)
    }
    func testEventTimelineText() throws {
        let e = try JSONDecoder().decode(HarnessEvent.self, from: Data(#"{"seq":3,"ts":"2026-11-29T03:00:00+0800","type":"approval.requested","actor":"verified-action-agent","data":{"tool":"mac__press","arguments":{"app":"Finder"}}}"#.utf8))
        XCTAssertTrue(e.timelineText!.hasPrefix("Needs your approval: mac__press"))
        let d = try JSONDecoder().decode(HarnessEvent.self, from: Data(#"{"seq":5,"ts":"t","type":"tool.done","actor":"mac-operator","data":{"tool":"mac__read_ui","result":"ok","method_used":"applescript"}}"#.utf8))
        XCTAssertTrue(d.timelineText!.hasSuffix("(via applescript)"))
        let hb = try JSONDecoder().decode(HarnessEvent.self, from: Data(#"{"seq":4,"ts":"t","type":"llm.running","actor":"ollama","data":{}}"#.utf8))
        XCTAssertNil(hb.timelineText)
    }
    func testReadsAdapterManifest() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("lh-swift-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("adapters/mcp-stdio"), withIntermediateDirectories: true)
        try #"{"id":"mcp-stdio","kind":"python","config":{"servers":{"files":{"enabled":true,"command":"python3","args":["${HARNESS_HOME}/f.py"]},"off":{"enabled":false,"command":"x"}}}}"#.write(to: home.appendingPathComponent("adapters/mcp-stdio/adapter.json"), atomically: true, encoding: .utf8)
        let s = try ConfigLoader.mcpServers(home: home)
        XCTAssertEqual(Array(s.keys), ["files"])
        XCTAssertEqual(s["files"]?.args, [home.path + "/f.py"])
    }
}
__LH_EOF_54__
chmod +x "$S/install.sh" "$S/uninstall.sh" "$S/adapters/mac-operator/run.sh"
bash "$S/install.sh"
