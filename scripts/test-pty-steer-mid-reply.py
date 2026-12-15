#!/usr/bin/env python3
"""Real-PTY regression: a follow-up typed while the reply streams supersedes it.

Mock script (by request ordinal):
  1  "tell me a story" -> a long reply streamed slowly. Mid-stream the user
     types a follow-up and presses Enter. The stream must be cut there.
  2  the rebuilt request -> a short reply. It must carry the follow-up and
     none of the abandoned partial reply, which never entered history.

A slash command typed mid-reply is not a follow-up: it must not cut the
stream, the reply streams to its end in ONE request, and the command then
runs at the prompt (#1859 keeps it queued for the REPL). Before the fix every
rebuilt request was cut at its first line and resent without limit.

Transports reached: Responses over SSE (HTTP/1.1) and a WebSocket without
server-side steer. Not reached here: HTTP/2 (TLS only) and GPT-6 server-side
`response.steer`, which never consults the cut check.
"""

from __future__ import annotations

import contextlib
import json
import os
import sys
import tempfile
from collections.abc import Iterator

from chatgpt_signin_fixture import signin_env
from codex_ws_mock import USAGE, CodexMock, RecordedRequest, turn_events
from pty_harness import PtySession, PtyTimeout, terminal_text


_arg = sys.argv[1] if len(sys.argv) > 1 else "graff"
GRAFF = os.path.abspath(_arg) if os.sep in _arg else _arg

WORDS = [f"PARTIAL_STORY_{i:02d} " for i in range(60)]
FOLLOW_UP = "also mention the tests"


def story_events() -> list[dict]:
    events: list[dict] = [
        {"type": "response.output_text.delta", "item_id": "msg_story", "output_index": 0, "content_index": 0, "delta": w}
        for w in WORDS
    ]
    events.append({
        "type": "response.output_item.done",
        "item": {
            "type": "message",
            "id": "msg_story",
            "status": "completed",
            "role": "assistant",
            "content": [{"type": "output_text", "text": "".join(WORDS), "annotations": []}],
        },
    })
    events.append({"type": "response.completed", "response": {"id": "resp_story", "usage": dict(USAGE)}})
    return events


def events(request: RecordedRequest) -> list[dict]:
    if request.ordinal == 1:
        return story_events()
    done = turn_events(f"resp_steer_{request.ordinal}")
    done[0]["item"]["content"][0]["text"] = "STEERED_REPLY_DONE"
    return done


@contextlib.contextmanager
def graff_session(mock: CodexMock, env_extra: dict[str, str], model: str) -> Iterator[PtySession]:
    port = mock.start()
    try:
        with tempfile.TemporaryDirectory(prefix="graff-steer-") as tmp:
            harness_dir = os.path.join(tmp, ".harness")
            os.makedirs(harness_dir)
            with open(os.path.join(harness_dir, "settings.json"), "w", encoding="utf-8") as fh:
                # Title/recap calls would shift the scripted request ordinals.
                json.dump({"ai_title": False, "session_recap": False, "skills": {"codedbpro": False}}, fh)
            env = {
                "HOME": tmp,
                # `--model codex` is the ChatGPT sign-in's alias (ADR 0400).
                **signin_env(tmp, port, access_token="steer-mock"),
                "GRAFF_FLEET": "off",
                "GRAFF_NO_TELEMETRY": "1",
                **env_extra,
            }
            ambient = tuple(
                name
                for name in os.environ
                if (name.startswith("GRAFF_") or name.startswith("CODEX_") or name == "NO_COLOR")
                and name not in env
            )
            with PtySession(
                GRAFF,
                ["--model", model, "--no-telemetry", "--yolo"],
                cwd=tmp,
                env=env,
                unset_env=ambient,
                timeout=20.0,
            ) as session:
                yield session
    finally:
        mock.stop()


def model_turns(mock: CodexMock) -> list[RecordedRequest]:
    return [r for r in mock.recorded_requests() if r.body.get("generate") is not False]


def story_mock() -> CodexMock:
    return CodexMock(
        events_for_request=events,
        delay_for_request=lambda r: 0.12 if r.ordinal == 1 else 0.0,
    )


def exit_cleanly(label: str, session: PtySession) -> None:
    session.send_key("ctrl-d")
    result = session.read_until_exit(5.0)
    if result.timed_out or result.exit_code != 0:
        raise AssertionError(f"{label}: session did not exit cleanly: exit={result.exit_code} timed_out={result.timed_out}")


