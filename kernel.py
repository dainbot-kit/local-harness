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
