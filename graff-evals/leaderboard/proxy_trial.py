"""Container side of smoke.py. Only the rendered manifest and a fake key reach Graff."""

from __future__ import annotations

import json
import os
import shlex
import subprocess
import sys
from pathlib import Path

LOGS = "/logs/agent"
BASE_URL = "http://127.0.0.1:8787/reasoning-content/v1"
TASK = "- Write 'done' to answer.txt.\n- Confirm the change."
WRITE = {"path": "answer.txt", "content": "done"}
ANSWER = "Wrote done to answer.txt."
FAKE_KEY = "dummy-hlb-no-value-7f302f"


def trial(plan: dict, model: str, effort: str, limits: dict) -> None:
    from mock_model import ScriptedModel

    class Proxy(ScriptedModel):
        def catalog(self) -> list[dict]:
            # A catalog refresh must not replace the benchmark model limits.
            return [{"id": model, "context_length": 32768}]

    logs = Path(LOGS)
    logs.mkdir(parents=True)
    Path.home().mkdir()
    Path(plan["task_file"]).write_text(TASK)
    env = {
        "PATH": os.environ["PATH"],
        "HOME": str(Path.home()),
        **plan["env"],
        plan["key_env"]: FAKE_KEY,
    }

    def shell(command: str) -> str:
        result = subprocess.run(
            ["bash", "-c", command],
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )
        if result.returncode:
            stderr = logs / "graff.stderr"
            message = result.stderr + (stderr.read_text() if stderr.is_file() else "")
            detail = message[-1500:].replace(FAKE_KEY, "[redacted]")
            raise AssertionError(f"Command exited {result.returncode}\n{detail}")
        return result.stdout

    if "files_script" in plan:
        shell(plan["files_script"])
    else:
        for path, file in plan["files"].items():
            target = Path(path)
            target.parent.mkdir(exist_ok=True, parents=True)
            target.write_text(json.dumps(file["content"]))
    config = json.loads(Path(env["GRAFF_ROUTER_CONFIG"]).read_text())
    assert config["base_url"] == BASE_URL
    assert config["default_model"] == model
    assert config["env_key"] == plan["key_env"]
    assert shell(plan["version_command"]).strip()

    exe = shlex.split(plan["version_command"])[0]
    route = json.loads(
        shell(
            f'cd "$HOME" && {exe} doctor --compat --model {shlex.quote("hlb/" + model)} --json'
        )
    )["routes"][0]
    assert route["context_tokens"] == limits["context_window"], route

    proxy = Proxy([{"tool": "write_file", "arguments": WRITE}, {"text": ANSWER}])
    proxy.start(8787)
    try:
        shell(plan["run"].replace("<task>", shlex.quote(TASK)))
        for command in plan["after_run"]:
            shell(command)
    finally:
        proxy.stop()

    assert len(proxy.requests) == 2, (
        f"Expected two model calls, got {len(proxy.requests)}"
    )
    for body, headers in zip(proxy.requests, proxy.request_headers, strict=True):
        assert headers.get("authorization") == f"Bearer {FAKE_KEY}", (
            "Missing proxy authentication"
        )
        assert body["model"] == model, body["model"]
        assert body["reasoning_effort"] == effort, body.get("reasoning_effort")
        assert body["max_tokens"] == limits["max_output_tokens"], body.get("max_tokens")
        assert not {"thinking", "reasoning"} & body.keys(), (
            "Unexpected reasoning controls"
        )
        assert FAKE_KEY not in json.dumps(body), "Key in model payload"
    assert any(
        tool["function"]["name"] == "write_file" for tool in proxy.requests[0]["tools"]
    ), "File tool missing from model request"
    assert any(
        message["role"] == "user" and TASK in message["content"]
        for message in proxy.requests[0]["messages"]
    ), "Incorrect task"
    assert any(
        message["role"] == "tool"
        and message.get("tool_call_id") == "call_1"
        and message["content"]
        for message in proxy.requests[1]["messages"]
    ), "No tool response"
    assert Path(WRITE["path"]).read_text().strip() == WRITE["content"]
    assert not Path(".graff").exists(), "Graff state remained in the graded task"
    assert ANSWER in (logs / "graff.stdout").read_text()
    for path in logs.rglob("*"):
        if path.is_file() and FAKE_KEY.encode() in path.read_bytes():
            raise AssertionError(f"Proxy credential leaked into {path.name}")
    sys.stdout.buffer.write((logs / "trajectory.json").read_bytes())


if __name__ == "__main__":
    trial(**json.load(sys.stdin))
