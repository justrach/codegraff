#!/usr/bin/env python3
"""Offline #1930 guard: ACP and the line REPL stop after one failed compaction.

A loopback Responses server drops every connection starting at the first
forced compaction. On the next explicit retry the endpoint returns; the old
opaque state must still reach compaction and its replacement must reach the
answer. A reachable but unusable compaction reply must not block the answer.

Usage: python3 scripts/test-acp-compaction-failure-resend.py [path/to/graff]
"""
import importlib.util
import json
import os
import select
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

from chatgpt_signin_fixture import assert_signin, signin_env
from codex_ws_mock import CodexMock

spec = importlib.util.spec_from_file_location(
    "reload_count", Path(__file__).with_name("test-acp-reload-compaction-count.py")
)
reload_count = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reload_count)
Acp, GRAFF, threshold = reload_count.Acp, reload_count.GRAFF, reload_count.threshold
MODEL = "chatgpt-new/gpt-6.1-sol"
BLOB = "C" * 24_000
RECOVERED = "recovered-opaque-state"
ANSWER = "fixture answer received"
# Cross 95% with new user input, not before the REPL sits at its next prompt.
PROMPT = "please finish the fourth fixture turn: " + "synthetic context grain " * 80 + "ready"


def forced(req):
    return threshold(req.body) == 1000


def has_blob(req, blob):
    return any(i.get("encrypted_content") == blob for i in req.body.get("input", []) if isinstance(i, dict))


class Script:
    def __init__(self):
        self.mode = "warm"
        self.emitted = False
        self.input_tokens = 10_000
        self.dropping = False

    def raw(self, req):
        if self.mode == "outage" and forced(req):
            self.dropping = True
        return b"" if self.mode == "outage" and self.dropping else None

    def __call__(self, req):
        n = req.ordinal
        reply = {"type": "message", "id": f"msg_{n}", "status": "completed", "role": "assistant",
                 "content": [{"type": "output_text", "text": ANSWER, "annotations": []}]}
        out = [reply]
        if not self.emitted:
            self.emitted = True
            out.insert(0, {"type": "compaction", "id": "cmp_1", "encrypted_content": BLOB})
        if self.mode == "recovery" and forced(req):
            out = [{"type": "compaction", "id": "cmp_2", "encrypted_content": RECOVERED}]
        usage = {"input_tokens": self.input_tokens, "input_tokens_details": {"cached_tokens": 0},
                 "output_tokens": 1, "total_tokens": self.input_tokens + 1}
        events = [{"type": "response.output_item.done", "output_index": i, "item": it} for i, it in enumerate(out)]
        events.append({"type": "response.completed", "response": {"id": f"resp_{n}", "output": out, "usage": usage}})
        return events


def fixture(tmp, port):
    home, cwd = tmp / "home", tmp / "work"
    cwd.mkdir()
    (home / ".harness").mkdir(parents=True)
    (home / ".harness" / "settings.json").write_text(json.dumps({"ai_title": False, "skills": {"codedbpro": False}}))
    (tmp / "mcp.json").write_text('{"mcpServers":{}}')
    unset = [k for k in os.environ if k.endswith("_API_KEY") or k.startswith(("GRAFF_", "CODEX_", "HARNESS_"))]
    env = {"HOME": str(home), "NO_COLOR": "1", "GRAFF_FLEET": "off", "GRAFF_NO_TELEMETRY": "1",
           "GRAFF_LEARN_AUTO": "off", "GRAFF_BEHAVIOR_UPLOAD": "off", "GRAFF_MCP_CONFIG": str(tmp / "mcp.json"),
           "GRAFF_FLAKE_RETRY_MS": "10", "GRAFF_CODEX_WS": "off", **signin_env(home, port, access_token="mock")}
    return cwd, env, [k for k in unset if k not in env]


