"""Run two pinned upstream DeepSWE tasks with live coding agents."""

import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import json
import os
from pathlib import Path
import re
import subprocess as sp
import time

from relay import BASE, EFFORT, FIRE, Link, MODEL, LOGIN, rates

ROOT = Path(__file__).resolve().parents[2]
CACHE = Path(os.environ.get("SWE_HOME", ROOT / ".zig-cache/deepswe")).resolve()
TASKS = CACHE / "suite/tasks"
OUT = CACHE / "results"
CLIENTS = ["graff", "pi", "opencode", "graff-off", "firecode", "graff-directed"]
TASK_NAMES = [
    "fastapi-deprecation-response-headers",
    "httpx-multipart-response-parsing",
]


def docker(*cmd, timeout=120, **kw):
    return sp.run(
        ["docker", *map(str, cmd)],
        capture_output=True,
        check=True,
        timeout=timeout,
        **kw,
    ).stdout


def info(task, key):
    return re.search(
        "^" + key + r' = "([^"]+)"', (TASKS / task / "task.toml").read_text(), re.M
    )[1]


@contextmanager
def isolated(task, agent):
    opts = ["-v", str(CACHE / "cli") + ":/opt/cli:ro"] if agent else []
    if agent == "firecode":
        opts.extend(["-v", str(CACHE / "firecode") + ":/opt/firecode:ro"])
    if agent == "opencode" and os.getenv("SWE_ARM_OC") == "1":
        # Bun can crash under amd64 emulation on Apple Silicon. Keep the task
        # image unmodified and give just the CLI its ARM64 musl loader.
        for lib in ["ld-musl-aarch64.so.1", "libgcc_s.so.1", "libstdc++.so.6"]:
            opts.extend(["-v", str(CACHE / "native" / lib) + ":/lib/" + lib + ":ro"])
        opts.extend(["-v", str(CACHE / "native/package") + ":/opt/oc:ro"])
    container = (
        docker(
            "run",
            "--rm",
            "-d",
            "--network",
            "none",
            "--hostname",
            "bench.local",
            "--cpus",
            "2",
            "--memory",
            "4g",
            "--pids-limit",
            "512",
            "--platform",
            "linux/amd64",
            "--entrypoint",
            "sleep",
            *opts,
            info(task, "docker_image"),
            "3600",
        )
        .decode()
        .strip()
    )
    try:
        if docker(
            "exec", container, "git", "rev-parse", "HEAD"
        ).decode().strip() != info(task, "base_commit_hash"):
            raise ValueError("Unexpected image checkout")
        yield container
    finally:
        docker("rm", "-f", container)


