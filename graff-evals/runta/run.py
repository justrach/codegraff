"""Single-task Runta launcher for the Kimi K3 and GLM-5.3-Flash Arena presets."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parent
OUT = Path("/tmp/codegraff-arena")


# Pin the engine separately from the harness so a mutable branch never changes a run.
REVISION = "b78ba23ffab1c45f8dc3c2ec74f0296375185098"
VERSION = "v0.302.74.115-1-gb78ba23ff"
BINARY = ROOT / "bin" / "graff"


def install():
    # Build in the install phase, before the benchmark restricts task networking.
    with tempfile.TemporaryDirectory(dir=ROOT) as temp:
        work = Path(temp)
        source = work / "src"
        env = dict(
            os.environ,
            GIT_TERMINAL_PROMPT="0",
            ZIG_GLOBAL_CACHE_DIR=str(work / "cache"),
        )
        env.pop("RUNTA_MODEL_API_KEY", None)

        def run(*cmd):
            subprocess.run(cmd, cwd=source, env=env, check=True)

        source.mkdir()
        run("git", "init", "-q")
        run(
            "git",
            "fetch",
            "-q",
            "--depth=1",
            "--no-tags",
            "https://github.com/justrach/codegraff.git",
            REVISION,
        )
        run("git", "checkout", "-q", "--detach", REVISION)
        env.update(
            RUNNER_TEMP=temp,
            GITHUB_PATH=str(work / "path"),
            GITHUB_ENV=str(work / "env"),
            GITHUB_WORKSPACE=str(source),
        )
        run(sys.executable, "-I", "scripts/install-zig-ci.py")
        zig = Path((work / "path").read_text().strip()) / "zig"
        run(
            str(zig),
            "build",
            "graff",
            "-j2",
            "-Doptimize=ReleaseSafe",
            "-Dversion=" + VERSION,
            "-p",
            str(ROOT),
        )
        run(str(BINARY), "--version")
        shutil.copyfile(source / "LICENSE", ROOT / "LICENSE")


def fail(kind, text, code=1):
    message = kind + ": " + text
    print(message, file=sys.stderr)
    if os.getenv("RUNTA_ERROR_PATH"):
        Path(os.environ["RUNTA_ERROR_PATH"]).write_text(message + "\n")
    raise SystemExit(code)


def main(task, model, effort):
    env = os.environ.copy()
    base = env.get("RUNTA_MODEL_BASE_URL", "").rstrip("/")
    api = env.get("RUNTA_MODEL_API_FORMAT", "").lower()
    if not base or not env.get("RUNTA_MODEL_API_KEY"):
        fail("HarnessSetupError", "Set a model provider in Runta")
    if "anthropic" in api or "responses" in api or "messages" in api:
        fail("HarnessSetupError", "Choose a Chat Completions endpoint")
    if base.endswith("/chat/completions"):
        base = base[: -len("/chat/completions")]
    endpoint = urlsplit(base)
    if (
        endpoint.scheme not in ("http", "https")
        or not endpoint.hostname
        or endpoint.username
        or endpoint.password
        or endpoint.query
        or endpoint.fragment
    ):
        fail(
            "HarnessSetupError",
            "Use the provider base URL without credentials or query parameters",
        )
    if not endpoint.path and endpoint.hostname in (
        "api.moonshot.ai",
        "api.moonshot.cn",
        "api.kimi.com",
    ):
        base += "/v1"
    if model.split("/")[-1].lower() not in (
        "kimi-k3",
        "glm-5.3-flash",
    ) or effort not in ("low", "high", "max"):
        fail(
            "HarnessSetupError", "Choose Kimi K3 or GLM-5.3-Flash and an allowed effort"
        )
    prompt = Path(task).read_text(encoding="utf-8")
    if not prompt.strip():
        fail("HarnessSetupError", "Empty problem statement")
    OUT.mkdir(mode=0o700)
    router = OUT / "router.json"
    router.write_text(
        json.dumps(
            dict(
                id="runta",
                base_url=base,
                env_key="RUNTA_MODEL_API_KEY",
                default_model=model,
                context_window=1048576,
                max_output_tokens=131072,
                takes_effort=True,
                reasoning_effort_only=True,
            )
        )
    )
    mcp = OUT / "mcp.json"
    mcp.write_text(json.dumps(dict(mcpServers=dict())))
    trajectory = OUT / "trajectory.json"
    env.update(
        GRAFF_ROUTER_CONFIG=str(router),
        GRAFF_REASONING_EFFORT=effort,
        GRAFF_ATIF_PATH=str(trajectory),
        GRAFF_MCP_CONFIG=str(mcp),
        GRAFF_NO_PLUGINS="1",
        GRAFF_NO_TELEMETRY="1",
        GRAFF_NO_UPDATE_CHECK="1",
        GRAFF_BEHAVIOR_UPLOAD="off",
        GRAFF_BEHAVIOR_TRACE="off",
        GRAFF_FLEET="off",
        GRAFF_HOSTED_COMPACT="0",
        GRAFF_LEARN_AUTO="off",
        NO_COLOR="1",
    )
    env.pop("GRAFF_TOOL_ENV_PASS", None)
    state = Path(".graff")
    move_state = not os.path.lexists(state)
    try:
        result = subprocess.run(
            [
                str(BINARY),
                "--no-resume",
                "--no-subagent-tier",
                "--no-orchestrator",
                "--no-telemetry",
                "--learning-privacy",
                "local",
                "--model",
                "runta/" + model,
                "-p",
                "--",
                prompt,
            ],
            stdin=subprocess.DEVNULL,
            env=env,
        )
    finally:
        if move_state and state.is_dir() and not state.is_symlink():
            shutil.move(str(state), str(OUT / "state"))
    if result.returncode in (-9, 137):
        fail("HarnessKilledError", "Graff was killed", 137)
    if result.returncode:
        fail("HarnessExecutionError", "Graff exited with code %d" % result.returncode)
    if not trajectory.is_file():
        fail("HarnessArtifactError", "Missing native ATIF trajectory")


if __name__ == "__main__":
    if sys.argv[1:] == ["--install"]:
        install()
        sys.exit(0)
    try:
        main(*sys.argv[1:])
    except (OSError, UnicodeError) as exc:
        fail(
            "HarnessSetupError",
            type(exc).__name__ + " preparing the task or running Graff",
        )
