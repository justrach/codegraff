#!/usr/bin/env python3
"""Offline ACP v1 conformance (ADR 0382): JSON-RPC errors for lines that are
not requests, -32002 for unknown sessions, session/list, session/resume
without replay, session/close, argument-only command hints, a cancelled
reply kept in history, and loaded tool rows drawn like live ones."""
import importlib.util
import json
import queue
import sys
import tempfile
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "scripts/eval"))
from mock_model import ScriptedModel

spec = importlib.util.spec_from_file_location("acp_load", REPO / "scripts/test-acp-session-load.py")
acp_load = importlib.util.module_from_spec(spec)
spec.loader.exec_module(acp_load)


class Client(acp_load.Acp):
    def raw(self, text):
        self.proc.stdin.write(text.encode() + b"\n")
        self.proc.stdin.flush()

    def send(self, method, params):
        self.next_id += 1
        self.raw(json.dumps({"jsonrpc": "2.0", "id": self.next_id, "method": method, "params": params}))
        return self.next_id

    def notify(self, method, params):
        self.raw(json.dumps({"jsonrpc": "2.0", "method": method, "params": params}))

    def until(self, predicate, timeout=25):
        deadline = time.monotonic() + timeout
        seen = 0
        while time.monotonic() < deadline:
            while seen < len(self.events):
                item = self.events[seen]
                seen += 1
                if predicate(item):
                    return item
            if b"\n" not in self.pending:
                try:
                    chunk = self.chunks.get(timeout=.1)
                except queue.Empty:
                    continue
                if chunk is None:
                    raise AssertionError(f"ACP exited: {self.exit_detail()}")
                self.pending += chunk
            while b"\n" in self.pending:
                line, self.pending = self.pending.split(b"\n", 1)
                self.events.append(json.loads(line))  # stdout carries nothing but JSON-RPC
        raise AssertionError("ACP deadline exceeded")


def updates(events):
    return [e["params"]["update"] for e in events if e.get("method") == "session/update"]