def setup(c, client, prompt):
    def config(path, d):
        docker(
            "exec",
            "-i",
            c,
            "sh",
            "-c",
            f"umask 077; mkdir -p $(dirname {path}); cat > {path}",
            input=json.dumps(d).encode(),
        )

    docker(
        "exec",
        c,
        "sh",
        "-ec",
        "git branch main HEAD; echo /.graff/ >> .git/info/exclude",
    )
    path = docker("exec", c, "printenv", "PATH").decode().strip()
    env = dict(
        PATH="/opt/cli/bin:" + path,
        GRAFF_NO_BROWSER="1",
        GRAFF_FLEET="off",
        GRAFF_NO_TELEMETRY="1",
        GRAFF_CODEX_WS="0",
        GRAFF_CHATGPT_URL=BASE + "/responses",
        PI_OFFLINE="1",
        PI_SKIP_VERSION_CHECK="1",
        OPENCODE_DISABLE_MODELS_FETCH="1",
        OPENCODE_DISABLE_AUTOUPDATE="1",
        OPENCODE_DISABLE_SHARE="1",
        OPENCODE_DISABLE_LSP_DOWNLOAD="1",
        OPENCODE_DISABLE_DEFAULT_PLUGINS="1",
        NO_COLOR="1",
        TERM="dumb",
    )
    if client.startswith("graff"):
        if client == "graff-off":
            env["GRAFF_FIRE_TOOLS"] = "0"
        config(
            f"/root/.graff/credentials/{LOGIN}.json",
            dict(
                email="fixture@example.test",
                access_token="local",
                refresh_token="",
                token_type="Bearer",
                expires_at=int(time.time()) + 86400,
                scopes=["openid", "chatgpt.tokens.use.direct"],
            ),
        )
        argv = [
            "/opt/cli/bin/" + GRAFF,
            "--no-lean",
            "--model",
            LOGIN + "/" + MODEL,
            "--yolo",
        ]
        if client == "graff-directed":
            argv += [
                "--append-system-prompt",
                "For this coding task, start by calling the direct ffd tool to locate relevant files, "
                "then call the direct fgrep tool to find relevant definitions. Use the results in your work. "
                "Do not wrap these two calls in shell or rlm. Skip this for no-tool requests.",
            ]
        argv += ["-p", prompt]
    elif client == "firecode":
        docker("exec", c, "mkdir", "-m", "700", "/tmp/fire-context")
        env.update(
            FIRE_MODEL=MODEL,
            FIRE_CODE_PROVIDER="openai-responses",
            FIRE_API_URL=BASE + "/responses",
            FIRE_API_KEY="local",
            FIRE_CODE_STREAM="1",
            FIRE_PROMPT_CACHE_KEY="",
            FIRE_CODE_MODE="build",
            FIRE_CODE_PROFILE="normal",
            FIRE_CODE_TOOLS="/opt/firecode",
            FIRE_CODE_BASE="/opt/firecode",
            FIRE_CODE_DEADLINE="/opt/firecode/fire-deadline",
            FIRE_CONTEXT_DIR="/tmp/fire-context",
            FIRE_CODE_LIMIT="65",
        )
        argv = ["/opt/firecode/code", "--yolo", "-p", prompt]
    elif client == "pi":
        config(
            "/root/.pi/agent/models.json",
            {
                "providers": {
                    LOGIN: dict(
                        baseUrl=BASE,
                        api="openai-responses",
                        apiKey="local",
                        models=[
                            dict(
                                id=MODEL,
                                name=MODEL,
                                contextWindow=272000,
                                maxTokens=128000,
                                reasoning=True,
                            )
                        ],
                    )
                }
            },
        )
        argv = [
            "pi",
            "--provider",
            LOGIN,
            "--model",
            MODEL,
            "--thinking",
            EFFORT,
            "--no-session",
            "--no-extensions",
            "--no-mcp",
            "--no-skills",
            "--mode",
            "json",
            "-p",
            prompt,
        ]
    else:
        config(
            "/root/.config/opencode/opencode.json",
            {
                "model": "openai/" + MODEL,
                "small_model": "openai/" + MODEL,
                "autoupdate": False,
                "provider": {
                    "openai": dict(
                        npm="@ai-sdk/openai",
                        options=dict(baseURL=BASE, apiKey="local"),
                        models={
                            MODEL: dict(
                                name=MODEL,
                                reasoning=True,
                                tool_call=True,
                                limit=dict(context=272000, output=128000),
                                options=dict(store=False, reasoningEffort=EFFORT),
                            )
                        },
                    )
                },
            },
        )
        argv = [
            "/opt/oc/bin/opencode" if os.getenv("SWE_ARM_OC") == "1" else "opencode",
            "run",
            "--pure",
            "--format",
            "json",
            "--model",
            "openai/" + MODEL,
            "--title",
            "Task",
            "--dangerously-skip-permissions",
            prompt,
        ]
    return [
        "docker",
        "exec",
        *[s for k, v in env.items() for s in ("-e", k + "=" + v)],
        c,
        *argv,
    ]


GRAFF = os.getenv("SWE_BINARY", "graff")


def fire_results(container):
    # Reduce inside the container; no trace payloads cross the boundary.
    code = """
import glob,json
for path in glob.glob('.graff/traces/*.jsonl'):
    for line in open(path):
        row=json.loads(line)
        if row.get('ev')=='tool' and row.get('name') in ('fgrep','ffd','fdu','fjq','fawk'):
            print(json.dumps([row['name'],row['is_error'],row['result_bytes']]))
"""
    return [
        json.loads(line)
        for line in docker("exec", container, "python3", "-c", code).splitlines()
    ]


