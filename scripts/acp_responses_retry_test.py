#!/usr/bin/env python3
"""Offline ACP regressions for Responses stall/rejection diagnostics (#2032)."""
from __future__ import annotations

import json
import os
from pathlib import Path
import queue
import subprocess
import sys
import tempfile
import threading
import time
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))
from chatgpt_signin_fixture import signin_env
from codex_ws_mock import CodexMock, RecordedRequest

TOOL_CALL = "call_responses_fixture"
REQUEST_ID = "fixture_request_id"
ERROR_BODY = b'{"detail":"Bad Request"}'


def tool_events(_request: RecordedRequest) -> list[dict[str, Any]]:
    return [
        {
            "type": "response.output_item.done",
            "item": {
                "type": "function_call",
                "id": "fc_responses_fixture",
                "call_id": TOOL_CALL,
                "name": "todo_read",
                "arguments": "{}",
                "status": "completed",
            },
        },
        {
            "type": "response.completed",
            "response": {
                "id": "resp_tool_fixture",
                "usage": {"input_tokens": 8, "output_tokens": 4, "total_tokens": 12},
            },
        },
    ]


def stalled_events(_request: RecordedRequest) -> list[dict[str, Any]]:
    return [{"type": "response.output_text.delta", "delta": "partial only"}]


def ws_rejection(_request: RecordedRequest) -> list[dict[str, Any]]:
    return [{"type": "error", "error": {"type": "invalid_request_error", "code": "invalid_request_error", "message": "Bad Request"}}]


def delay_request(request: RecordedRequest) -> float:
    return 1.5 if request.transport == "ws" and request.ordinal >= 2 else 0


def bad_request(request: RecordedRequest) -> bytes | None:
    if request.transport != "sse":
        return None
    return (
        b"HTTP/1.1 400 Bad Request\r\n"
        b"Content-Type: application/json\r\n"
        b"X-Request-Id: " + REQUEST_ID.encode("ascii") + b"\r\n"
        b"Content-Length: " + str(len(ERROR_BODY)).encode("ascii") + b"\r\n"
        b"Connection: close\r\n\r\n" + ERROR_BODY
    )


class Acp:
    def __init__(self, binary: str, home: Path, workspace: Path, port: int, *, ws: bool, v2: bool = False):
        env = os.environ.copy()
        for key in tuple(env):
            if key.startswith("GRAFF_") or key.startswith("CODEX_"):
                env.pop(key, None)
        env.update({
            "HOME": str(home),
            "GRAFF_NO_TELEMETRY": "1",
            "GRAFF_FLEET": "off",
            "GRAFF_SERVER_COMPACT": "0",
            "GRAFF_STREAM_STALL_SECS": "1",
            "GRAFF_CODEX_WS": "1" if ws else "off",
            "GRAFF_ACP_V2": "1" if v2 else "0",
        })
        env.update(signin_env(home, port, access_token="local-fixture"))
        settings = home / ".harness" / "settings.json"
        settings.parent.mkdir(parents=True, exist_ok=True)
        settings.write_text('{"ai_title":false,"session_recap":false}')
        self.proc = subprocess.Popen(
            [binary, "--model", "codex", "acp"], cwd=workspace, env=env,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, bufsize=1,
        )
        assert self.proc.stdout is not None and self.proc.stdin is not None
        self._queue: queue.Queue[str | None] = queue.Queue()
        self._reader = threading.Thread(target=self._pump_stdout, daemon=True)
        self._reader.start()
        self.lines: list[dict[str, Any]] = []
        self.next_id = 1
        try:
            self._send({"id": 1, "method": "initialize", "params": {
                "protocolVersion": 2 if v2 else 1,
                "clientCapabilities": {},
                "clientInfo": {"name": "synthetic-responses-test", "version": "1"},
            }})
            self._until_id(1)
            self._send({"id": 2, "method": "session/new", "params": {
                "cwd": str(workspace), "mcpServers": [],
            }})
            created = self._until_id(2)
            self.session_id = created["result"]["sessionId"]
        except BaseException:
            self.close()
            raise

    def _pump_stdout(self) -> None:
        assert self.proc.stdout is not None
        try:
            for line in self.proc.stdout:
                self._queue.put(line)
        finally:
            self._queue.put(None)

    def _send(self, msg: dict[str, Any]) -> None:
        assert self.proc.stdin is not None
        self.proc.stdin.write(json.dumps(msg) + "\n")
        self.proc.stdin.flush()

    def _read(self, timeout: float = 20) -> dict[str, Any]:
        try:
            line = self._queue.get(timeout=timeout)
        except queue.Empty:
            raise AssertionError("timed out waiting for ACP output")
        if not line:
            raise AssertionError(f"ACP exited early ({self.proc.poll()})")
        msg = json.loads(line)
        self.lines.append(msg)
        return msg

    def _until_id(self, wanted: int) -> dict[str, Any]:
        deadline = time.monotonic() + 25
        while time.monotonic() < deadline:
            msg = self._read(max(0.1, deadline - time.monotonic()))
            if msg.get("id") == wanted:
                return msg
        raise AssertionError(f"no ACP reply for request {wanted}")

    def prompt_error(self, text: str = "Run todo_read once, then reply.") -> dict[str, Any]:
        prompt_id = self.next_id + 2
        self.next_id = prompt_id
        self._send({"id": prompt_id, "method": "session/prompt", "params": {
            "sessionId": self.session_id,
            "prompt": [{"type": "text", "text": text}],
        }})
        return self._until_id(prompt_id)

    def close(self) -> None:
        if self.proc.stdin is not None and not self.proc.stdin.closed:
            try:
                self.proc.stdin.close()
            except OSError:
                pass
        try:
            self.proc.wait(timeout=8)
        except subprocess.TimeoutExpired:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=3)
        self._reader.join(timeout=3)
        for pipe in (self.proc.stdout, self.proc.stderr):
            if pipe is not None and not pipe.closed:
                try:
                    pipe.close()
                except OSError:
                    pass


