#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12,<3.14"
# dependencies = ["harbor==0.24.0", "pyyaml>=6"]
# ///
"""Exercise both Runta commands offline with a locally compiled CLI."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

import yaml

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
sys.path[:0] = [str(REPO / "scripts/eval"), str(HERE.parent / "leaderboard")]
from mock_model import ScriptedModel  # noqa: E402
from proxy_trial import ANSWER, FAKE_KEY, TASK, WRITE  # noqa: E402
from smoke import validate_atif  # noqa: E402


def minimal_path(root):
    # Only expose the small set of shell utilities available in a task image.
    tools = root / "tools"
    tools.mkdir()
    for name in ("sh", "cat", "chmod", "mkdir", "mv", "rm", "tr", "dirname"):
        (tools / name).symlink_to(shutil.which(name))
    return tools


def install(binary, cfg, corrupt=False):
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp)
        tools = minimal_path(root)
        checksum = "sha256sum" if shutil.which("sha256sum") else "shasum"
        (tools / checksum).symlink_to(shutil.which(checksum))
        # Exercise the Linux installer on any host without accessing the network.
        (tools / "uname").write_text(
            '#!/bin/sh\ncase "$1" in -s) echo Linux;; -m) echo x86_64;; *) exit 1;; esac\n'
        )
        (tools / "curl").write_text(
            """#!/bin/sh
set -eu
while [ "$1" != -o ]; do shift; done
case "$3" in https://github.com/justrach/codegraff/releases/download/*) ;; *) exit 1;; esac
cat "$FIXTURE" > "$2"
"""
        )
        for name in ("uname", "curl"):
            (tools / name).chmod(0o755)
        digest = hashlib.sha256(binary.read_bytes()).hexdigest()
        version = subprocess.check_output([binary, "--version"], text=True).strip()
        launcher = (HERE / "run.sh").read_text()
        launcher, count = re.subn(
            r"(?m)^SHA256=[a-f0-9]{64}$", f"SHA256={digest}", launcher
        )
        assert count == 1
        launcher, count = re.subn(
            r"(?m)^VERSION=.+$", f"VERSION={version.removeprefix('graff ')}", launcher
        )
        assert count == 1
        bundle = root / "bundle/codegraff"
        bundle.mkdir(parents=True)
        (bundle / "run.sh").write_text(launcher)
        error = root / "error"
        fixture = binary
        if corrupt:
            fixture = root / "bad"
            fixture.write_bytes(b"corrupt download")
        result = subprocess.run(
            ["sh", "-c", cfg["install_cmd"]],
            cwd=bundle,
            env=dict(
                PATH=str(tools), FIXTURE=str(fixture), RUNTA_ERROR_PATH=str(error)
            ),
            capture_output=True,
            timeout=30,
        )
        exe = bundle / "bin/graff"
        if corrupt:
            assert result.returncode and not exe.exists(), result.stderr[-600:]
            message = error.read_text()
            assert (
                message.startswith("HarnessInstallError:")
                and "checksum" in message.lower()
            ), message
            print("PASS corrupted download rejected with an install error")
        else:
            assert not result.returncode and not error.exists(), result.stderr[-600:]
            assert os.access(exe, os.X_OK) and exe.read_bytes() == binary.read_bytes()
            print("PASS install without Python, Git or Zig")


def prepare_run(root, cfg, model, effort):
    bundle = root / "bundle/codegraff"
    exe = bundle / "bin/graff"
    exe.parent.mkdir(parents=True)
    target = Path(cfg["output_artifacts"][0]["source"])
    assert target.name == "trajectory.json"
    # Only the absolute artifact location and bundle root differ from Runta.
    (bundle / "run.sh").write_text(
        (HERE / "run.sh").read_text().replace(str(target.parent), str(root / "logs"))
    )
    task = root / "test task.md"
    task.write_text(TASK)
    (root / "work").mkdir()
    (root / "home").mkdir()
    env = dict(
        PATH=str(minimal_path(root)),
        HOME=str(root / "home"),
        RUNTA_MODEL_API_KEY=FAKE_KEY,
        RUNTA_MODEL_BASE_URL="http://127.0.0.1:1/v1/",
        RUNTA_MODEL_API_FORMAT="openai-chat-completions",
        RUNTA_ERROR_PATH=str(root / "error"),
    )
    cmd = (
        cfg["run_cmd"]
        .replace("/bundle/codegraff", str(bundle))
        .format(problem_statement_path=task, model=model, reasoning_effort=effort)
    )
    return exe, env, ["sh", "-c", cmd]


def diagnostics(cfg):
    cases = {
        "status=429": "rate limited",
        "server error (5xx)": "server error",
        "network error: UnknownHostName": "DNS",
        "StreamDropped": "stream dropped",
        "HungRequest": "timeout",
        "EmptyCompletion": "empty reply",
        "unexpected": "transient failure",
    }
    for detail, label in cases.items():
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            exe, env, cmd = prepare_run(root, cfg, "kimi-k3", "max")
            env["DETAIL"] = detail
            exe.write_text(
                """#!/bin/sh
