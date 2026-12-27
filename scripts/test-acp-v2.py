#!/usr/bin/env python3
"""ACP v2 (GRAFF_ACP_V2=1) wire shapes over a real `graff acp` process, and
v1 staying byte-compatible when the gate is closed."""
import json
import os
import selectors
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import acp_v2_fixture as wire


class Acp:
    def __init__(self, binary, root, v2):
        env = {"HOME": str(root), "PATH": "/usr/bin:/bin", "TERM": "dumb",
               "LMSTUDIO_API_KEY": "fixture", "GRAFF_NO_ADOPT": "1",
               "GRAFF_NO_TELEMETRY": "1", "GRAFF_FLEET": "off"}
        if v2:
            env["GRAFF_ACP_V2"] = "1"
        self.child = subprocess.Popen([str(binary), "acp", "--yolo", "--model", "lmstudio"],
                                      cwd=root, env=env, stdin=subprocess.PIPE,
                                      stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        self.poll = selectors.DefaultSelector()
        self.poll.register(self.child.stdout, selectors.EVENT_READ)
        self.buffer = b""
        self.seen = []

    def send(self, message):
        self.child.stdin.write((json.dumps(message) + "\n").encode())
        self.child.stdin.flush()

    def until(self, done, timeout=10):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            while b"\n" in self.buffer:
                line, self.buffer = self.buffer.split(b"\n", 1)
                message = json.loads(line)  # stdout must stay protocol-clean
                self.seen.append(message)
                if done(message):
                    return message
            if self.poll.select(.1):
                chunk = os.read(self.child.stdout.fileno(), 65536)
                assert chunk, "ACP exited early"
                self.buffer += chunk
        raise AssertionError("timed out; saw:\n" + "\n".join(json.dumps(m) for m in self.seen[-20:]))

    def close(self):
        self.poll.close()
        self.child.kill()
        self.child.wait()


def updates(seen, kind):
    return [m["params"]["update"] for m in seen
            if m.get("method") == "session/update" and m["params"]["update"].get("sessionUpdate") == kind]


def v2(binary, root):
    acp = Acp(binary, root, True)
    try:
        acp.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
            "protocolVersion": 2, "capabilities": {"auth": {"terminal": {}}},
            "info": {"name": "v2-test", "version": "1"}}})
        init = acp.until(lambda m: m.get("id") == 1)["result"]
        assert init["protocolVersion"] == 2, init
        assert "agentCapabilities" not in init and "agentInfo" not in init, init
        assert init["capabilities"]["session"]["mcp"] == {"stdio": {}, "http": {}}, init
        assert init["info"]["name"] == "graff", init
        assert init["authMethods"][0]["methodId"] == "graff-login", init
        acp.send({"jsonrpc": "2.0", "id": 2, "method": "session/new",
                  "params": {"cwd": str(root), "mcpServers": []}})
        sid = acp.until(lambda m: m.get("id") == 2)["result"]["sessionId"]
        # A local slash command inserts a user message without a model call.
        acp.send({"jsonrpc": "2.0", "id": 3, "method": "session/prompt",
                  "params": {"sessionId": sid, "prompt": [{"type": "text", "text": "/help"}]}})
        acp.until(lambda m: m.get("method") == "session/update"
                  and m["params"]["update"].get("sessionUpdate") == "state_update"
                  and m["params"]["update"].get("state") == "idle")
        ack = next(m for m in acp.seen if m.get("id") == 3)
        message_id = ack["result"]["messageId"]
        assert list(ack["result"]) == ["messageId"], ack
        users = updates(acp.seen, "user_message")
        assert users and users[-1]["messageId"] == message_id, users
        assert users[-1]["content"] == [{"type": "text", "text": "/help"}], users
        states = [(u["state"], u.get("stopReason")) for u in updates(acp.seen, "state_update")]
        assert states == [("running", None), ("idle", "end_turn")], states
        chunks = updates(acp.seen, "agent_message_chunk")
        assert chunks and all(c.get("messageId") for c in chunks), chunks
        names = {m["params"]["update"]["sessionUpdate"] for m in acp.seen if m.get("method") == "session/update"}
        assert not {n for n in names if n.startswith("gui_")}, names
        order = [i for i, m in enumerate(acp.seen) if m.get("id") == 3
                 or (m.get("method") == "session/update" and m["params"]["update"].get("state") == "idle")]
        assert order == sorted(order) and len(order) == 2, "prompt ack must precede idle"
        acp.send({"jsonrpc": "2.0", "id": 4, "method": "session/close", "params": {"sessionId": sid}})
        closed = acp.until(lambda m: m.get("id") == 4)
        assert closed.get("result") == {}, closed
    finally:
        acp.close()