def run(binary):
    with tempfile.TemporaryDirectory(prefix="graff-acp-conformance-") as temporary:
        cwd = Path(temporary).resolve()
        home = cwd / "home"
        home.mkdir()
        partial = [{"role": "assistant", "content": "Partial answer "}] + [{"content": "still going "}] * 40
        model = ScriptedModel([
            {"tool": "write_file", "arguments": {"path": "notes.txt", "content": "hello\n"}},
            {"text": "Wrote it."},
            {"stream_deltas": partial, "finish": "stop"},
        ])
        port = model.start(0)
        a = Client(binary, cwd, home, port)
        try:
            init = a.request("initialize", {"protocolVersion": 1, "clientInfo": {"name": "conformance", "version": "1"}})
            caps = init["result"]["agentCapabilities"]["sessionCapabilities"]
            assert caps == {"fork": {}, "list": {}, "resume": {}, "close": {}}, caps

            # Lines that are not requests get JSON-RPC errors; a response does not.
            mark = len(a.events)
            a.raw("{ not json")
            a.raw("[]")
            a.raw('{"jsonrpc":"2.0","id":77}')
            a.raw('{"jsonrpc":"2.0","id":"stray-response","result":{}}')
            empty = a.request("session/list", {})
            assert isinstance(empty["result"]["sessions"], list), empty
            errors = [e for e in a.events[mark:] if "error" in e]
            assert [(e["id"], e["error"]["code"]) for e in errors] == [(None, -32700), (None, -32600), (77, -32600)], errors
            assert not any(e.get("id") == "stray-response" for e in a.events)
            bad_cursor = a.request("session/list", {"cursor": "not-a-cursor"})
            assert bad_cursor["error"]["code"] == -32602, bad_cursor

            mark = len(a.events)
            sid = a.request("session/new", {"cwd": str(cwd), "mcpServers": []})["result"]["sessionId"]
            commands = a.until(lambda e: e.get("method") == "session/update" and e["params"]["update"].get("sessionUpdate") == "available_commands_update")
            hints = {c["name"]: c["input"]["hint"] for c in commands["params"]["update"]["availableCommands"]}
            assert hints["swarm"] == "[-n N] <goal>", hints["swarm"]
            assert not any(h.startswith("/") for h in hints.values()), hints

            unknown = a.request("session/prompt", {"sessionId": "nope", "prompt": [{"type": "text", "text": "x"}]})
            assert unknown["error"]["code"] == -32002 and unknown["error"]["data"] == {"sessionId": "nope"}, unknown

            done = a.request("session/prompt", {"sessionId": sid, "prompt": [{"type": "text", "text": "Write notes."}]}, 35)
            assert done["result"]["stopReason"] == "end_turn", done
            assert (cwd / "notes.txt").read_text() == "hello\n"

            save = cwd / ".graff" / "sessions" / f"{sid}.session.json"
            deadline = time.monotonic() + 10
            while not (save.exists() and "Wrote it." in save.read_text()) and time.monotonic() < deadline:
                time.sleep(.05)  # the v1 turn save is asynchronous
            listed = a.request("session/list", {"cwd": str(cwd)})["result"]
            row = next((s for s in listed["sessions"] if s["sessionId"] == sid), None)
            assert row, (listed, sorted(p.name for p in save.parent.glob("*")), save.read_text()[:400] if save.exists() else None)
            assert row["cwd"] == str(cwd) and row.get("updatedAt", "").endswith("Z"), row
            assert "nextCursor" not in listed, listed

            # A cancelled reply keeps the text it streamed, as on the REPL.
            model.after_stream_delta = lambda _delta: time.sleep(.1)
            prompt_id = a.send("session/prompt", {"sessionId": sid, "prompt": [{"type": "text", "text": "Explain slowly."}]})
            a.until(lambda e: e.get("method") == "session/update" and "Partial answer" in json.dumps(e))
            a.notify("session/cancel", {"sessionId": sid})
            cancelled = a.until(lambda e: e.get("id") == prompt_id, 15)
            assert cancelled["result"]["stopReason"] == "cancelled", cancelled
            del model.after_stream_delta
            saved = json.loads((cwd / ".graff" / "sessions" / f"{sid}.session.json").read_text())
            assistant = [json.dumps(m) for m in saved["messages"] if isinstance(m, dict) and m.get("role") == "assistant"]
            assert any("Partial answer" in t and "[response" in t for t in assistant), assistant
        finally:
            a.close()

        # session/resume restores without replay; session/close ends it.
        b = Client(binary, cwd, home, port)
        try:
            b.request("initialize", {"protocolVersion": 1})
            mark = len(b.events)
            resumed = b.request("session/resume", {"sessionId": sid, "cwd": str(cwd), "mcpServers": []})
            assert "configOptions" in resumed["result"], resumed
            replayed = [u for u in updates(b.events[mark:]) if u.get("sessionUpdate") in ("user_message_chunk", "agent_message_chunk", "tool_call")]
            assert not replayed, replayed
            missing = b.request("session/resume", {"sessionId": "missing", "cwd": str(cwd), "mcpServers": []})
            assert missing["error"]["code"] == -32002, missing
            assert b.request("session/close", {"sessionId": "unknown"})["result"] == {}
            assert b.request("session/close", {"sessionId": sid})["result"] == {}
            after = b.request("session/prompt", {"sessionId": sid, "prompt": [{"type": "text", "text": "x"}]})
            assert after["error"]["code"] == -32002, after
            fresh = b.request("session/new", {"cwd": str(cwd), "mcpServers": []})
            assert fresh["error"]["code"] == -32000, fresh
        finally:
            b.close()

        # session/load replays the saved calls as the live turn drew them.
        c = Client(binary, cwd, home, port)
        try:
            c.request("initialize", {"protocolVersion": 1})
            mark = len(c.events)
            c.request("session/load", {"sessionId": sid, "cwd": str(cwd), "mcpServers": []})
            rows = updates(c.events[mark:])
            call = next(u for u in rows if u.get("sessionUpdate") == "tool_call" and u.get("_meta", {}).get("graff/toolName") == "write_file")
            assert call["kind"] == "edit" and call["title"] == "notes.txt" and call["name"] == "write_file", call
            assert call["content"][0]["type"] == "diff" and call["content"][0]["newText"] == "hello\n", call
            assert call["locations"][0]["path"].endswith("notes.txt"), call
            finished = [u for u in rows if u.get("sessionUpdate") == "tool_call_update" and u.get("toolCallId") == call["toolCallId"]]
            assert finished and finished[-1]["status"] == "completed" and "content" not in finished[-1], finished
        finally:
            c.close()
            model.stop()
    print("ACP v1 conformance (ADR 0382): JSON-RPC errors, -32002, list/resume/close, hints, cancel keeps text, rich replay: ok")


if __name__ == "__main__":
    run(Path(sys.argv[1] if len(sys.argv) > 1 else REPO / "zig-out/bin/graff").resolve())
