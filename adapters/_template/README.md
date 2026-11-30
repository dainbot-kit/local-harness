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
