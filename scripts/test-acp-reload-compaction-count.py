#!/usr/bin/env python3
"""#1686: a reloaded ACP session keeps the provider's count of its compaction state.

For each first-party OpenAI Responses route (codex over SSE, chatgpt-new over
its default WebSocket transport), against a scripted loopback mock:

1. process A: the first reply carries an 8 MB opaque compaction item and the
   mock reports 80,000 input tokens; one warm follow-up lets graff count it;
2. process B: a NEW graff process loads the session, `/help` (no model call)
   reports the restored meter, then one ordinary prompt runs.

Asserted: the saved session records the count; the restored meter stays at
the counted ~80k instead of bytes/16 (~508k, 188% of the window); the
prompt after reload needs no forced compaction (threshold 1000); and the wire
follows OpenAI's compaction guide (store=false, the compaction item replayed
as-is). Offline: fake credentials, no provider calls.

A second variant replaces the compaction item with a 2.4 MB opaque reasoning
item, which saves no state count: the provider's count sits BELOW the local
estimate (bytes/4 alone exceeds the window), and the reload must keep that
count rather than re-estimate the history.

Usage: python3 scripts/test-acp-reload-compaction-count.py [path/to/graff]
"""
import json, os, queue, signal, subprocess, sys, tempfile, threading, time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "scripts"))
from codex_ws_mock import CodexMock  # noqa: E402

GRAFF = Path(sys.argv[1] if len(sys.argv) > 1 else REPO / "zig-out/bin/graff").resolve()
BLOB = "A" * 8_000_000
REASONING = "R" * 2_400_000
USAGE = {"input_tokens": 80_000, "input_tokens_details": {"cached_tokens": 0}, "output_tokens": 1, "total_tokens": 80_001}


def threshold(body):
    for cm in body.get("context_management") or []:
        if isinstance(cm, dict) and cm.get("type") == "compaction":
            return cm.get("compact_threshold")
    return None


class Script:
    """The mock emits the state once (as an in-stream compaction would), then plain replies."""

    def __init__(self, state):
        self.emitted = False
        self.state = state

    def __call__(self, req):
        n = req.ordinal
        compaction = {"type": "compaction", "id": "cmp_1", "encrypted_content": BLOB}
        reasoning = {"type": "reasoning", "id": "rs_1", "summary": [], "encrypted_content": REASONING}
        reply = {"type": "message", "id": f"msg_{n}", "status": "completed", "role": "assistant",
                 "content": [{"type": "output_text", "text": "ok", "annotations": []}]}
        if threshold(req.body) == 1000:
            out = [compaction]
        elif not self.emitted:
            self.emitted = True
            out = [compaction if self.state == "compaction" else reasoning, reply]
        else:
            out = [reply]
        events = [{"type": "response.output_item.done", "output_index": i, "item": it} for i, it in enumerate(out)]
        events.append({"type": "response.completed", "response": {"id": f"resp_{n}", "output": out, "usage": USAGE}})
        return events


def compactions(events):
    """Final statuses of the ACP compaction_update events seen so far."""
    return [u["status"] for e in events for u in [((e.get("params") or {}).get("update") or {})]
            if u.get("sessionUpdate") == "compaction_update" and u.get("status") != "in_progress"]