def run_case(binary: str, *, mode: str) -> tuple[dict[str, Any], list[dict[str, Any]], list[dict[str, Any]]]:
    if mode == "stall":
        mock = CodexMock(events_for_request=lambda req: tool_events(req) if req.ordinal == 1 else stalled_events(req),
                         raw_for_request=bad_request, delay_for_request=delay_request)
        ws, v2 = True, False
    elif mode == "plain-http":
        mock = CodexMock(events_for_request=stalled_events, raw_for_request=bad_request)
        ws, v2 = False, False
    else:
        mock = CodexMock(events_for_request=ws_rejection)
        ws, v2 = True, False
    port = mock.start()
    try:
        with tempfile.TemporaryDirectory(prefix="graff-responses-") as tmp:
            root = Path(tmp)
            home, workspace = root / "home", root / "work"
            home.mkdir()
            workspace.mkdir()
            client = Acp(binary, home, workspace, port, ws=ws, v2=v2)
            try:
                response = client.prompt_error()
                lines = client.lines
            finally:
                client.close()
        return response, list(mock.requests), lines
    finally:
        mock.stop()


def detail_from(response: dict[str, Any]) -> dict[str, Any]:
    if "error" not in response:
        raise AssertionError(f"expected ACP prompt error, got {response!r}")
    detail = response.get("error", {}).get("data", {}).get("detail")
    if not isinstance(detail, dict):
        raise AssertionError(f"missing typed ACP error detail: {response!r}")
    return detail


def attempts_from(response: dict[str, Any]) -> list[dict[str, Any]]:
    attempts = response.get("error", {}).get("data", {}).get("attempts")
    if not isinstance(attempts, list):
        raise AssertionError(f"missing typed ACP error attempts: {response!r}")
    return attempts


def main() -> None:
    binary = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/graff")

    response, requests, _ = run_case(binary, mode="stall")
    detail = detail_from(response)
    outcomes = detail.get("attempt_outcomes")
    if outcomes != ["stream_stalled", "stream_stalled", "request_rejected"]:
        raise AssertionError(f"unexpected ordered retry history: {outcomes!r}")
    if attempts_from(response) != [{"outcome": o} for o in outcomes]:
        raise AssertionError(f"unexpected nanoharness attempts payload: {attempts_from(response)!r}")
    if detail.get("http_status") != 400 or detail.get("request_id") != REQUEST_ID:
        raise AssertionError(f"HTTP diagnostics missing from terminal retry: {detail!r}")
    if len(requests) != 4 or requests[-1].transport != "sse":
        raise AssertionError(f"expected tool + two stalled WS attempts + one SSE rejection: {requests!r}")
    for request in requests[1:]:
        outputs = [item for item in request.body.get("input", []) if item.get("type") == "function_call_output"]
        if len(outputs) != 1 or outputs[0].get("call_id") != TOOL_CALL:
            raise AssertionError("a reconnect lost or duplicated the successful tool result")
    plain, plain_requests, _ = run_case(binary, mode="plain-http")
    plain_detail = detail_from(plain)
    if plain_detail.get("attempt_outcomes") != ["request_rejected"] or plain_detail.get("http_status") != 400:
        raise AssertionError(f"ordinary HTTP 400 was misclassified: {plain_detail!r}")
    if attempts_from(plain) != [{"outcome": "request_rejected"}]:
        raise AssertionError(f"unexpected plain HTTP attempts payload: {attempts_from(plain)!r}")
    if len(plain_requests) != 1:
        raise AssertionError(f"ordinary HTTP 400 was replayed: {plain_requests!r}")

    ws, ws_requests, _ = run_case(binary, mode="ws")
    ws_detail = detail_from(ws)
    if ws_detail.get("attempt_outcomes") != ["request_rejected"]:
        raise AssertionError(f"typed WebSocket rejection was not preserved: {ws_detail!r}")
    if attempts_from(ws) != [{"outcome": "request_rejected"}]:
        raise AssertionError(f"unexpected WS attempts payload: {attempts_from(ws)!r}")
    if "http_status" in ws_detail and ws_detail["http_status"] is not None:
        raise AssertionError(f"WebSocket error invented an HTTP status: {ws_detail!r}")
    if len(ws_requests) != 1:
        raise AssertionError(f"WebSocket rejection was replayed: {ws_requests!r}")
    print("Responses ACP regressions passed: stalled retry, ordinary HTTP 400, WebSocket rejection")



if __name__ == "__main__":
    main()
