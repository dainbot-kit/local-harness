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