def v1(binary, root):
    acp = Acp(binary, root, False)
    try:
        acp.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": 2}})
        init = acp.until(lambda m: m.get("id") == 1)["result"]
        assert init["protocolVersion"] == 1 and "agentCapabilities" in init, init
        acp.send({"jsonrpc": "2.0", "id": 2, "method": "session/new", "params": {"cwd": str(root), "mcpServers": []}})
        sid = acp.until(lambda m: m.get("id") == 2)["result"]["sessionId"]
        acp.send({"jsonrpc": "2.0", "id": 3, "method": "session/prompt",
                  "params": {"sessionId": sid, "prompt": [{"type": "text", "text": "/help"}]}})
        done = acp.until(lambda m: m.get("id") == 3)
        assert done["result"] == {"stopReason": "end_turn"}, done
        assert not updates(acp.seen, "state_update") and not updates(acp.seen, "user_message")
        assert all("messageId" not in c for c in updates(acp.seen, "agent_message_chunk"))
    finally:
        acp.close()


FIRST_PROMPT = "Remember the blue replay fixture."
FIRST_REPLY = "The blue replay fixture is stored."
SECOND_PROMPT = "What was the replay fixture?"
SECOND_REPLY = "The replay fixture was blue."


class ReplayModel(wire.Model):
    """Respond by prompt, so optional auxiliary requests cannot consume a turn."""
    def next_reply(self, body):
        with self._lock:
            self.requests.append(body)
        if not body.get("tools"):
            return {"text": "Replay fixture"}
        text = json.dumps(body.get("messages", []))
        if SECOND_PROMPT in text:
            return {"text": SECOND_REPLY}
        if FIRST_PROMPT in text:
            return {"text": FIRST_REPLY}
        return {"text": "Unexpected replay fixture request"}


def message_text(rows, sid, role):
    """Collect both replay snapshots and live/v1 chunks for the given role."""
    parts = []
    for update in wire.updates(rows, sid):
        if update["sessionUpdate"] not in (role + "_message", role + "_message_chunk"):
            continue
        content = update.get("content", [])
        content = content if isinstance(content, list) else [content]
        parts.extend(block.get("text", "") for block in content if isinstance(block, dict))
    return "".join(parts)


def first_turn(binary, root, work, model, port, preview):
    with wire.Acp(binary, root, work, port, gate=preview) as first:
        first.initialize(2 if preview else 1)
        sid = wire.result(first.setup())["sessionId"]
        start = len(first.seen)
        reply = wire.result(first.response(first.prompt(sid, FIRST_PROMPT), timeout=30))
        if preview:
            assert reply.get("messageId"), reply
            assert wire.idle(first, sid, start)["stopReason"] == "end_turn", first.seen[start:]
        else:
            assert reply == {"stopReason": "end_turn"}, reply
        assert FIRST_REPLY in message_text(first.seen[start:], sid, "agent"), first.seen[start:]
        assert first.disconnect() == 0  # Save and end this process, not session/close.
    assert any(FIRST_PROMPT in json.dumps(req.get("messages", [])) and req.get("tools")
               for req in model.requests), model.requests
    return sid


