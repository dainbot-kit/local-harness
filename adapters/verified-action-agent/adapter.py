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