class Acp:
    def __init__(self, cwd, env, model):
        self.err = open(cwd / f"acp-{time.time_ns()}.stderr", "w")
        self.proc = subprocess.Popen([str(GRAFF), "acp", "--yolo", "--model", model], cwd=cwd, env=env,
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.err,
                                     start_new_session=True)
        self.chunks, self.pending, self.next_id, self.events = queue.SimpleQueue(), b"", 0, []
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        try:
            while chunk := os.read(self.proc.stdout.fileno(), 1 << 20):
                self.chunks.put(chunk)
        except OSError:
            pass
        self.chunks.put(None)

    def request(self, method, params, timeout=90):
        self.next_id += 1
        target = self.next_id
        self.proc.stdin.write((json.dumps({"jsonrpc": "2.0", "id": target, "method": method, "params": params}) + "\n").encode())
        self.proc.stdin.flush()
        return self.until(lambda item: item.get("id") == target and "method" not in item, method, timeout)

    def until(self, done, what, timeout=90):
        """Read lines (keeping every one in self.events) until done(line)."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if b"\n" not in self.pending:
                try:
                    chunk = self.chunks.get(timeout=.1)
                except queue.Empty:
                    continue
                if chunk is None:
                    self.err.flush()
                    tail = Path(self.err.name).read_text(errors="replace")[-6000:]
                    raise AssertionError(f"ACP exited during {what}; stderr tail:\n{tail}")
                self.pending += chunk
            while b"\n" in self.pending:
                line, self.pending = self.pending.split(b"\n", 1)
                item = json.loads(line)
                self.events.append(item)
                if done(item):
                    return item
        raise AssertionError(f"ACP {what} timed out")

    def prompt(self, sid, text):
        mark = len(self.events)
        r = self.request("session/prompt", {"sessionId": sid, "prompt": [{"type": "text", "text": text}]})
        if "messageId" in (r.get("result") or {}):
            # ACP v2: answered on insertion; the turn ends with state_update idle.
            idle = self.until(lambda e: e.get("method") == "session/update" and (e["params"].get("update") or {}).get("state") == "idle"
                              and e["params"].get("sessionId") == sid, "the v2 turn")
            assert idle["params"]["update"].get("stopReason") == "end_turn", (text, idle)
        else:
            assert (r.get("result") or {}).get("stopReason") == "end_turn", (text, r)
        return [(u.get("used"), u.get("size")) for e in self.events[mark:]
                for u in [((e.get("params") or {}).get("update") or {})] if u.get("sessionUpdate") == "usage_update"]

    def close(self):
        try:
            self.proc.stdin.close()
            self.proc.wait(timeout=10)
        except Exception:
            os.killpg(self.proc.pid, signal.SIGKILL)
            self.proc.wait(timeout=5)
        self.err.close()


def setup(route, state, tmp, port, extra_env=None):
    """A fresh home and work dir for one route; returns (cwd, env, model)."""
    home, cwd = tmp / route / state / "home", tmp / route / state / "work"
    cwd.mkdir(parents=True)
    (home / ".harness").mkdir(parents=True)
    (home / ".harness" / "settings.json").write_text(json.dumps({"ai_title": False, "skills": {"codedbpro": False}}))
    (tmp / "mcp.json").write_text('{"mcpServers":{}}')
    env = {k: v for k, v in os.environ.items() if not k.endswith("_API_KEY") and not k.startswith(("GRAFF_", "CODEX_", "HARNESS_"))}
    env.update(HOME=str(home), NO_COLOR="1", GRAFF_FLEET="off", GRAFF_NO_TELEMETRY="1", GRAFF_LEARN_AUTO="off",
               GRAFF_BEHAVIOR_UPLOAD="off", GRAFF_MCP_CONFIG=str(tmp / "mcp.json"))
    if route == "codex":
        codex_home = home / "codex"
        codex_home.mkdir()
        (codex_home / "auth.json").write_text(json.dumps({"tokens": {"access_token": "mock", "account_id": "acct"}}))
        env.update(CODEX_HOME=str(codex_home), GRAFF_CODEX_WS="off",
                   GRAFF_CODEX_URL=f"http://127.0.0.1:{port}/backend-api/codex/responses")
        model = "codex/gpt-5.5"
    else:
        creds = home / ".graff" / "credentials"
        creds.mkdir(parents=True, mode=0o700)
        record = creds / "chatgpt-new.json"
        record.write_text(json.dumps({"access_token": "mock", "scopes": ["chatgpt.tokens.use.direct"],
                                      "expires_at": int(time.time()) + 86_400}))
        record.chmod(0o600)
        env.update(GRAFF_CHATGPT_URL=f"http://127.0.0.1:{port}/v1/responses")
        model = "chatgpt-new/gpt-6.1-sol"
    env.update(extra_env or {})
    return cwd, env, model


def run(route, state, tmp):
    script = Script(state)
    mock = CodexMock(events_for_request=script)
    port = mock.start()
    try:
        cwd, env, model = setup(route, state, tmp, port)
        new = {"cwd": str(cwd), "mcpServers": []}

        a = Acp(cwd, env, model)
        a.request("initialize", {"protocolVersion": 1, "clientCapabilities": {"session": {"compaction": {}}}})
        sid = a.request("session/new", new)["result"]["sessionId"]
        a.prompt(sid, "start")
        arrived = compactions(a.events)
        warm = a.prompt(sid, "warm follow-up")
        a.close()
        if state == "compaction":
            # ADR 0371: the in-stream compaction is reported when its reply lands,
            # once; the later cut to the item does not report it again.
            assert arrived == ["completed"], f"{route}: compaction updates on arrival {arrived}"
            assert compactions(a.events) == ["completed"], f"{route}: compaction updates {compactions(a.events)}"
            notes = [json.loads(l).get("detail", "") for f in (cwd / ".graff" / "traces").glob("*.jsonl")
                     for l in f.read_text().splitlines() if '"compact"' in l]
            assert any(n.startswith("server compacted the context in-stream: context ~8000") for n in notes), notes
        else:
            assert compactions(a.events) == [], f"{route}: reasoning reported as a compaction"
        saved = [json.loads(f.read_text()) for f in (cwd / ".graff" / "sessions").glob("*.session.json")]
        assert len(saved) == 1, saved
        if state == "compaction":
            count = saved[0].get("opaque_state_count") or {}
            assert count.get("state_bytes") == len(BLOB) and count.get("tokens", 0) > 0, count
        else:
            # No state record: only the saved meter pair carries the count, below its estimate.
            assert "opaque_state_count" not in saved[0], saved[0].get("opaque_state_count")
            assert saved[0]["context_tokens"] < saved[0]["context_local_tokens"], (saved[0]["context_tokens"], saved[0]["context_local_tokens"])

        b = Acp(cwd, env, model)
        b.request("initialize", {"protocolVersion": 1})
        b.request("session/new", new)
        b.request("session/load", {"sessionId": sid, **new})
        before = len(mock.recorded_requests())
        restored = b.prompt(sid, "/help")
        assert len(mock.recorded_requests()) == before, "an informational command called the model"
        b.prompt(sid, "after reload")
        b.close()
        after = mock.recorded_requests()[before:]

        used, size = restored[-1]
        warm_used = warm[-1][0]
        assert used <= warm_used + 1_000, f"{route}/{state}: restored meter {used}/{size}, warm {warm_used}"
        assert not any(threshold(q.body) == 1000 for q in after), f"{route}/{state}: reload forced a compaction"
        assert len(after) == 1, f"{route}/{state}: {len(after)} requests after reload"
        for q in mock.recorded_requests():
            assert q.body.get("store") is False, (route, q.ordinal, q.body.get("store"))
            for item in q.body.get("input") or []:
                if isinstance(item, dict) and item.get("type") == "compaction":
                    assert item == {"type": "compaction", "id": "cmp_1", "encrypted_content": BLOB}, f"{route}: compaction item altered"
        print(f"ok {route}/{state}: warm {warm_used}/{size}, restored {used}/{size}, {len(after)} request after reload, no forced compaction")
    finally:
        mock.stop()


class CutScript(Script):
    """Like Script, but a request that starts from the compaction item is
    counted small, as the provider counts the cut context."""

    def __call__(self, req):
        events = super().__call__(req)
        first = next((i for i in req.body.get("input") or [] if i.get("role") != "developer"), {})
        if first.get("type") == "compaction":
            events[-1]["response"]["usage"] = dict(USAGE, input_tokens=CUT_TOKENS, total_tokens=CUT_TOKENS + 1)
        return events


CUT_TOKENS = 12_000


def run_cut(route, tmp, v2=False):
    """ADR 0371: the in-stream item arrives over the compaction line, so the
    next turn cuts local history to it. The cut reclaims the session arena;
    reading the old history after that crashed the session (a use-after-free
    the unit suite cannot see: it has no session arena). Two more turns must
    run on the cut history, the compaction is reported once, and the cut
    turn's meter shows the cut context. ACP v2 (GRAFF_ACP_V2=1, protocol 2)
    must behave the same with no v1 capability."""
    script = CutScript("compaction")
    mock = CodexMock(events_for_request=script)
    port = mock.start()
    label = f"{route}/cut{'/v2' if v2 else ''}"
    try:
        cwd, env, model = setup(route, "cut-v2" if v2 else "cut", tmp, port,
                                {"GRAFF_COMPACT_PCT": "5", **({"GRAFF_ACP_V2": "1"} if v2 else {})})
        a = Acp(cwd, env, model)
        init = a.request("initialize", {"protocolVersion": 2} if v2 else
                         {"protocolVersion": 1, "clientCapabilities": {"session": {"compaction": {}}}})
        assert init["result"]["protocolVersion"] == (2 if v2 else 1), init
        sid = a.request("session/new", {"cwd": str(cwd), "mcpServers": []})["result"]["sessionId"]
        a.prompt(sid, "start")
        arrived = compactions(a.events)
        before = len(mock.recorded_requests())
        cut_meter = a.prompt(sid, "after the cut")
        a.prompt(sid, "and once more")
        a.close()
        assert arrived == ["completed"], f"{label}: compaction updates on arrival {arrived}"
        assert cut_meter and cut_meter[-1][0] < 40_000, f"{label}: the cut turn's meter {cut_meter}"
        ids = [u["compactionId"] for e in a.events for u in [((e.get("params") or {}).get("update") or {})]
               if u.get("sessionUpdate") == "compaction_update"]
        assert len(ids) == 2 * len(set(ids)), f"{label}: compaction ids {ids}"
        cut = [i for i in mock.recorded_requests()[before].body.get("input") or [] if i.get("role") != "developer"]
        assert cut and cut[0].get("type") == "compaction", f"{label}: the next turn was not cut to the item: {cut[:1]}"
        assert compactions(a.events).count("completed") == 1 + sum(threshold(q.body) == 1000 for q in mock.recorded_requests()), (
            f"{label}: the cut reported the arrival again: {compactions(a.events)}")
        print(f"ok {label}: cut to the server item at the next turn, two more turns, reported once, meter {cut_meter[-1][0]}")
    finally:
        mock.stop()


def main():
    with tempfile.TemporaryDirectory() as tmp:
        for route in ("codex", "chatgpt-new"):
            for state in ("compaction", "reasoning"):
                run(route, state, Path(tmp))
            run_cut(route, Path(tmp))
            run_cut(route, Path(tmp), v2=True)


if __name__ == "__main__":
    main()