def resume_v2(binary):
    model = ReplayModel()
    idle_state = {"sessionUpdate": "state_update", "state": "idle", "background": []}
    with wire.sandbox(model) as (root, work, _, port):
        sid = first_turn(binary, root, work, model, port, True)
        with wire.Acp(binary, root, work, port) as resumed:
            resumed.initialize(2)
            calls = len(model.requests)
            start = len(resumed.seen)
            reply = resumed.setup("session/resume", sessionId=sid, replayFrom={"type": "start"})
            wire.result(reply)
            rows = resumed.seen[start:]
            markers = [i for i, row in enumerate(rows) if wire.session_update(row, kind="replay_complete")]
            assert len(markers) == 1, rows
            marker = markers[0]
            assert rows[marker]["params"] == {"sessionId": sid, "update": {"sessionUpdate": "replay_complete"}}, rows
            assert marker < rows.index(reply), rows
            before = rows[:marker]
            assert FIRST_PROMPT in message_text(before, sid, "user"), before
            assert FIRST_REPLY in message_text(before, sid, "agent"), before
            after = wire.updates(rows[marker + 1:rows.index(reply)], sid)
            assert after == [idle_state], rows
            assert len(model.requests) == calls, "resume replay must not invoke the model"
            # A client waits for the root marker and successful response before
            # sending again. Exercise an actual model-backed turn after that.
            start = len(resumed.seen)
            ack = wire.result(resumed.response(resumed.prompt(sid, SECOND_PROMPT), timeout=30))
            assert ack.get("messageId"), ack
            assert wire.idle(resumed, sid, start)["stopReason"] == "end_turn", resumed.seen[start:]
            assert SECOND_REPLY in message_text(resumed.seen[start:], sid, "agent"), resumed.seen[start:]
            assert not wire.updates(resumed.seen[start:], kind="replay_complete"), resumed.seen[start:]
        matching = [req for req in model.requests if req.get("tools")
                    and SECOND_PROMPT in json.dumps(req.get("messages", []))]
        assert matching, model.requests
        restored_context = json.dumps(matching[-1]["messages"])
        assert FIRST_PROMPT in restored_context and FIRST_REPLY in restored_context, restored_context

        # An unknown save must fail without a barrier; an ordinary no-replay
        # resume must neither replay history nor claim it has finished replay.
        with wire.Acp(binary, root, work, port) as plain:
            plain.initialize(2)
            start = len(plain.seen)
            bad = plain.setup("session/resume", sessionId="missing-fixture-session", replayFrom={"type": "start"})
            assert "error" in bad and "result" not in bad, bad
            assert not wire.updates(plain.seen[start:]), plain.seen[start:]
            start = len(plain.seen)
            reply = plain.setup("session/resume", sessionId=sid)
            wire.result(reply)
            assert wire.updates(plain.seen[start:plain.seen.index(reply)], sid) == [idle_state], plain.seen[start:]
            # A subsequent RPC response fences any earlier notifications.
            assert "error" in plain.call("fixture/unknown", {})
            rows = plain.seen[start:]
            assert not wire.updates(rows, kind="replay_complete"), rows
            assert not wire.updates(rows, sid, "user_message") and not wire.updates(rows, sid, "agent_message"), rows
        with wire.Acp(binary, root, work, port) as null_cursor:
            null_cursor.initialize(2)
            start = len(null_cursor.seen)
            reply = null_cursor.setup("session/resume", sessionId=sid, replayFrom=None)
            wire.result(reply)
            assert wire.updates(null_cursor.seen[start:null_cursor.seen.index(reply)], sid) == [idle_state], null_cursor.seen[start:]
            assert "error" in null_cursor.call("fixture/unknown", {})
            rows = null_cursor.seen[start:]
            assert not wire.updates(rows, kind="replay_complete"), rows
            assert not wire.updates(rows, sid, "user_message") and not wire.updates(rows, sid, "agent_message"), rows

        # Empty retained history still has a root barrier. Derive the fixture
        # from an actual Graff save, without creating a transcript for it.
        saves = work / ".graff" / "sessions"
        saved = json.loads((saves / (sid + ".session.json")).read_text())
        empty = "empty-replay-fixture"
        saved["messages"] = []
        (saves / (empty + ".session.json")).write_text(json.dumps(saved))
        with wire.Acp(binary, root, work, port) as blank:
            blank.initialize(2)
            start = len(blank.seen)
            reply = blank.setup("session/resume", sessionId=empty, replayFrom={"type": "start"})
            wire.result(reply)
            rows = blank.seen[start:]
            assert wire.updates(rows[:rows.index(reply)], empty) == [{"sessionUpdate": "replay_complete"}, idle_state], rows


