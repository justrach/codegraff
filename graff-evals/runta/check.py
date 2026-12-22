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
from concurrent.futures import ThreadPoolExecutor

import yaml

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
sys.path[:0] = [str(REPO / "scripts/eval"), str(HERE.parent / "leaderboard")]
from mock_model import ScriptedModel  # noqa: E402
from proxy_trial import ANSWER, FAKE_KEY, TASK, WRITE  # noqa: E402
from smoke import validate_atif  # noqa: E402


def minimal_path(root):
    # Expose only the shell utilities and interpreter needed by the contract.
    tools = root / "tools"
    tools.mkdir()
    for name in ("sh", "cat", "chmod", "mkdir", "mv", "rm", "tr", "dirname"):
        (tools / name).symlink_to(shutil.which(name))
    (tools / "python3").symlink_to(sys.executable)
    return tools


def install(
    binary, cfg, *, corrupt=False, bootstrap=None, still_missing=False, no_lsof=False
):
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp)
        tools = minimal_path(root)
        cert = root / "cert.pem"
        cert.write_text("mock CA bundle")
        # Curl and a CA bundle are already available, even on Python-less images.
        if bootstrap:
            (tools / "python3").rename(root / "pending-python3")
        elif not no_lsof:
            (tools / "lsof").symlink_to(shutil.which("sh"))
        manager = tools / (bootstrap or "apt-get")
        manager.write_text(
            """#!/bin/sh
set -eu
echo "$*" >> "$PACKAGES"
case "${0##*/} $* " in
    apt-get*" install "*|apk*" add "*) ;;
    *) exit 0 ;;
esac
for pkg do
    if [ "$pkg" = lsof ]; then exit 1; fi
    if [ "$pkg" = python3 ] && [ -n "$PENDING" ]; then
        mv "$PENDING" "${0%/*}/python3"
    fi
done
"""
        )
        manager.chmod(0o755)
        packages = root / "packages"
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
                PATH=str(tools),
                FIXTURE=str(fixture),
                RUNTA_ERROR_PATH=str(error),
                SSL_CERT_FILE=str(cert),
                PACKAGES=str(packages),
                PENDING="" if still_missing else str(root / "pending-python3"),
            ),
            capture_output=True,
            timeout=30,
        )
        exe = bundle / "bin/graff"
        if bootstrap:
            assert packages.exists(), f"Missing Python did not trigger {bootstrap}"
            assert "python3" in packages.read_text().split()
        elif not no_lsof:
            assert not packages.exists(), "Healthy image should skip package setup"
        if no_lsof or (bootstrap and not still_missing):
            assert "lsof" in packages.read_text().split()
            assert b"Optional lsof unavailable" in result.stderr
        if corrupt or still_missing:
            assert result.returncode and not exe.exists(), result.stderr[-600:]
            message = error.read_text()
            reason = "checksum" if corrupt else "python"
            assert message.startswith("HarnessInstallError:"), message
            assert reason in message.lower(), message
            print("PASS install fails safely on", reason, "error")
        else:
            assert not result.returncode and not error.exists(), result.stderr[-600:]
            assert os.access(exe, os.X_OK) and exe.read_bytes() == binary.read_bytes()
            assert os.access(tools / "python3", os.X_OK)
            print("PASS collector Python ready via", bootstrap or "existing Python")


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
    # Record the backoff without spending another half minute per failure.
    sleep = root / "tools/sleep"
    sleep.write_text('#!/bin/sh\necho "$1" >> "$HOME/backoff"\n')
    sleep.chmod(0o755)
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
        "network error: TlsRequestConstructionFailed": "TLS connection failed",
        "network error: TlsRequestConstructionCaWarmFailed": "TLS CA bundle load failed",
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
            assert not (root / "logs/graff.jsonl").exists()
            assert not (root / "home/backoff").exists()
    print("PASS transient failures preserve exit 75 and report only safe diagnostics")


