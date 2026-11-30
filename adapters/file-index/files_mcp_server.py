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
