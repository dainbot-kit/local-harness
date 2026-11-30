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
