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
