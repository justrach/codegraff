#!/usr/bin/env python3
"""Offline real-engine regression (ADR 0371): retiring orchestrator phase
directives never rewrites history a wire already sent.

The orchestrator used to remove or rewrite its Phase 1 directive when a turn
ended. That edit counted as a compaction (a #1686 hold, a claude-agent
restart) and changed bytes every wire had already sent, so the next turn
could not ride the Responses chain or any prompt cache.

Two orchestrated turns run against the mock codex backend, each answered
directly in Phase 1:

- over HTTP, turn 2's input must start with turn 1's input byte for byte,
  and must retire the directive with an appended marker;
- over WebSocket, turn 2 must go out as a delta on turn 1's response.

Usage: python3 scripts/test-orchestrator-retire-delta.py [graff-binary]
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).parent))
from codex_ws_mock import CodexMock  # noqa: E402

REPLY = "answered-in-phase-one"
DIRECTIVE = "[orchestrator mode"
RETIRED = "[orchestrator history — retired]"
FIRST = "Refactor the parser to split tokenizing from parsing."
SECOND = "Now rename the tokenizer module and update every import of it."


def events(ordinal: int) -> list[dict]:
    return [
        {"type": "response.output_item.done", "item": {
            "type": "message", "id": f"msg_mock_{ordinal}", "status": "completed", "role": "assistant",
            "content": [{"type": "output_text", "text": REPLY, "annotations": []}],
        }},
        {"type": "response.completed", "response": {
            "id": f"resp_mock_{ordinal}",
            "usage": {"input_tokens": 1200, "input_tokens_details": {"cached_tokens": 0},
                      "output_tokens": 30, "total_tokens": 1230},
        }},
    ]


def seed(root: Path) -> Path:
    auth = root / "codex-home"
    auth.mkdir()
    (auth / "auth.json").write_text(json.dumps({"tokens": {
        "access_token": "local-regression-token", "account_id": "local-fixture",
    }}))
    (root / ".harness").mkdir()
    (root / ".harness" / "settings.json").write_text(json.dumps({"ai_title": False, "session_recap": False}))
    (root / "mcp.json").write_text('{"mcpServers":{}}')
    return auth


def run(binary: str, ws_mode: str) -> tuple[subprocess.CompletedProcess, list]:
    with tempfile.TemporaryDirectory(prefix="graff-orch-retire-") as tmp:
        root = Path(tmp)
        auth = seed(root)
        mock = CodexMock(events_for_request=lambda r: events(r.ordinal))
        port = mock.start()
        env = {k: v for k, v in os.environ.items()
               if not k.endswith("_API_KEY") and not k.startswith(("GRAFF_", "CODEX_"))}
        env.update(HOME=tmp, CODEX_HOME=str(auth), CODEGRAFF_API_KEY="local-fixture",
                   GRAFF_CODEX_URL=f"http://127.0.0.1:{port}/backend-api/codex/responses",
                   GRAFF_CODEX_WS=ws_mode, GRAFF_NO_TELEMETRY="1", GRAFF_FLEET="off",
                   GRAFF_MCP_CONFIG=str(root / "mcp.json"), GRAFF_NO_CODEDB_GUARD="1")
        controls = "".join(json.dumps(m) + "\n" for m in (
            {"type": "user", "text": FIRST},
            {"type": "user", "text": SECOND},
        ))
        try:
            result = subprocess.run(
                [binary, "--model", "codex/gpt-6-astra", "--orchestrator=on", "--json", "--no-telemetry"],
                input=controls, cwd=tmp, env=env, capture_output=True, text=True, timeout=90)
        finally:
            mock.stop()
        return result, mock.recorded_requests()


def text_of(items: list) -> str:
    return json.dumps(items, ensure_ascii=False)


if __name__ == "__main__":
    binary = str(Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/graff").resolve())
    for ws_mode in ("off", "on"):
        result, reqs = run(binary, ws_mode)
        assert result.returncode == 0, result.stderr[-2000:] + result.stdout[-2000:]
        # Turn 2's first request, and the last request of turn 1 before it.
        k = next((i for i, r in enumerate(reqs) if SECOND in text_of(r.body.get("input", []))), None)
        assert k, f"ws={ws_mode}: turn 2 never reached the server ({len(reqs)} requests): {result.stderr[-2000:]}"
        first, second = reqs[k - 1].body, reqs[k].body
        assert DIRECTIVE in text_of(first["input"]), f"ws={ws_mode}: turn 1 was not orchestrated"
        if ws_mode == "off":
            n = len(first["input"])
            assert second["input"][:n] == first["input"], (
                f"ws={ws_mode}: turn 2 rewrote history turn 1 already sent")
            assert RETIRED in text_of(second["input"][n:]), f"ws={ws_mode}: the directive was not retired"
        else:
            assert second.get("previous_response_id") == f"resp_mock_{reqs[k - 1].ordinal}", (
                f"ws={ws_mode}: turn 2 was a full re-send, not a delta: "
                f"previous_response_id={second.get('previous_response_id')}")
            delta = text_of(second["input"])
            assert RETIRED in delta and FIRST not in delta, f"ws={ws_mode}: unexpected delta {delta[:400]}"
    print("PASS ADR 0371: orchestrator retirement appends; turn 2 keeps the sent prefix (HTTP) and the delta chain (WebSocket)",
          flush=True)