if [ "$DETAIL" = StreamDropped ]; then
    echo 'note: 2 tool call(s) completed before the failure; their work was not rolled back' >&2
fi
echo "turn failed (transient_failure): $DETAIL private-marker $RUNTA_MODEL_API_KEY" >&2
echo 'unrelated: turn failed (transient_failure): status=429' >&2
exit 75
"""
            )
            exe.chmod(0o755)
            result = subprocess.run(
                cmd,
                cwd=root / "work",
                env=env,
                capture_output=True,
                text=True,
                timeout=10,
            )
            assert result.returncode == 75, result.stderr
            message = (root / "error").read_text()
            assert message.startswith("HarnessExecutionError:") and label in message, (
                message
            )
            assert ("tools already ran" in message) == (detail == "StreamDropped"), (
                message
            )
            assert ("rate limited" in message) == (detail == "status=429"), message
            output = message + result.stdout + result.stderr
            assert FAKE_KEY not in output and "private-marker" not in output
            assert not (root / "logs/graff.stderr").exists()
    print("PASS transient failures preserve exit 75 and report only safe diagnostics")


def trial(binary, cfg, model, effort, api="openai-chat-completions", reject=False):
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp)
        exe, env, cmd = prepare_run(root, cfg, model, effort)
        exe.symlink_to(binary)
        cwd = root / "work"
        reasoning = "private synthetic reasoning"
        call = dict(
            index=0,
            id="call_1",
            type="function",
            function=dict(name="write_file", arguments=json.dumps(WRITE)),
        )
        proxy = ScriptedModel(
            [
                dict(
                    stream_deltas=[
                        dict(reasoning_content=reasoning),
                        dict(tool_calls=[call]),
                    ]
                ),
                dict(text=ANSWER),
            ]
        )
        port = proxy.start(0)
        env["RUNTA_MODEL_BASE_URL"] = f"http://127.0.0.1:{port}/v1/"
        env["RUNTA_MODEL_API_FORMAT"] = api
        try:
            result = subprocess.run(
                cmd, cwd=cwd, env=env, capture_output=True, timeout=45
            )
        finally:
            proxy.stop()
        if reject:
            assert result.returncode and not proxy.requests
            assert (root / "error").read_text().startswith("HarnessSetupError:")
            return
        assert not result.returncode, result.stderr[-600:]
        assert (cwd / "answer.txt").read_text().strip() == "done"
        assert not (cwd / ".graff").exists()
        assert len(proxy.requests) == 2
        for body, headers in zip(proxy.requests, proxy.request_headers, strict=True):
            assert headers["authorization"] == "Bearer " + FAKE_KEY
            assert body["model"] == model
            assert body["max_tokens"] == 131072
            assert body["reasoning_effort"] == effort
            assert "thinking" not in body
        assert any(
            m.get("reasoning_content") == reasoning
            for m in proxy.requests[1]["messages"]
        )
        payload = (root / "logs/trajectory.json").read_bytes()
        assert FAKE_KEY.encode() not in payload + result.stderr + result.stdout
        assert reasoning.encode() not in payload
        validate_atif(payload, model)
        print("PASS", model, effort, "131072 tokens, tool call, reasoning replay, ATIF")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=REPO / "zig-out/bin/graff")
    binary = parser.parse_args().binary.resolve(strict=True)
    cfg = yaml.safe_load((HERE / "contract.yaml").read_text())
    assert cfg["kwargs"]["reasoning_effort"]["default"] == "max"
    assert cfg["output_artifacts"][0]["path"] == "trajectory.json"
    assert (
        sum((HERE / name).stat().st_size for name in ("contract.yaml", "run.sh"))
        <= 32000
    )
    subprocess.run(["sh", "-n", "-c", cfg["install_cmd"]], check=True)
    subprocess.run(["sh", "-n", HERE / "run.sh"], check=True)
    install(binary, cfg)
    install(binary, cfg, corrupt=True)
    diagnostics(cfg)
    for effort in cfg["kwargs"]["reasoning_effort"]["choices"]:
        trial(binary, cfg, "kimi-k3", effort)
    trial(binary, cfg, "moonshotai/Kimi-K3", "max")
    trial(binary, cfg, "zai-org/GLM-5.3-Flash", "max")
    trial(binary, cfg, "kimi-k3", "invalid", reject=True)
    trial(binary, cfg, "kimi-k3", "max", "anthropic-messages", reject=True)
    print("PASS invalid effort and incompatible transport rejected before model calls")


if __name__ == "__main__":
    main()
