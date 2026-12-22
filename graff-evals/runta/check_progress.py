#!/usr/bin/env python3
"""Exercise the launcher and real CLI on loopback, including interrupted runs."""

import argparse
import json
import os
from pathlib import Path
import random
import secrets
import shlex
import shutil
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
WAIT_FOR_JOB = [
    dict(
        tool="shell",
        arguments=dict(
            run_in_background=True,
            # The exit notice must carry the actual output, not just the command.
            command="sleep 0.5; echo done >> answer.txt; printf 'OUTPUT:%s\\n' READY",
        ),
    ),
    dict(tool="yield_turn", arguments=dict(message="Waiting for the background job.")),
    dict(text="Verified the background result."),
]
AUTO_PROMOTED = [
    dict(
        tool="shell",
        arguments=dict(
            timeout=5000,
            command="sleep 6; echo done >> answer.txt; printf 'OUTPUT:%s\\n' READY",
        ),
    ),
    *WAIT_FOR_JOB[1:],
]
NEED_INPUT = [
    dict(tool="yield_turn", arguments=dict(message="Please attach the missing input."))
]
# Use a command outside the list of recognized servers. Only the listening
# socket distinguishes it from a finite job. The fixture bounds its lifetime.
LISTENER = [
    dict(
        tool="shell",
        arguments=dict(
            run_in_background=True,
            command=(
                "python3 -c 'import socket,time; s=socket.socket(); "
                's.bind(("127.0.0.1",0)); s.listen(); '
                'open("answer.txt","w").write("ready"); time.sleep(8)\''
            ),
        ),
    ),
    dict(tool="shell", arguments=dict(command="sleep 1; cat answer.txt")),
    dict(text="The service is ready."),
]


def check_work(script, steps, requests, answer, calls):
    if script is NEED_INPUT:
        assert not answer.exists()
        assert calls == ["yield_turn"]
    elif script is LISTENER:
        assert calls == ["shell", "shell"]
        assert answer.read_text() == "ready"
        assert steps[-1]["message"] == script[-1]["text"]
    elif script is WAIT_FOR_JOB or script is AUTO_PROMOTED:
        assert calls == ["shell", "yield_turn"]
        assert answer.read_text() == "done\n"  # append exactly once
        assert steps[-1]["message"] == script[-1]["text"]
        if script is AUTO_PROMOTED:
            assert "automatically moved to the background" in json.dumps(
                requests[1]["messages"]
            )
        assert (
            sum(
                m["role"] == "user"
                and " exited 0:" in m["content"]
                and "OUTPUT:READY" in m["content"]
                for m in requests[2]["messages"]
            )
            == 1
        )
    else:
        assert answer.read_text().strip() == "done"
        assert calls == (
            ["write_file", "read_file"] if script is SUCCESS else ["write_file"]
        )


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
                    len(self.requests) == (2 if code == 143 else 1)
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
                timeout=25 if script is AUTO_PROMOTED else 12,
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
        diagnostic = (logs / "diagnostics.json").read_text()
        report = json.loads(diagnostic)
        assert report["exit_code"] == code and report["reason"] == reason
        assert all(req["model"] == model_id for req in model.requests)
        assert report["tools_finished"] == len(calls)
        assert report["yield_calls"] == calls.count("yield_turn")
        assert report["calls_started"] == len(model.requests) == len(script)
        check_work(script, steps, model.requests, work / "answer.txt", calls)
        if code == 0 or reason == "unfinished_work":
            assert report["calls_failed"] == report["tool_errors"] == 0
            assert all(req["reasoning_effort"] == "max" for req in model.requests)
        if script is SUCCESS:
            assert any(
                m.get("reasoning_content") == LONG
                for m in model.requests[-1]["messages"]
            )
        elif reason == "model_loop":
            assert report["calls_failed"] == 3
            assert report["last_guard"] == "repetitive_reasoning"
        elif code == 143:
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
    trial(executable, NEED_INPUT, 2, "unfinished_work", "kimi-k3")
    trial(executable, WAIT_FOR_JOB, 0, "completed", "kimi-k3")
    trial(executable, AUTO_PROMOTED, 0, "completed", "kimi-k3")
    if sys.platform == "linux" and shutil.which("lsof", path=os.defpath):
        trial(executable, LISTENER, 0, "completed", "kimi-k3")