def run_case(label, mock, script, prompt, window, mode):
    script.input_tokens = window * 95 // 100 - 100
    prompt("second fixture turn")
    prompt("third fixture turn")
    assert not any(forced(q) for q in mock.recorded_requests()), f"{label}: preflight fired before the fixture was warm"
    before = len(mock.recorded_requests())
    script.mode = mode
    result, text = prompt(PROMPT)
    ended = len(mock.recorded_requests())
    time.sleep(0.3)
    sent = mock.recorded_requests()[before:]
    for q in sent:
        assert_signin(q, "mock")
    n_force = sum(forced(q) for q in sent)
    n_answer = len(sent) - n_force
    print(f"{label} {mode}: {n_force} forced-compaction + {n_answer} answer attempts; {len(sent) - (ended - before)} after prompt settled", flush=True)
    assert len(sent) == ended - before, f"{label}: a request went out after the turn settled"
    if mode == "unusable":
        assert (n_force, n_answer) == (1, 1) and result and ANSWER in text, (label, text)
        assert has_blob(sent[-1], BLOB), f"{label}: unusable compaction discarded its opaque history"
        return

    # Recover even on a red build so the failed run still records actual counts.
    script.mode, script.input_tokens = "recovery", 10_000
    before = len(mock.recorded_requests())
    recovered, reply = prompt(PROMPT)
    sends = mock.recorded_requests()[before:]
    print(f"{label} explicit retry: {sum(forced(q) for q in sends)} forced-compaction + {sum(not forced(q) for q in sends)} answer attempts", flush=True)
    assert (n_force, n_answer) == (6, 0), f"{label}: expected one compaction retry ladder only, got {n_force} forced + {n_answer} answers"
    assert not result and "Context compaction failed" in text and "HttpConnectionClosing" in text, (label, text)
    assert all(has_blob(q, BLOB) for q in sent), f"{label}: old opaque state was lost during retries"
    assert recovered and ANSWER in reply, (label, reply)
    assert len(sends) == 2 and forced(sends[0]) and not forced(sends[1]), f"{label}: retry did not compact then answer"
    assert has_blob(sends[0], BLOB) and has_blob(sends[1], RECOVERED), f"{label}: retry did not preserve and replace the opaque state"
    assert PROMPT in json.dumps(sends[0].body["input"]), f"{label}: identical explicit retry did not reach the provider"


