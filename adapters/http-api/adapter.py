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