def run_case(label: str, env_extra: dict[str, str], model: str) -> None:
    mock = story_mock()
    with graff_session(mock, env_extra, model) as session:
        session.wait_for_prompt()
        cursor = len(session.raw)
        session.send_line("tell me a story")
        session.wait_for_literal("PARTIAL_STORY_03", start=cursor, timeout=15.0)
        session.send_line(FOLLOW_UP)
        session.wait_for_literal("restarting the reply", start=cursor, timeout=15.0)
        session.wait_for_literal("STEERED_REPLY_DONE", start=cursor, timeout=15.0)
        session.wait_for_prompt(start=cursor)
        restarts = terminal_text(bytes(session.raw[cursor:])).count("restarting the reply")
        exit_cleanly(label, session)

    if restarts != 1:
        raise AssertionError(f"{label}: expected the reply to restart once, saw {restarts} restarts")
    turns = model_turns(mock)
    if len(turns) != 2:
        raise AssertionError(f"{label}: expected exactly 2 model requests, got {len(turns)}")
    rebuilt = json.dumps(turns[1].body)
    if FOLLOW_UP not in rebuilt:
        raise AssertionError(f"{label}: the rebuilt request did not carry the follow-up: {rebuilt[-600:]!r}")
    if "PARTIAL_STORY_" in rebuilt:
        raise AssertionError(f"{label}: the abandoned partial reply leaked into the rebuilt request's history")
    print(f"ok    {label}: a follow-up typed mid-stream supersedes the reply and the request is rebuilt with it")


def run_slash_case(label: str, env_extra: dict[str, str], model: str) -> None:
    mock = story_mock()
    with graff_session(mock, env_extra, model) as session:
        session.wait_for_prompt()
        cursor = len(session.raw)
        session.send_line("tell me a story")
        session.wait_for_literal("PARTIAL_STORY_03", start=cursor, timeout=15.0)
        session.send_line("/help")
        try:
            # The whole reply, then the command's own output at the prompt.
            session.wait_for_literal("PARTIAL_STORY_59", start=cursor, timeout=20.0)
            reply_end = len(session.raw)
            session.wait_for_literal("/models [health]", start=reply_end, timeout=10.0)
        except PtyTimeout as exc:
            raise AssertionError(
                f"{label}: a slash command typed mid-reply did not wait for the reply "
                f"({len(model_turns(mock))} model requests so far): {exc}"
            ) from None
        session.wait_for_prompt(start=reply_end)
        transcript = terminal_text(bytes(session.raw[cursor:]))
        exit_cleanly(label, session)

    turns = model_turns(mock)
    if len(turns) != 1:
        raise AssertionError(f"{label}: a queued slash command cost {len(turns)} model requests, expected 1")
    if "restarting the reply" in transcript:
        raise AssertionError(f"{label}: a queued slash command cut the streaming reply")
    print(f"ok    {label}: a slash command typed mid-stream waits for the reply, then runs as a command")


def checkpoint_case() -> None:
    mock = CodexMock(events_for_request=lambda req: events_for_checkpoint(req))
    with graff_session(mock, {"GRAFF_CODEX_WS": "off"}, "codex") as session:
        session.wait_for_prompt()
        for command, expected in (("/checkpoint on", "Execution checkpoints on"),
                                  ("Inspect the fixture", "TERMINAL_CHECKPOINT_DONE"),
                                  ("/checkpoint", "1 results saved"),
                                  ("/checkpoint off", "Execution checkpoints off")):
            cursor = len(session.raw)
            session.send_line(command)
            session.wait_for_literal(expected, start=cursor, timeout=15.0)
            session.wait_for_prompt(start=cursor)
        exit_cleanly("checkpoint", session)
    assert len(model_turns(mock)) == 2, "checkpoint control sent an extra request"
    print("ok    terminal checkpoint: saved tool result, no replay on inspection")


def events_for_checkpoint(request: RecordedRequest) -> list[dict]:
    done = turn_events(f"resp_checkpoint_{request.ordinal}")
    if request.ordinal == 1:
        done[0]['item'] = {'type': 'function_call', 'id': 'fc_fixture', 'call_id': 'call_fixture',
                           'name': 'shell', 'arguments': json.dumps({'command': 'echo checkpoint-fixture'})}
    else:
        assert 'checkpoint-fixture' in json.dumps(request.body['input'])
        done[0]['item']['content'][0]['text'] = 'TERMINAL_CHECKPOINT_DONE'
    return done


def main() -> None:
    checkpoint_case()
    run_case("sse", {"GRAFF_CODEX_WS": "off"}, "codex")
    # A model without server-side response.steer: the WebSocket reply is cut too.
    run_case("websocket", {}, "codex/gpt-5.6-sol")
    run_slash_case("sse slash command", {"GRAFF_CODEX_WS": "off"}, "codex")
    run_slash_case("websocket slash command", {}, "codex/gpt-5.6-sol")


if __name__ == "__main__":
    main()
