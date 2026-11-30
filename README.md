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