def resume_v1(binary):
    model = ReplayModel()
    with wire.sandbox(model) as (root, work, _, port):
        sid = first_turn(binary, root, work, model, port, False)
        with wire.Acp(binary, root, work, port, gate=False) as resumed:
            resumed.initialize(1)
            start = len(resumed.seen)
            wire.result(resumed.setup("session/load", sessionId=sid))
            rows = resumed.seen[start:]
            assert FIRST_PROMPT in message_text(rows, sid, "user"), rows
            assert FIRST_REPLY in message_text(rows, sid, "agent"), rows
            assert not wire.updates(rows, kind="replay_complete"), rows
            start = len(resumed.seen)
            reply = wire.result(resumed.response(resumed.prompt(sid, SECOND_PROMPT), timeout=30))
            assert reply == {"stopReason": "end_turn"}, reply
            assert SECOND_REPLY in message_text(resumed.seen[start:], sid, "agent"), resumed.seen[start:]
            assert not wire.updates(resumed.seen[start:], kind="replay_complete"), resumed.seen[start:]
        matching = [req for req in model.requests if req.get("tools")
                    and SECOND_PROMPT in json.dumps(req.get("messages", []))]
        assert matching, model.requests
        restored_context = json.dumps(matching[-1]["messages"])
        assert FIRST_PROMPT in restored_context and FIRST_REPLY in restored_context, restored_context


def negotiation(binary):
    with wire.sandbox() as (root, work, _, port), wire.Acp(binary, root, work, port) as acp:
        wire.error(acp.setup(), -32600)
        unsupported = wire.error(acp.call('initialize', {'protocolVersion': 0, 'info': {'name': 'test', 'version': '1'}}, validate=False), -32022)
        assert unsupported['data'] == {'requested': 0, 'supported': [1, 2]}
        acp.initialize(2)
        for bad in [None, 1.25, 2 ** 53, -(2 ** 53)]:
            acp.send_raw(json.dumps({'jsonrpc': '2.0', 'method': 'session/new', 'id': bad,
                                     'params': {'cwd': str(work)}}).encode())
            row = acp.until(lambda m: 'error' in m)
            assert row['id'] is None
            wire.error(row, -32600)
        wire.result(acp.setup())
        wire.error(acp.call('initialize', {'protocolVersion': 1}, validate=False), -32600)


def insertion_retries(binary):
    with wire.sandbox(wire.Model([{'text': 'ok'}], hold=[0])) as (root, work, model, port):
        with wire.Acp(binary, root, work, port) as acp:
            acp.initialize(2)
            sid = wire.result(acp.setup())['sessionId']
            for bad in ['', 123, 'é' * 256]:
                wire.error(acp.call('session/prompt', {'sessionId': sid, 'prompt': [wire.TEXT('test')],
                                                       'idempotencyKey': bad}, validate=False), -32602)
            wire.error(acp.call('session/prompt', {'sessionId': sid, 'prompt': [{'type': 'audio'}]}, validate=False), -32602)
            key = 'é' * 255
            reply = wire.result(acp.response(acp.prompt(sid, 'test', key)))
            assert model.entered[0].wait(5)
            try:
                assert wire.result(acp.response(acp.prompt(sid, 'test', key))) == reply
            finally:
                model.release[0].set()
            assert wire.idle(acp, sid)['stopReason'] == 'end_turn'
            saved = {**reply, '_meta': {'graff/turnOutcome': {'stopReason': 'end_turn'}}}
            assert wire.result(acp.response(acp.prompt(sid, 'test', key))) == saved
            assert len(wire.updates(acp.seen, sid, 'user_message')) == 1
            wire.result(acp.call('session/close', {'sessionId': sid}))
            wire.error(acp.response(acp.prompt(sid, 'test', key)), -32002)
        with wire.Acp(binary, root, work, port) as resumed:
            resumed.initialize(2)
            wire.error(resumed.call('session/resume', {'sessionId': sid, 'cwd': str(work),
                                                       'replayFrom': {'type': 'bogus'}}, validate=False), -32602)
            wire.result(resumed.setup('session/resume', sessionId=sid))
            assert wire.result(resumed.response(resumed.prompt(sid, 'test', key))) == saved
            wire.result(resumed.call('session/close', {'sessionId': sid}))
            assert not wire.updates(resumed.seen, sid, 'user_message')
        assert len([r for r in model.requests if r.get('tools')]) == 1


def main():
    if os.name != "posix":
        print("ACP v2 wire integration: POSIX only")
        return
    binary = Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/graff").resolve()
    with tempfile.TemporaryDirectory(prefix="graff-acp-v2-") as temporary:
        v2(binary, Path(temporary).resolve())
    with tempfile.TemporaryDirectory(prefix="graff-acp-v1-") as temporary:
        v1(binary, Path(temporary).resolve())
    negotiation(binary)
    insertion_retries(binary)
    resume_v2(binary)
    resume_v1(binary)
    print("ACP v2 wire integration: ok")


if __name__ == "__main__":
    main()