def run(task, client, probe, tag):
    prices = rates()
    if not re.fullmatch(r"[a-zA-Z0-9_-]+", GRAFF):
        raise ValueError("Invalid executable name")
    dest = (CACHE if probe else OUT) / tag / task / client
    dest.mkdir(parents=True, exist_ok=False)
    raw = CACHE / "raw" / tag / task / client
    raw.mkdir(parents=True, exist_ok=True)
    prompt = (
        "Respond with just READY without tools."
        if probe
        else (TASKS / task / "instruction.md").read_text()
    )
    print("Starting", task, client, flush=True)
    with isolated(task, client) as c:
        args = setup(c, client, prompt)
        link = Link(c, dest, probe)
        try:
            start = time.monotonic()
            with (raw / "out").open("wb") as out, (raw / "err").open("wb") as err:
                try:
                    rc = sp.run(
                        args, stdout=out, stderr=err, timeout=70 if probe else 900
                    ).returncode
                except sp.TimeoutExpired:
                    rc = 124
            wall = round(time.monotonic() - start, 2)
        finally:
            link.close()
        observed = fire_results(c) if client.startswith("graff") else []
        if probe:
            ok = b"READY" in (raw / "out").read_bytes()
        else:
            patch = docker(
                "exec",
                c,
                "git",
                "diff",
                "--binary",
                info(task, "base_commit_hash"),
                "HEAD",
            )
            (dest / "model.patch").write_bytes(patch)
            changes = (
                docker("exec", c, "git", "status", "--porcelain").decode().splitlines()
            )
            print(
                task,
                client,
                "patch bytes",
                len(patch),
                "uncommitted paths",
                len(changes),
                flush=True,
            )
            ok = bool(patch)
    tools = Counter(t for r in link.rows for t in r["tools"])
    totals = {
        key: round(sum(r[key] for r in link.rows), 7)
        for key in ("input", "cached", "output", "total", "reasoning", "list_usd")
    }
    record = dict(
        task=task,
        client=client,
        model=MODEL,
        effort=EFFORT,
        seconds=wall,
        exit=rc,
        errors=link.errors,
        requests=link.requests,
        completed=len(link.rows),
        tools=tools,
        totals=totals,
        has_result=ok,
        rates=prices,
        fire_results=observed,
        fire_calls=sum(tools[t] for t in FIRE),
        fire_advertised=link.rows[0]["advertised_fire"] if link.rows else [],
    )
    (dest / "run.json").write_text(json.dumps(record, indent=2) + "\n")
    print("Direct Fire results (name, error, bytes)", observed, flush=True)
    print(
        client,
        "exit",
        rc,
        "result",
        ok,
        "requests",
        link.requests,
        "completed",
        len(link.rows),
        wall,
        "sec",
        totals,
        "fire",
        record["fire_advertised"],
        record["fire_calls"],
        flush=True,
    )
    return (
        rc == 0
        and ok
        and bool(link.rows)
        and len(link.rows) == link.requests
        and not link.errors
    )


def grade(task, client, tag):
    dest = OUT / tag / task / client
    with isolated(task, False) as c:
        docker("exec", c, "mkdir", "-p", "/logs/artifacts", "/logs/verifier", "/tests")
        docker("cp", str(TASKS / task / "tests") + "/.", c + ":/tests/")
        docker("cp", dest / "model.patch", c + ":/logs/artifacts/model.patch")
        raw = CACHE / "raw" / tag / task / client
        raw.mkdir(parents=True, exist_ok=True)
        with (raw / "verifier.log").open("wb") as f:
            status = sp.run(
                ["docker", "exec", c, "bash", "/tests/test.sh"],
                timeout=1800,
                stdout=f,
                stderr=sp.STDOUT,
            )
        reward = json.loads(docker("exec", c, "cat", "/logs/verifier/reward.json"))
        (dest / "reward.json").write_text(json.dumps(reward, indent=2) + "\n")
        print(
            task, client, "verifier", status.returncode, str(reward)[:400], flush=True
        )
        return status.returncode == 0


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["probe", "run", "grade"])
    parser.add_argument("tag")
    parser.add_argument("--clients", nargs="+", choices=CLIENTS, default=CLIENTS[:3])
    parser.add_argument("--task", choices=["httpx", "fastapi"])
    opt = parser.parse_args()
    if not re.fullmatch("[a-z0-9-]+", opt.tag):
        parser.error("Invalid tag")
    if (
        sp.check_output(["git", "-C", str(CACHE / "suite"), "rev-parse", "HEAD"])
        .decode()
        .strip()
        != "0b9fabbb63b9104d678fe965e1632f2dd9eaa2ea"
    ):
        parser.error("Wrong DeepSWE revision")
    tasks = [t for t in TASK_NAMES if not opt.task or t.startswith(opt.task)]
    if opt.mode == "probe":
        tasks = tasks[:1]
    success = True
    with ThreadPoolExecutor(max_workers=2 if opt.mode == "grade" else 3) as executor:
        for task in tasks:
            jobs = [
                executor.submit(grade, task, c, opt.tag)
                if opt.mode == "grade"
                else executor.submit(run, task, c, opt.mode == "probe", opt.tag)
                for c in opt.clients
            ]
            for j in jobs:
                success = j.result() and success
    if not success:
        raise SystemExit(1)
