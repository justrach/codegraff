#!/usr/bin/env python3
"""Real-PTY regression for line-REPL notices (ADR 0388).

1. A turn that opens with a tool call and no streamed text: MCP progress from
   that tool must appear while the tool runs, not after its result row.
2. An idle, empty prompt: the idle-job warning (GRAFF_JOB_IDLE_WARN_MINS=1
   here, 30 minutes by default) must appear while the prompt waits, above a
   fresh prompt. This case takes a little over a minute.

Offline: a scripted OpenAI-compatible model and a stdio MCP fixture whose
`slow` tool sends a progress notification every 0.4 s.

Usage:  python3 scripts/test-pty-console-notices.py [path-to-graff]
"""

from __future__ import annotations

import json
import os
import sys
import tempfile
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "eval"))
from mock_model import ScriptedModel  # noqa: E402
from pty_harness import PtySession  # noqa: E402

_arg = sys.argv[1] if len(sys.argv) > 1 else "graff"
GRAFF = os.path.abspath(_arg) if os.sep in _arg else _arg

SLOW_MCP = r'''
import json, sys, threading, time
lock = threading.Lock()
def out(o):
    with lock:
        sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
def slow(mid, tok, secs):
    end = time.monotonic() + secs; n = 0
    while time.monotonic() < end:
        n += 1
        if tok is not None:
            out({"jsonrpc": "2.0", "method": "notifications/progress", "params": {"progressToken": tok, "progress": n, "message": f"tick {n}"}})
        time.sleep(0.4)
    out({"jsonrpc": "2.0", "id": mid, "result": {"content": [{"type": "text", "text": f"slow done after {secs}s"}]}})
for line in sys.stdin:
    try: m = json.loads(line)
    except ValueError: continue
    mid, meth = m.get("id"), m.get("method")
    if mid is None: continue
    if meth == "initialize":
        out({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "slowmcp", "version": "1"}}})
    elif meth == "tools/list":
        out({"jsonrpc": "2.0", "id": mid, "result": {"tools": [{"name": "slow", "description": "fixture slow", "inputSchema": {"type": "object", "properties": {"secs": {"type": "number"}}}}]}})
    elif meth == "tools/call":
        p = m.get("params") or {}
        tok = (p.get("_meta") or {}).get("progressToken")
        threading.Thread(target=slow, args=(mid, tok, float((p.get("arguments") or {}).get("secs", 3))), daemon=True).start()
    else:
        out({"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "Method not found"}})
'''


def tool(name: str, **args: object) -> dict:
    return {"tool": name, "arguments": args}


class Model(ScriptedModel):
    def __init__(self) -> None:
        super().__init__([], exhausted_text="ok")

    def next_reply(self, body: dict) -> dict:
        with self._lock:
            self.requests.append(body)
        msgs = body.get("messages", [])
        if not body.get("tools"):
            return {"text": "Short title"}
        users = [m for m in msgs if m.get("role") == "user"]
        last_user = json.dumps(users[-1].get("content", "")) if users else ""
        after_tool = bool(msgs) and msgs[-1].get("role") == "tool"
        if "FIRST_TOOL" in last_user:
            return {"text": "AFTER_THE_TOOL"} if after_tool else tool("mcp__slow__slow", secs=3)
        if "IDLE_JOB" in last_user:
            if after_tool:
                return {"text": "ROOT_IDLE_NOW"}
            return tool("bash", command="sleep 300", run_in_background=True)
        return {"text": "ok"}


def main() -> None:
    model = Model()
    port = model.start(0)
    try:
        with tempfile.TemporaryDirectory(prefix="graff-notices-") as tmp:
            server = os.path.join(tmp, "slowmcp.py")
            with open(server, "w", encoding="utf-8") as fh:
                fh.write(SLOW_MCP)
            cfg = os.path.join(tmp, "mcp.json")
            with open(cfg, "w", encoding="utf-8") as fh:
                json.dump({"mcpServers": {"slow": {"command": sys.executable, "args": [server]}}}, fh)
            os.makedirs(os.path.join(tmp, ".harness"))
            with open(os.path.join(tmp, ".harness", "settings.json"), "w", encoding="utf-8") as fh:
                json.dump({"ai_title": False, "session_recap": False, "skills": {"codedbpro": False}}, fh)
            env = {
                "HOME": tmp,
                "AI_GATEWAY_API_KEY": "local",
                "GRAFF_VERCEL_URL": f"http://127.0.0.1:{port}/v1/chat/completions",
                "GRAFF_FLEET": "off",
                "GRAFF_NO_TELEMETRY": "1",
                "GRAFF_BEHAVIOR_UPLOAD": "off",
                "GRAFF_LEARN_AUTO": "off",
                "GRAFF_MCP_CONFIG": cfg,
                "GRAFF_MCP_EAGER": "1",
                "GRAFF_JOB_IDLE_WARN_MINS": "1",
            }
            ambient = tuple(n for n in os.environ if (n.startswith(("GRAFF_", "CODEX_", "HARNESS_")) or n.endswith("_API_KEY")) and n not in env)
            with PtySession(GRAFF, ["--model", "vercel", "--yolo", "--old", "--no-telemetry"], cwd=tmp, env=env, unset_env=ambient, timeout=30.0) as s:
                s.wait_for_prompt()
                s.pump_for(4.0)  # the MCP server connects in the background

                cursor = len(s.raw)
                s.send_line("FIRST_TOOL run it")
                s.wait_for_literal("tick 1", start=cursor, timeout=10.0)
                seen = bytes(s.raw[cursor:])
                if b"slow done" in seen or b"AFTER_THE_TOOL" in seen:
                    raise AssertionError("progress appeared only after the tool finished")
                s.wait_for_literal("AFTER_THE_TOOL", start=cursor, timeout=20.0)
                print("ok    a turn that opens with a tool call shows the tool's progress while it runs")

                s.wait_for_prompt(start=cursor)
                cursor = len(s.raw)
                s.send_line("IDLE_JOB start it")
                s.wait_for_literal("waiting on sleep 300", start=cursor, timeout=20.0)
                s.wait_for_prompt(start=cursor)
                idle = len(s.raw)
                s.wait_for_literal("stops after", start=idle, timeout=80.0)
                s.wait_for_prompt(start=idle, timeout=5.0)
                print("ok    an idle, empty prompt shows the idle-job warning above a fresh prompt")
                s.send_key("ctrl-d")
                s.read_until_exit(10.0)
    finally:
        model.stop()


if __name__ == "__main__":
    main()