def run(surface, mode, window):
    script = Script()
    mock = CodexMock(events_for_request=script, raw_for_request=script.raw)
    port = mock.start()
    try:
        with tempfile.TemporaryDirectory(prefix="graff-compaction-gate-") as tmp:
            cwd, env, unset = fixture(Path(tmp), port)
            if surface == "ACP":
                acp = Acp(cwd, {**{k: v for k, v in os.environ.items() if k not in unset}, **env}, MODEL)
                try:
                    acp.request("initialize", {"protocolVersion": 1})
                    sid = acp.request("session/new", {"cwd": str(cwd), "mcpServers": []})["result"]["sessionId"]

                    def prompt(text):
                        mark = len(acp.events)
                        r = acp.request("session/prompt", {"sessionId": sid, "prompt": [{"type": "text", "text": text}]}, timeout=45)
                        ok = (r.get("result") or {}).get("stopReason") == "end_turn"
                        return ok, json.dumps(acp.events[mark:] if ok else r)

                    _, window = acp.prompt(sid, "start fixture conversation")[-1]
                    run_case(surface, mock, script, prompt, window, mode)
                finally:
                    acp.close()
            else:
                # Test the actual line loop, not the terminal editor. A local
                # slash command queued after each prompt is handled only after
                # the turn (including the REPL's error cleanup) has settled.
                child_env = {**{k: v for k, v in os.environ.items() if k not in unset}, **env}
                with subprocess.Popen([str(GRAFF), "repl", "--yolo", "--model", MODEL], cwd=cwd, env=child_env,
                                      stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as repl:
                    def prompt(text):
                        marker = b"graff-fixture-settled"
                        repl.stdin.write(text.encode() + b"\n/" + marker + b"\n")
                        repl.stdin.flush()
                        output = bytearray()
                        deadline = time.monotonic() + 45
                        # Match the handler's response, not the echoed input.
                        while b"unknown command: /" + marker not in output:
                            remaining = deadline - time.monotonic()
                            if remaining <= 0 or not select.select([repl.stdout], [], [], remaining)[0]:
                                raise AssertionError(f"REPL did not settle: {output[-500:]!r}")
                            chunk = os.read(repl.stdout.fileno(), 8192)
                            assert chunk, f"REPL exited before marker: {output[-500:]!r}"
                            output.extend(chunk)
                        reply = output.decode(errors="replace")
                        return ANSWER in reply, reply

                    try:
                        prompt("start fixture conversation")
                        run_case(surface, mock, script, prompt, window, mode)
                        repl.stdin.close()
                        assert repl.wait(timeout=5) == 0, "REPL did not exit cleanly"
                    finally:
                        if repl.poll() is None:
                            repl.kill()
    finally:
        mock.stop()
    return window


def followup_case(stage):
    """Acknowledge a steer while forced compaction is blocked, not between requests."""
    started, release = threading.Event(), threading.Event()
    script = Script()
    steer = "prioritize the small fixture change"
    cancel = stage == "cancel"

    def hold():
        started.set()
        release.wait(12)

    def raw(req):
        if forced(req) and stage == "headers":
            hold()
        return None

    def events(req):
        if forced(req) and stage != "headers":
            # Slow SSE consumes this iterator only after sending headers.
            def body():
                yield {"type": "response.created", "response": {"id": "quiet"}}
                hold()
                yield from script(req)
            return body()
        return script(req)

    mock = CodexMock(events_for_request=events, raw_for_request=raw,
                     delay_for_request=lambda q: .01 if forced(q) else 0)
    port = mock.start()
    try:
        with tempfile.TemporaryDirectory(prefix="graff-compact-steer-") as tmp:
            cwd, env, unset = fixture(Path(tmp), port)
            env = {**{k: v for k, v in os.environ.items() if k not in unset}, **env}
            acp = Acp(cwd, env, MODEL)
            try:
                init = {"protocolVersion": 1, "clientCapabilities": {"session": {"compaction": {}}}}
                new = {"cwd": str(cwd), "mcpServers": []}
                acp.request("initialize", init)
                sid = acp.request("session/new", new)["result"]["sessionId"]
                _, window = acp.prompt(sid, "start fixture conversation")[-1]
                script.input_tokens = window * 95 // 100 - 100
                acp.prompt(sid, "second fixture turn")
                acp.prompt(sid, "third fixture turn")
                mark, before = len(acp.events), len(mock.recorded_requests())
                script.mode, script.input_tokens = "recovery", 10_000
                acp.next_id += 1
                target = acp.next_id

                def send(method, params, **fields):
                    frame = {"jsonrpc": "2.0", "method": method, "params": {"sessionId": sid, **params}, **fields}
                    acp.proc.stdin.write((json.dumps(frame) + "\n").encode())
                    acp.proc.stdin.flush()

                send("session/prompt", {"prompt": [{"type": "text", "text": PROMPT}]}, id=target)
                assert started.wait(8), "did not reach forced compaction"
                # A large steer cannot fit the remaining space. It must wait
                # for the pass, or survive a stop and a process restart.
                if stage in ("complete", "cancel"):
                    steer += " sample" * 12_000
                ack = acp.request("_session/steering", {"sessionId": sid, "prompt": steer}, timeout=3)
                assert ack.get("result", {}).get("outcome") == "injected", ack
                if stage in ("complete", "cancel"):
                    ack = acp.request("session/prompt", {"sessionId": sid, "prompt": "second update"}, timeout=3)
                    assert ack["result"]["stopReason"] == "end_turn", ack
                    if cancel:
                        send("session/cancel", {})
                    else:
                        release.set()
                reply = acp.until(lambda r: r.get("id") == target, "steer during " + stage, timeout=5)
                assert reply["result"]["stopReason"] == ("cancelled" if cancel else "end_turn"), reply
                updates = [u for e in acp.events[mark:] for u in [e.get("params", {}).get("update", {})]
                           if u.get("sessionUpdate") == "compaction_update"]
                status = "completed" if stage == "complete" else "cancelled"
                assert [u["status"] for u in updates] == ["in_progress", status], updates
                assert updates[0]["compactionId"] == updates[1]["compactionId"]
                if cancel:
                    assert len(mock.recorded_requests()) == before + 1
                    acp.close()
                    release.set()
                    acp = Acp(cwd, env, MODEL)
                    acp.request("initialize", init)
                    acp.request("session/new", new)
                    acp.request("session/load", {"sessionId": sid, **new})
                    acp.prompt(sid, "resume fixture")
                sent = mock.recorded_requests()[before:]
                assert forced(sent[0]) and not forced(sent[-1])
                assert len(sent) == (3 if cancel else 2), len(sent)
                items = json.dumps(sent[1].body["input"])
                assert items.count(steer) == 1, f"{stage}: acknowledged follow-up missing or duplicated"
                assert has_blob(sent[1], RECOVERED if stage == "complete" else BLOB), "wrong state after preflight"
                if stage in ("complete", "cancel"):
                    assert items.count("second update") == 1 and items.index(steer) < items.index("second update")
                else:
                    assert threshold(sent[1].body), "answer lost the in-stream compaction directive"
                assert sent[-1].body.get("tool_choice") == "auto" and ANSWER in json.dumps(acp.events[mark:] if not cancel else acp.events)
                print(f"PASS ACP follow-up during compaction: {stage}", flush=True)
            finally:
                release.set()
                acp.close()
    finally:
        mock.stop()


def main():
    # Ask ACP for the actual model window once on a working path and reuse it in REPL.
    window = run("ACP", "unusable", None)
    problems = []
    for surface in ("ACP", "REPL"):
        try:
            run(surface, "outage", window)
        except AssertionError as err:
            problems.append(f"{surface}: {err}")
    for stage in ("headers", "body", "complete", "cancel"):
        try:
            followup_case(stage)
        except AssertionError as err:
            problems.append(f"{stage}: {err}")
    if problems:
        sys.exit("\n".join(problems))


if __name__ == "__main__":
    main()
