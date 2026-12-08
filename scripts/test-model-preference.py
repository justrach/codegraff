#!/usr/bin/env python3
"""Real-PTY regression for persisted model preference and startup fallback."""

from __future__ import annotations

import json
import os
import sys
import tempfile
import time
from pathlib import Path

from chatgpt_signin_fixture import signin_env
from codex_ws_mock import CodexMock
from pty_harness import PtySession


_arg = sys.argv[1] if len(sys.argv) > 1 else "graff"
GRAFF = os.path.abspath(_arg) if os.sep in _arg else _arg
PROVIDER_KEYS = (
    "ANTHROPIC_API_KEY",
    "DEEPSEEK_API_KEY",
    "OPENAI_API_KEY",
    "MINIMAX_API_KEY",
    "XIAOMI_API_KEY",
    "KIMI_API_KEY",
    "MOONSHOT_API_KEY",
    "XAI_API_KEY",
    "ZAI_API_KEY",
    "FUGU_API_KEY",
    "FIREWORKS_API_KEY",
    "MLX_API_KEY",
    "LMSTUDIO_API_KEY",
    "CODEX_DISABLED",
    "CHATGPT_NEW_DISABLED",
)
# The ChatGPT sign-in's default model; `codex` is that sign-in's alias (ADR 0400).
MODEL = "gpt-6.1-sol"
# What the sign-in's model list is checked against (router_catalog cache "source").
MODELS_URL = "https://api.openai.com/v1/models?client_version=0.170.0"


def launch(cwd: str, env: dict[str, str]) -> PtySession:
    return PtySession(
        GRAFF,
        ["--no-telemetry"],
        cwd=cwd,
        env=env,
        unset_env=PROVIDER_KEYS + ("CODEX_HOME", "NO_COLOR"),
        timeout=15.0,
        # Wide enough that the width-budgeted prompt (#209) never drops cwd,
        # even under a long platform tempdir (e.g. macOS's /var/folders/...).
        cols=240,
    )


def clean_exit(session: PtySession) -> None:
    session.send_key("ctrl-d")
    result = session.read_until_exit(5.0)
    if result.timed_out or result.exit_code != 0:
        raise AssertionError(
            f"REPL did not exit cleanly: exit={result.exit_code} timed_out={result.timed_out}"
        )


def main() -> None:
    # Model discovery for the sign-in goes to this loopback origin, never the
    # live API; the mock has no model list, so the baked rows apply.
    mock = CodexMock()
    port = mock.start()
    try:
        run(mock, port)
    finally:
        mock.stop()
    print("ok    persisted preference, provider/model fallback, and preference recovery")


def run(mock: CodexMock, port: int) -> None:
    with tempfile.TemporaryDirectory(prefix="graff-model-pref-") as tmp:
        base = Path(tmp)
        home = base / "home"
        cwd = base / "repo"
        home.mkdir()
        cwd.mkdir()
        env = {
            "HOME": str(home),
            "PATH": "/usr/bin:/bin",
            "CODEGRAFF_API_KEY": "local-pty-test",
            "GRAFF_FLEET": "off",
            "GRAFF_NO_TELEMETRY": "1",
            **signin_env(home, port),
        }
        record = home / ".graff" / "credentials" / "chatgpt-new.json"
        signed_in = record.read_bytes()
        status = f"{MODEL} · Medium"

        # An explicit reselection through the alias persists the canonical
        # route, without claiming a switch.
        with launch(str(cwd), env) as session:
            session.wait_for_literal(status)
            session.wait_for_prompt()
            cursor = len(session.raw)
            session.send_line("/model codex")
            session.wait_for_literal(f"already using {MODEL} via chatgpt-new", start=cursor)
            session.wait_for_literal(status, start=cursor)
            session.wait_for_prompt(start=cursor)
            clean_exit(session)
        preference = home / ".simple-harness-model"
        saved = f"chatgpt-new\n{MODEL}\n"
        assert preference.read_text(encoding="utf-8") == saved

        # A missing sign-in selects a fallback but does not send anything
        # across providers until the workspace explicitly allowlists it.
        record.unlink()
        with launch(str(cwd), env) as session:
            session.wait_for_literal("Cross-provider use is blocked")
            session.wait_for(r"(?m)^mimo-v2\.6-pro · Off · Fallback {2,}~/repo(?: · [^\r\n]*)?$")
            session.wait_for_prompt()
            cursor = len(session.raw)
            session.send_line("must not reach a provider")
            session.wait_for_literal("requires explicit consent", start=cursor)
            cursor = len(session.raw)
            session.send_line("/fallback allow codegraff")
            session.wait_for_literal("cross-provider fallback allowed: codegraff", start=cursor)
            clean_exit(session)
        assert preference.read_text(encoding="utf-8") == saved

        # With explicit consent persisted, the same fallback is ready for use.
        with launch(str(cwd), env) as session:
            session.wait_for_literal("saved preference kept")
            session.wait_for(r"(?m)^mimo-v2\.6-pro · Off · Fallback {2,}~/repo(?: · [^\r\n]*)?$")
            session.wait_for_prompt()
            clean_exit(session)

        # Once the sign-in returns, the preferred model is selected again.
        record.write_bytes(signed_in)
        with launch(str(cwd), env) as session:
            session.wait_for_literal(status)
            session.wait_for_prompt()
            clean_exit(session)

        # A temporary omission from the sign-in's model list keeps the exact
        # saved selection while the credential remains available.
        cache = home / ".codegraff" / "chatgpt-new-models.json"
        cache.parent.mkdir(exist_ok=True)
        cache.write_text(
            json.dumps(
                {
                    "source": MODELS_URL,
                    "fetched_at_ms": int(time.time() * 1000),
                    "models": [{"name": "gpt-6.1-luna", "context": 500000}],
                }
            ),
            encoding="utf-8",
        )
        with launch(str(cwd), env) as session:
            session.wait_for_literal(status)
            session.wait_for_prompt()
            clean_exit(session)
        assert preference.read_text(encoding="utf-8") == saved
        assert not mock.recorded_requests(), "a startup or the blocked prompt reached the model"


if __name__ == "__main__":
    main()