def check_exit_reports(cfg):
    cases = [
        (2, "unfinished_work", "", "unfinished_work", None),
        (2, "output_length_exhausted", "", "output_length_exhausted", None),
        (2, "private-marker", "", "unknown", None),
        (143, "private-marker", "pkill", "sigterm", "pkill"),
        (143, "private-marker", "python3.12", "sigterm", "python3"),
        (143, "private-marker", "private-marker", "sigterm", "unknown"),
    ]
    for code, reason, sender, expected, label in cases:
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            exe, env, cmd = prepare_run(root, cfg, "kimi-k3", "max")
            env.update(
                RESULT=json.dumps(dict(type="result", reason=reason, exit_code=code)),
                EXIT=str(code),
                SENDER=sender,
            )
            exe.write_text(
                r"""#!/bin/sh
echo "graff: stream guard private-marker" >&2
echo "graff: stopped by SIGTERM from pid 12345 ($SENDER)" >&2
echo "$RUNTA_MODEL_API_KEY" >&2
echo '{"type":"model_call_started"}'
echo '{"type":"tool_call_finished","is_error":true,"name":"private-marker"}'
if [ "$EXIT" = 2 ]; then echo "$RESULT"; fi
printf '{"broken":"private-marker'
exit "$EXIT"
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
            assert result.returncode == code
            report = (root / "logs/diagnostics.json").read_text()
            error = (root / "error").read_text()
            assert f"Graff exit {code}" in error
            output = report + error + result.stderr + result.stdout
            for private in (FAKE_KEY, "private-marker", "12345"):
                assert private not in output
            data = json.loads(report)
            assert data["reason"] == expected and data["exit_code"] == code
            assert data["signal_sender"] == label and data["last_guard"] is None
            assert data["partial_log"] and data["result_seen"] == (code == 2)
            assert data["tool_errors"] == 1 and data["calls_started"] == 1
            assert not (root / "home/backoff").exists()
    print("PASS incomplete logs keep the exit code and export allowlisted fields only")


def check_backoff(root):
    delays = (root / "home/backoff").read_text().splitlines()
    assert len(delays) == 1 and 30 <= int(delays[0]) <= 40
    first = json.loads((root / "logs/first-trajectory.json").read_bytes())
    assert [step["source"] for step in first["steps"]] == ["user"]


def guard_against_replay(cfg):
    """Even a retryable status is insufficient if either record shows progress."""
    for case in (
        "state",
        "child",
        "tool",
        "malformed",
        "completed",
        "event",
        "rebuild",
    ):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            exe, env, cmd = prepare_run(root, cfg, "kimi-k3", "max")
            cwd = root / "work"
            trace = dict(
                trajectory_id="root",
                steps=[dict(source="user", message=TASK, step_id=1)],
            )
            events = [
                dict(type="run_started"),
                dict(type="model_call_started"),
                dict(
                    type="model_call_finished",
                    ok=case == "completed",
                    retried=case == "rebuild",
                ),
                dict(
                    type="result",
                    status="failed",
                    reason="transient_failure",
                    retryable=True,
                    exit_code=75,
                    turns=1,
                    model_calls=1,
                    usage=dict(api_calls=0, failed_attempts_without_usage=5),
                ),
            ]
            if case == "state":
                (cwd / ".graff").mkdir()
            elif case == "child":
                trace["subagent_trajectories"] = [dict(trajectory_id="worker")]
            elif case == "tool":
                trace["steps"].append(dict(source="agent", step_id=2, tool_calls=[{}]))
            elif case == "event":
                events.insert(2, dict(type="tool_call"))
            env["TRACE"] = "{" if case == "malformed" else json.dumps(trace)
            env["EVENTS"] = "\n".join(map(json.dumps, events))
            exe.write_text(
                """#!/bin/sh
printf '%s' "$TRACE" > "$GRAFF_ATIF_PATH"
printf '%s\n' "$EVENTS"
echo "turn failed (transient_failure): HTTP 503" >&2
exit 75
"""
            )
            exe.chmod(0o755)
            result = subprocess.run(
                cmd, cwd=cwd, env=env, capture_output=True, timeout=10
            )
            assert result.returncode == 75 and not (root / "home/backoff").exists(), (
                case
            )
            assert (cwd / ".graff").exists() == (case == "state")
    print("PASS incomplete or contradictory evidence prevents replay")


def trial(
    binary, cfg, model, effort, api="openai-chat-completions", reject=False, fault=None
):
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
        replies = [
            dict(
                stream_deltas=[
                    dict(reasoning_content=reasoning),
                    dict(tool_calls=[call]),
                ]
            ),
            dict(text=ANSWER),
        ]
        # Five failures exhaust the CLI's built-in HTTP retry policy.
        if fault == "before":
            replies[:0] = [
                dict(http_status=429, error="private-marker " + FAKE_KEY)
            ] * 5
        elif fault == "after":
            replies[1:1] = [dict(http_status=503)] * 5
        elif fault == "persistent":
            replies = [dict(http_status=503)] * 10
        elif fault == "auth":
            replies.insert(0, dict(http_status=401, raw_error_body=""))
        proxy = ScriptedModel(replies)
        port = proxy.start(0)
        # Direct DeepSeek serves Chat Completions at the origin, gateways under /v1.
        prefix = "" if model.startswith("deepseek-") and "/" not in model else "/v1/"
        env["RUNTA_MODEL_BASE_URL"] = f"http://127.0.0.1:{port}{prefix}"
        env["RUNTA_MODEL_API_FORMAT"] = api
        try:
            result = subprocess.run(
                cmd, cwd=cwd, env=env, capture_output=True, timeout=60
            )
        finally:
            proxy.stop()
        if reject:
            assert result.returncode and not proxy.requests
            assert (root / "error").read_text().startswith("HarnessSetupError:")
            return
        assert not (root / "logs/graff.jsonl").exists()
        assert not (root / "logs/graff.stderr").exists()
        if fault == "persistent":
            check_backoff(root)
            assert result.returncode == 75 and len(proxy.requests) == 10
            assert "retried once" in (root / "error").read_text()
            assert "Retry exit 75" in (root / "logs/recovery.txt").read_text()
            print("PASS persistent 503 responses retry once and still report exit 75")
            return
        if fault == "before":
            check_backoff(root)
            report = (root / "logs/recovery.txt").read_text()
            assert "429" in report and "Retry exit 0" in report
            assert FAKE_KEY not in report and "private-marker" not in report
            assert not (root / "error").exists()
            print("PASS exhausted 429 responses recover before the first tool")
        else:
            assert not (root / "home/backoff").exists()
            assert not (root / "logs/recovery.txt").exists()
        if fault == "auth":
            assert result.returncode == 77 and len(proxy.requests) == 1
            print("PASS authentication failure stops immediately")
            return
        if fault == "after":
            assert result.returncode == 75 and len(proxy.requests) == 6
            assert (cwd / "answer.txt").read_text().strip() == "done"
            assert "server error" in (root / "error").read_text()
            trace = json.loads((root / "logs/trajectory.json").read_bytes())
            assert trace["steps"][-1]["tool_calls"][0]["function_name"] == "write_file"
            print(
                "PASS exhausted 503 responses after a tool preserve work without replay"
            )
            return
        assert not result.returncode, result.stderr[-600:]
        assert (cwd / "answer.txt").read_text().strip() == "done"
        assert not (cwd / ".graff").exists()
        assert len(proxy.requests) == len(replies)
        for body, headers in zip(proxy.requests, proxy.request_headers, strict=True):
            assert headers["authorization"] == "Bearer " + FAKE_KEY
            assert body["model"] == model
            assert body["max_tokens"] == 131072
            assert body["reasoning_effort"] == effort
            assert "thinking" not in body
        assert any(
            m.get("reasoning_content") == reasoning
            for m in proxy.requests[-1]["messages"]
        )
        # Runta collects the declared source with Python inside the task image.
        source = root / "logs/trajectory.json"
        saved = root / "agent" / cfg["output_artifacts"][0]["path"]
        subprocess.run(
            [
                "python3",
                "-c",
                """import glob, json, shutil, sys, zipfile
from pathlib import Path
source, saved = map(Path, sys.argv[1:])
saved.parent.mkdir()
shutil.copyfile(source, saved)
""",
                source,
                saved,
            ],
            cwd=cwd,
            env={"PATH": env["PATH"]},
            check=True,
            timeout=10,
        )
        payload = saved.read_bytes()
        assert payload == source.read_bytes()
        assert FAKE_KEY.encode() not in payload + result.stderr + result.stdout
        assert reasoning.encode() not in payload
        validate_atif(payload, model)
        print(
            "PASS", model, effort, "131072 tokens, tool, reasoning replay, saved ATIF"
        )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=REPO / "zig-out/bin/graff")
    binary = parser.parse_args().binary.resolve(strict=True)
    cfg = yaml.safe_load((HERE / "contract.yaml").read_text())
    assert cfg["kwargs"]["reasoning_effort"]["default"] == "max"
    assert cfg["output_artifacts"][0]["path"] == "trajectory.json"
    assert cfg["output_artifacts"][1] == dict(
        path="recovery.txt", source="/tmp/codegraff-arena/recovery.txt", required=False
    )
    assert cfg["output_artifacts"][2] == dict(
        path="diagnostics.json",
        source="/tmp/codegraff-arena/diagnostics.json",
        required=False,
    )
    assert (
        sum((HERE / name).stat().st_size for name in ("contract.yaml", "run.sh"))
        <= 32000
    )
    subprocess.run(["sh", "-n", "-c", cfg["install_cmd"]], check=True)
    subprocess.run(["sh", "-n", HERE / "run.sh"], check=True)
    install(binary, cfg)
    install(binary, cfg, no_lsof=True)
    install(binary, cfg, corrupt=True)
    install(binary, cfg, bootstrap="apt-get")
    install(binary, cfg, bootstrap="apk")
    install(binary, cfg, bootstrap="apt-get", still_missing=True)
    diagnostics(cfg)
    check_exit_reports(cfg)
    guard_against_replay(cfg)
    # Exercise the real CLI backoff concurrently in isolated sandboxes.
    with ThreadPoolExecutor(max_workers=4) as pool:
        cases = [
            pool.submit(trial, binary, cfg, "kimi-k3", "max", fault=fault)
            for fault in ("auth", "before", "after", "persistent")
        ]
        for case in cases:
            case.result()
    for effort in cfg["kwargs"]["reasoning_effort"]["choices"]:
        trial(binary, cfg, "kimi-k3", effort)
    trial(binary, cfg, "moonshotai/Kimi-K3", "max")
    trial(binary, cfg, "zai-org/GLM-5.3-Flash", "max")
    for model in (
        "deepseek-flash",
        "deepseek-v4-flash",
        "deepseek-v4-pro",
        "deepseek-ai/DeepSeek-V4.1-Flash-1017",
        "deepseek-ai/DeepSeek-V4.1-Flash-1214",
    ):
        trial(binary, cfg, model, "max", "openai_chat_completions")
    trial(binary, cfg, "deepseek-unknown", "max", reject=True)
    trial(binary, cfg, "kimi-k3", "invalid", reject=True)
    trial(binary, cfg, "kimi-k3", "max", "anthropic-messages", reject=True)
    print("PASS invalid effort and incompatible transport rejected before model calls")


if __name__ == "__main__":
    main()
