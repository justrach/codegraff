#!/usr/bin/env python3
"""#402 end-to-end: an expired ChatGPT token is recovered mid-turn, and the
RETRIED request carries the new bearer.

Driven through a real graff process on a PTY, signed in to ChatGPT and started
with `--model codex` (the sign-in's alias, ADR 0400), against the loopback mock:

  1. ``$HOME/.graff/credentials/chatgpt-new.json`` holds an access token the
     backend rejects as expired; the session starts on it, and every request
     carries it as
     ``Authorization: Bearer …``.
  2. Request 1 gets the ChatGPT backend's 401 body verbatim. While serving it,
     the mock rewrites the sign-in record, standing in for the ``/login`` (or a
     second graff) that signs in again while this session is live.
  3. graff must adopt that credential without a restart and resend the turn
     (the REACTIVE half: a 401 re-reads the record and takes a token other than
     the one that failed).
  4. While serving that retry the mock rewrites the record once more, and the
     user sends a second message. That turn never 401s, so only the PROACTIVE
     per-request re-read can pick the new credential up; a re-read pointed at a
     different file than the sign-in writes would silently revert a ``/login``
     that just succeeded.

Asserted on the wire: the retry carries the NEW bearer, the turn after it
carries the NEXT one, and the session prints both replies. The record has no
refresh token, so nothing is ever renewed over the network. The sign-in sends
no account header, so the old route's account-header checks have no
equivalent here.
"""

from __future__ import annotations

import json
import os
import sys
import tempfile

from chatgpt_signin_fixture import signin_url, write_signin
from codex_ws_mock import CodexMock, RecordedRequest
from pty_harness import PtySession

_arg = sys.argv[1] if len(sys.argv) > 1 else "graff"
GRAFF = os.path.abspath(_arg) if os.sep in _arg else _arg

FINAL_REPLY = "AUTH_RECOVERY_OK"
SECOND_REPLY = "AUTH_PROACTIVE_OK"
EXPIRED_TOKEN = "tok-expired-402"
FRESH_TOKEN = "tok-fresh-402"
RELOGIN_TOKEN = "tok-relogin-402"
EXPIRED_BODY = json.dumps(
    {
        "error": {
            "message": "Provided authentication token is expired. Please re-authenticate.",
            "type": "unauthorized",
        }
    }
).encode("utf-8")


def write_auth(home: str, token: str) -> None:
    # No refresh token: adoption of what is on disk only, never a renewal.
    write_signin(home, access_token=token)


def unauthorized() -> bytes:
    return (
        b"HTTP/1.1 401 Unauthorized\r\n"
        b"Content-Type: application/json\r\n"
        b"Content-Length: " + str(len(EXPIRED_BODY)).encode("ascii") + b"\r\n"
        b"Connection: close\r\n\r\n" + EXPIRED_BODY
    )


def main() -> None:
    with tempfile.TemporaryDirectory(prefix="graff-codex-auth-") as tmp:
        write_auth(tmp, EXPIRED_TOKEN)

        def raw(request: RecordedRequest) -> bytes | None:
            if request.ordinal != 1:
                return None
            # The user re-authenticates while the turn is in flight. graff has to
            # notice without being restarted.
            write_auth(tmp, FRESH_TOKEN)
            return unauthorized()

        def events(request: RecordedRequest) -> list[dict]:
            if request.ordinal == 2:
                # The retry is in flight and will succeed. Re-authenticate AGAIN
                # behind graff's back: no later request 401s, so only the
                # proactive per-request re-read can notice this one.
                write_auth(tmp, RELOGIN_TOKEN)
            reply = FINAL_REPLY if request.ordinal <= 2 else SECOND_REPLY
            return [
                {
                    "type": "response.output_item.done",
                    "item": {
                        "type": "message",
                        "id": f"msg_auth_ok_{request.ordinal}",
                        "status": "completed",
                        "role": "assistant",
                        "content": [
                            {"type": "output_text", "text": reply, "annotations": []}
                        ],
                    },
                },
                {
                    "type": "response.completed",
                    "response": {
                        "id": f"resp_auth_ok_{request.ordinal}",
                        "usage": {
                            "input_tokens": 100,
                            "input_tokens_details": {"cached_tokens": 0},
                            "output_tokens": 10,
                            "total_tokens": 110,
                        },
                    },
                },
            ]

        mock = CodexMock(events_for_request=events, raw_for_request=raw)
        port = mock.start()
        try:
            harness_dir = os.path.join(tmp, ".harness")
            os.makedirs(harness_dir)
            with open(os.path.join(harness_dir, "settings.json"), "w", encoding="utf-8") as fh:
                json.dump({"ai_title": False, "skills": {"codedbpro": False}}, fh)

            env = {
                "HOME": tmp,
                # `--model codex` is the ChatGPT sign-in's alias (ADR 0400).
                "GRAFF_CHATGPT_URL": signin_url(port),
                "GRAFF_CODEX_WS": "off",
                "GRAFF_FLEET": "off",
                "GRAFF_NO_TELEMETRY": "1",
            }
            ambient = tuple(
                name
                for name in os.environ
                if (name.startswith("GRAFF_") or name.startswith("CODEX_") or name == "NO_COLOR")
                and name not in env
            )
            with PtySession(
                GRAFF,
                ["--model", "codex", "--no-telemetry"],
                cwd=tmp,
                env=env,
                unset_env=ambient,
                timeout=20.0,
            ) as session:
                session.wait_for_prompt()
                cursor = len(session.raw)
                session.send_line("say hello")
                session.wait_for_literal(FINAL_REPLY, start=cursor)
                session.wait_for_prompt(start=cursor)
                cursor = len(session.raw)
                session.send_line("say hello again")
                session.wait_for_literal(SECOND_REPLY, start=cursor)
                session.wait_for_prompt(start=cursor)
                session.send_key("ctrl-d")
                result = session.read_until_exit(5.0)
                if result.timed_out or result.exit_code != 0:
                    raise AssertionError(
                        f"session exit={result.exit_code} timed_out={result.timed_out}"
                    )

            requests = mock.recorded_requests()
            if len(requests) < 3:
                raise AssertionError(
                    f"expected a retry and a second turn, got: {[r.ordinal for r in requests]!r}"
                )
            first = requests[0].headers.get("authorization", "")
            if first != f"Bearer {EXPIRED_TOKEN}":
                raise AssertionError(f"first attempt did not use the stored token: {first!r}")
            retried = requests[1].headers.get("authorization", "")
            if retried != f"Bearer {FRESH_TOKEN}":
                raise AssertionError(
                    f"the retry did not carry the refreshed bearer: {retried!r}"
                )
            # The PROACTIVE half: nothing 401'd after the retry, so the only way
            # request 3 can carry the credential written during request 2 is the
            # per-request re-read — and only if it resolves the file the login
            # flows write.
            for request in requests[2:]:
                token = request.headers.get("authorization", "")
                if token != f"Bearer {RELOGIN_TOKEN}":
                    raise AssertionError(
                        f"request {request.ordinal} did not pick up the out-of-band login: {token!r}"
                    )
        finally:
            mock.stop()

    print("ok    an expired ChatGPT sign-in token is adopted mid-turn, and an out-of-band login mid-session")


if __name__ == "__main__":
    main()
