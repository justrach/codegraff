#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12,<3.14"
# dependencies = ["harbor==0.24.0", "pyyaml>=6"]
# ///
"""Run the community manifest against a local proxy with external networking disabled.

uv run graff-evals/leaderboard/smoke.py --binary ./zig-out/bin/graff
Pass --space PATH to use a trusted Harness Leaderboard checkout's own renderer.
Add --all-setups to mock each active public model at every supported effort.
The Linux x86_64 binary substitutes for the release download. No account is used.
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

from harbor.models.trajectories import Trajectory
from harbor.utils.trajectory_validator import TrajectoryValidator
from prepare import local_manifest
from proxy_trial import ANSWER, BASE_URL, LOGS, TASK, WRITE

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]


MODEL = "example/fixture-v1:metered"
EFFORT = "high"
LIMITS = {
    "context_window": 123457,
    "max_output_tokens": 32769,
    "input_modalities": ["text"],
}


def local_plan(manifest: dict) -> dict:
    # Only the JSON files and scalar placeholders used by this manifest. A
    # format change should fail locally until exercised with the Space renderer.
    install = f"/opt/hlb/community/{manifest['id']}"
    values = {
        "base_url": BASE_URL,
        "key_env": manifest["key_env"],
        "install": install,
        "model": MODEL,
        "effort": EFFORT,
        "logs": LOGS,
        "task": "<task>",
        "version": manifest["version"].removeprefix("v"),
        "task_file": f"/tmp/hlb-{manifest['id']}-task.md",
        **LIMITS,
    }

    def substitute(text: str) -> str:
        return re.sub(r"<([a-z_]+)>", lambda m: str(values[m[1]]), text)

    files = {}
    for item in manifest["files"]:
        if item["format"] != "json":
            raise ValueError("Run with --space for non-JSON files")
        content = json.dumps(item["content"])
        # The Space keeps whole context and reply placeholders numeric.
        for name in ("context_window", "max_output_tokens"):
            content = content.replace(f'"<{name}>"', str(values[name]))
        files[substitute(item["path"])] = {"content": json.loads(substitute(content))}
    return {
        "install_dir": install,
        "files": files,
        "key_env": manifest["key_env"],
        "env": {k: substitute(v) for k, v in manifest["env"].items()},
        "run": substitute(manifest["run"]),
        "task_file": values["task_file"],
        "version_command": substitute(manifest["version_command"]),
        "after_run": [substitute(c) for c in manifest.get("after_run", [])],
    }


def plans(manifest: dict, space: Path | None, all_setups: bool):
    if not space:
        yield local_plan(manifest), MODEL, EFFORT, LIMITS
        return

    sys.path.insert(0, str(space.resolve(strict=True)))
    from hlb import community, config, wiring

    setups = [(MODEL, EFFORT, LIMITS)]
    if all_setups:
        setups = []
        for model, spec in config.models().items():
            if not config.released(model) or config.deprecated(model):
                continue
            # All providers in a pool share the reference route and limits.
            provider = spec["default_provider"]
            route = config.route_model(model, provider)
            limits = config.run_limits(model, provider)
            for effort in config.reasoning_efforts(model):
                setups.append((route, effort, limits))
        if not setups:
            raise ValueError("No active public setups in Space checkout")

    for route, effort, limits in setups:
        agent = wiring.community_config({"manifest": manifest}, route, effort, limits)
        plan = agent["kwargs"]["plan"]
        plan["files_script"] = community.files_script(plan)
        # The Space sends a native harness effort (medium for "default")
        # even when the meter ultimately omits effort towards the model.
        yield plan, route, config.harness_effort(effort), limits


def validate_atif(payload: bytes, model: str) -> None:
    raw = json.loads(payload)
    validator = TrajectoryValidator()
    if not validator.validate(raw):
        raise AssertionError(validator.get_errors())
    doc = Trajectory.model_validate(raw)
    if doc.agent.model_name != model:
        raise AssertionError("Trajectory identifies a different model")
    if not any(s.source == "user" and TASK in s.message for s in doc.steps):
        raise AssertionError("Missing original task in the trajectory")
    if doc.steps[-1].source != "agent" or ANSWER not in doc.steps[-1].message:
        raise AssertionError("Missing final answer in the trajectory")
    for step in doc.steps:
        for call in step.tool_calls or []:
            if call.function_name != "write_file" or call.arguments != WRITE:
                continue
            if step.observation and any(
                r.source_call_id == call.tool_call_id and r.content
                for r in step.observation.results
            ):
                return
    raise AssertionError(
        "Expected the write_file call and its linked result in the trajectory"
    )


def run_trial(binary: Path, plan: dict, model: str, effort: str, limits: dict) -> None:
    executable = f"{plan['install_dir']}/graff-x86_64-linux/graff"
    result = subprocess.run(
        [
            "docker",
            "run",
            "--rm",
            "-i",
            "--platform=linux/amd64",
            "--network=none",
            "--user=65534:65534",
            "--tmpfs=/task:mode=1777",
            "--tmpfs=/logs:mode=1777",
            "--workdir=/task",
            "--env=HOME=/tmp/home",
            "-v",
            f"{binary.resolve(strict=True)}:{executable}:ro",
            "-v",
            f"{HERE / 'proxy_trial.py'}:/proxy_trial.py:ro",
            "-v",
            f"{REPO / 'scripts/eval/mock_model.py'}:/mock_model.py:ro",
            "python:3.12-slim-bookworm",
            "python",
            "/proxy_trial.py",
        ],
        input=json.dumps(
            {"plan": plan, "model": model, "effort": effort, "limits": limits}
        ).encode(),
        stdout=subprocess.PIPE,
        check=True,
        timeout=180,
    )
    validate_atif(result.stdout, model)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--binary", required=True, type=Path, help="local Linux x86_64 graff"
    )
    parser.add_argument(
        "--space", type=Path, help="trusted Space checkout with hlb/community.py"
    )
    parser.add_argument(
        "--all-setups",
        action="store_true",
        help="mock every active public model and effort from --space",
    )
    args = parser.parse_args()
    if args.all_setups and not args.space:
        parser.error("--all-setups requires --space")
    manifest = local_manifest()
    if (
        manifest["trajectory"] != "atif"
        or manifest["wire_api"] != "openai-chat-reasoning-content"
    ):
        raise ValueError(
            "Check that the fixture matches the manifest's wire and trajectory formats"
        )

    results = list(plans(manifest, args.space, args.all_setups))
    for i, (plan, model, effort, limits) in enumerate(results, 1):
        print(f"Mock {i}/{len(results)} {model} ({effort})", flush=True)
        run_trial(args.binary, plan, model, effort, limits)
    renderer = "Space" if args.space else "local"
    print(
        f"PASS ({renderer} renderer) Linux amd64, isolated proxy, model limits, effort, "
        "tool round trip, credential checks and Harbor 0.24.0 ATIF validation."
    )


if __name__ == "__main__":
    main()
