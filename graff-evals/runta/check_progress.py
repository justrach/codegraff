#!/usr/bin/env python3
"""Exercise the launcher and real CLI on loopback, including interrupted runs."""

import argparse
import json
import os
from pathlib import Path
import random
import secrets
import shlex
import signal
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1] / "scripts/eval"))
from mock_model import ScriptedModel  # noqa: E402

MARKER = "/app/fixture-server.py"
TASK = f"login --help\nWrite and check answer.txt. Leave {MARKER} alone.\n"
WRITE = dict(tool="write_file", arguments=dict(path="answer.txt", content="done"))
READ = dict(
    index=0,
    id="call_2",
    type="function",
    function=dict(name="read_file", arguments=json.dumps(dict(path="answer.txt"))),
)
LONG = random.Random(5).randbytes(17000).hex()
REPEAT = "I will keep checking the result. " * 20
SUCCESS = [
    WRITE,
    dict(stream_deltas=[dict(reasoning_content=LONG), dict(tool_calls=[READ])]),
    dict(text="Verified answer.txt."),
]
LOOP = [WRITE] + [dict(stream_deltas=[dict(reasoning_content=REPEAT)])] * 3


def trial(binary, script, code, reason, model_id="deepseek-flash"):
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp).resolve()
        work, logs = root / "work", root / "logs"
        work.mkdir()
        (root / "bin").mkdir()
        (root / "prompt").write_text(TASK)
        launcher = (HERE / "run.sh").read_text()
        assert launcher.count("OUT=/tmp/codegraff-arena") == 1
        (root / "run.sh").write_text(
            launcher.replace(
                "OUT=/tmp/codegraff-arena", "OUT=" + shlex.quote(str(logs))
            )
        )
        # exec keeps the PID of this invocation. Never look up a process by name.
        shim = root / "bin/graff"
        shim.write_text(
            '#!/bin/sh\nprintf "%s\\n" "$$" "$@" > "$HOME/argv"\n'
            f'exec {shlex.quote(str(binary))} "$@"\n'
        )
        shim.chmod(0o700)
        key = secrets.token_hex(16)

        class Model(ScriptedModel):
            sent = False
            cmdline = b""

            def reply_for(self, body, headers):
                reply = super().reply_for(body, headers)
                if (
                    len(self.requests) == 2
                    and headers.get("authorization") == "Bearer " + key
                ):
                    pid = int((root / "argv").read_text().splitlines()[0])
                    if sys.platform == "linux":
                        self.cmdline = Path(f"/proc/{pid}/cmdline").read_bytes()
                    if code == 143 and pid > 1:
                        # The child is blocked waiting for this exact mock request.
                        os.kill(pid, signal.SIGTERM)
                        self.sent = True
                        raise SystemExit  # close this handler without writing to a dead client
                return reply

        model = Model(script)
        port = model.start(0)
        env = dict(
            HOME=str(root),
            PATH=os.pathsep.join((str(Path(sys.executable).parent), os.defpath)),
            RUNTA_MODEL_API_KEY=key,
            RUNTA_MODEL_API_FORMAT="openai_chat_completions",
            RUNTA_MODEL_BASE_URL=f"http://127.0.0.1:{port}/v1",
            RUNTA_ERROR_PATH=str(root / "error"),
        )
        try:
            result = subprocess.run(
                ["sh", root / "run.sh", root / "prompt", model_id, "max"],
                cwd=work,
                env=env,
                capture_output=True,
                text=True,
                timeout=12,
            )
        finally:
            model.stop()
        assert result.returncode == code, (reason, result.returncode)
        argv = (root / "argv").read_text()
        assert "--prompt-stdin" in argv and MARKER not in argv
        if sys.platform == "linux":
            assert model.cmdline and MARKER.encode() not in model.cmdline
        trajectory = (logs / "trajectory.json").read_text()
        steps = json.loads(trajectory)["steps"]
        assert steps[0]["message"] == TASK
        calls = [
            c["function_name"] for step in steps for c in step.get("tool_calls", [])
        ]
        assert calls == (["write_file", "read_file"] if code == 0 else ["write_file"])
        assert (work / "answer.txt").read_text().strip() == "done"
        diagnostic = (logs / "diagnostics.json").read_text()
        report = json.loads(diagnostic)
        assert report["exit_code"] == code and report["reason"] == reason
        assert all(req["model"] == model_id for req in model.requests)
        assert report["tools_finished"] == len(calls)
        assert report["calls_started"] == len(model.requests) == len(script)
        if code == 0:
            assert report["calls_failed"] == 0
            assert all(req["reasoning_effort"] == "max" for req in model.requests)
            assert any(
                m.get("reasoning_content") == LONG
                for m in model.requests[-1]["messages"]
            )
        elif code == 2:
            assert report["calls_failed"] == 3
            assert report["last_guard"] == "repetitive_reasoning"
        else:
            assert model.sent and report["signal_sender"]
            if sys.platform == "linux":
                sender = Path("/proc/self/comm").read_text().strip()
                if sender in ("python3", "python") or sender.startswith("python3."):
                    assert report["signal_sender"] == sender.split(".")[0], report
            assert not report["result_seen"]
        output = diagnostic + result.stdout + result.stderr
        if code:
            output += (root / "error").read_text()
        assert MARKER not in output
        for private in (key, LONG[:50], REPEAT[:50]):
            assert private not in output + trajectory
        for name in ("graff.jsonl", "graff.stderr"):
            assert not (logs / name).exists()
        print(f"PASS {model_id} {reason} (exit {code})")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True)
    executable = parser.parse_args().binary.resolve(strict=True)
    trial(executable, SUCCESS, 0, "completed")
    trial(executable, SUCCESS, 0, "completed", "kimi-k3")
    trial(executable, LOOP, 2, "model_loop")
    trial(executable, [WRITE, {}], 143, "sigterm")
