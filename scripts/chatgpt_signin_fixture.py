"""Synthetic ChatGPT sign-in for offline integration scripts (ADR 0400).

`codex` is an alias for `chatgpt-new`, so a script that drives either name
needs a `chatgpt-new` sign-in record under an isolated HOME and a local
Responses endpoint. The record holds synthetic values only, carries the plan
scope, and has no refresh token, so graff never tries to renew it.
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import time

PLAN_SCOPE = "chatgpt.tokens.use.direct"


def write_signin(home: str | os.PathLike, access_token: str = "local-fixture") -> Path:
    """Write <home>/.graff/credentials/chatgpt-new.json; returns its path."""
    creds = Path(home) / ".graff" / "credentials"
    creds.mkdir(parents=True, exist_ok=True, mode=0o700)
    record = creds / "chatgpt-new.json"
    record.write_text(json.dumps({
        "email": "fixture@example.test",
        "access_token": access_token,
        "refresh_token": "",
        "token_type": "Bearer",
        "expires_at": int(time.time()) + 86_400,
        "scopes": ["openid", PLAN_SCOPE],
    }))
    record.chmod(0o600)
    return record


def signin_url(port: int, path: str = "/backend-api/codex/responses") -> str:
    """The GRAFF_CHATGPT_URL value for a loopback Responses mock on `port`."""
    return f"http://127.0.0.1:{port}{path}"


def signin_env(home: str | os.PathLike, port: int, access_token: str = "local-fixture") -> dict[str, str]:
    """Write the record and return the env entries that point graff at the mock."""
    write_signin(home, access_token)
    return {"GRAFF_CHATGPT_URL": signin_url(port)}


def assert_signin(request, access_token: str = "local-fixture") -> None:
    """The mock request carried the sign-in's token, so it rode chatgpt-new."""
    auth = request.headers.get("authorization")
    assert auth == f"Bearer {access_token}", f"request did not carry the ChatGPT sign-in token: {auth!r}"
