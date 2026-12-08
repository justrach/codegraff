#!/usr/bin/env python3
"""Grade collected DeepSWE patches with datacurve-ai/deep-swe tests (not hidden).

Usage:
  python3 grade_swe.py [grok-4.6|kimi-k3]          # patches/<model>/ -> swe-grades-<model>.jsonl
  python3 grade_swe.py --arm branch-swarm          # <arm dir>/patches/ -> <arm dir>/grades.jsonl
  python3 grade_swe.py --patch-dir D --out F.jsonl --label L

Applies model.patch in a pristine copy of the task image, runs tests/test.sh,
reads /logs/verifier/reward.json. Does not re-run the agent. A missing
reward.json is FAIL, never inferred.

Needs the deep-swe clone (FH_DEEP_SWE, default /tmp/deep-swe) and the task pack
(FH_TASK_PACK, default /tmp/frontier-harness-eval); FH_STAGE moves both defaults.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import uuid
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import fh_arms  # noqa: E402

_PATHS = fh_arms.staging_paths()
ROOT = _PATHS.task_pack
DEEP = f"{_PATHS.deep_swe}/tasks"


def run(cmd, timeout=None):
    return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)


def image_for(name: str, source: str = "pack") -> str:
    base = DEEP if source == "deepswe" else f"{ROOT}/tasks"
    t = open(f"{base}/{name}/task.toml").read()
    return re.search(r'^docker_image\s*=\s*"([^"]*)"', t, re.M).group(1)


# One token per process, so two gradings of the same arm and task do not
# share a container name and `docker rm -f` each other's containers.
_INVOCATION = f"{os.getpid():x}{uuid.uuid4().hex[:6]}"


def container_name(label: str, name: str, invocation: str | None = None) -> str:
    safe = re.sub(r"[^a-zA-Z0-9_.-]", "-", label)[:16]
    token = re.sub(r"[^a-zA-Z0-9_.-]", "-", invocation or _INVOCATION)[:12]
    task = re.sub(r"[^a-zA-Z0-9_.-]", "-", name)[:24]
    return f"grade-{safe}-{token}-{task}"


def reward_fields(reward: dict) -> dict:
    return {
        "reward": reward,
        "pass_": reward.get("reward") == 1,
        "f2p": reward.get("f2p"),
        "p2p": reward.get("p2p"),
        "partial": reward.get("partial"),
        "apply_failed": bool(reward.get("apply_failed")),
    }


def patch_path(patches: Path, name: str, run_layout: bool) -> Path:
    """Run layout (fh_run --arm): <arm>/<task>/patch.diff. Legacy: <dir>/<task>.patch."""
    return patches / name / fh_arms.RUN_FILES["patch"] if run_layout else patches / f"{name}.patch"


def grade_one(name: str, patches: Path, label: str, source: str = "pack", platform: str | None = None,
              run_layout: bool = False) -> dict:
    rec = {"task": name, "model": label, "label": label}
    patch = patch_path(patches, name, run_layout)
    if not patch.exists():
        rec.update(pass_=False, error="no patch")
        return rec
    rec["patch_bytes"] = patch.stat().st_size
    rec["patch_sha256"] = fh_arms.sha256_file(patch)
    img = image_for(name, source)
    rec["image"] = img
    cn = container_name(label, name)
    tests = f"{DEEP}/{name}/tests"
    plat = ["--platform", platform] if platform else []
    try:
        run(["docker", "rm", "-f", cn], timeout=60)
        r = run(["docker", "run", "-d", *plat, "--name", cn, "--entrypoint", "sleep", img, "86400"], timeout=1800)
        if r.returncode != 0:
            rec.update(pass_=False, error="run: " + (r.stderr or "")[-200:])
            return rec
        run(["docker", "exec", "-u", "0", cn, "mkdir", "-p", "/tests", "/logs/artifacts", "/logs/verifier"], timeout=30)
        run(["docker", "cp", str(tests) + "/.", f"{cn}:/tests/"], timeout=120)
        run(["docker", "cp", str(patch), f"{cn}:/logs/artifacts/model.patch"], timeout=120)
        run(["docker", "exec", "-u", "0", cn, "chmod", "+x", "/tests/test.sh"], timeout=30)
        # test.sh runs `grader.py prepare` itself (apply model.patch, then test.patch), exactly
        # as the board's verifier does. Do NOT call prepare first: a second prepare cannot
        # reset files the patch CREATES (reset_paths only removes leftovers when ref is HEAD),
        # so every patch that adds a file then fails with "already exists in working directory"
        # and grades as apply_failed.
        v = run(["docker", "exec", "-u", "0", "-w", "/app", cn, "bash", "/tests/test.sh"], timeout=1800)
        blob = (v.stdout or "") + (v.stderr or "")
        if run_layout:
            (patches / name / fh_arms.RUN_FILES["grade_out"]).write_text(blob)
        rec["prepare_tail"] = "\n".join(l for l in blob.splitlines()
                                        if l.startswith("[verifier]") and "reward.json=" not in l)[-300:]
        rec["verify_rc"] = v.returncode
        rec["verify_tail"] = blob[-400:]
        out = run(["docker", "exec", "-u", "0", cn, "cat", "/logs/verifier/reward.json"], timeout=30)
        if out.returncode == 0 and (out.stdout or "").strip().startswith("{"):
            rec.update(reward_fields(json.loads(out.stdout)))
        else:
            rec["pass_"] = False
            rec["error"] = "no reward.json"
    except subprocess.TimeoutExpired:
        rec.update(pass_=False, error="timeout")
    except Exception as e:
        rec.update(pass_=False, error=repr(e)[:200])
    finally:
        run(["docker", "rm", "-f", cn], timeout=60)
        if run_layout:
            (patches / name / fh_arms.RUN_FILES["grade"]).write_text(json.dumps(rec, indent=2) + "\n")
    return rec


def resolve(argv=None, env=None):
    """(patch_dir, out, label, image source, platform, tasks, jobs, run_layout) from argv.

    --arm grades <runs>/<arm>/<task>/patch.diff (fh_run's run layout) and also writes
    grade.json + grade-stdout.txt into each task dir; the positional model keeps the old layout."""
    env = os.environ if env is None else env
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("model", nargs="?", default=None, help="legacy: grade patches/<model>/")
    ap.add_argument("--arm", choices=fh_arms.ARMS, default=None)
    ap.add_argument("--arm-dir", default=None, help="arm run root (default as fh_run.py: FH_STAGE/runs/<arm>)")
    ap.add_argument("--patch-dir", default=None)
    ap.add_argument("--out", default=None)
    ap.add_argument("--label", default=None)
    ap.add_argument("--tasks", default="", help="comma list; default every <task>.patch in the patch dir")
    ap.add_argument("-j", type=int, default=2)
    ap.add_argument("--image-source", choices=["pack", "deepswe"], default=None)
    ap.add_argument("--platform", default=None, help="docker run --platform [FH_DOCKER_PLATFORM]")
    a = ap.parse_args(argv)
    run_layout = bool(a.arm and not a.patch_dir)
    if a.arm:
        base = Path(fh_arms.arm_root(a.arm, env, a.arm_dir))
        patch_dir = Path(a.patch_dir) if a.patch_dir else base
        out = Path(a.out) if a.out else base / "grades.jsonl"
        label = a.label or a.arm
    elif a.patch_dir:
        patch_dir = Path(a.patch_dir)
        label = a.label or patch_dir.name
        out = Path(a.out) if a.out else patch_dir.parent / f"grades-{label}.jsonl"
    else:
        model = a.model or "grok-4.6"
        patch_dir = HERE / "patches" / model
        out = Path(a.out) if a.out else HERE / f"swe-grades-{model.replace('.', '-')}.jsonl"
        label = a.label or model
    # Arms run on deep-swe's images (the board's); the legacy layouts keep the pack's.
    source = a.image_source or env.get("FH_IMAGE_SOURCE") or ("deepswe" if a.arm else "pack")
    platform = a.platform or env.get("FH_DOCKER_PLATFORM") or None
    tasks = [t for t in a.tasks.split(",") if t]
    return patch_dir, out, label, source, platform, tasks, a.j, run_layout


def main():
    patches, outp, label, source, platform, tasks, jobs, run_layout = resolve()
    if run_layout:
        found = sorted(p.parent.name for p in patches.glob(f"*/{fh_arms.RUN_FILES['patch']}"))
    else:
        found = sorted(p.stem for p in patches.glob("*.patch"))
    names = tasks or found
    if not names:
        sys.exit(f"no patches under {patches}")
    print(f"grading {len(names)} patches  [{label}]  {patches} -> {outp}", flush=True)
    outp.parent.mkdir(parents=True, exist_ok=True)
    recs = []
    with open(outp, "w") as out:
        with ThreadPoolExecutor(max_workers=max(1, jobs)) as ex:
            for rec in ex.map(lambda n: grade_one(n, patches, label, source, platform, run_layout), names):
                recs.append(rec)
                out.write(json.dumps(rec) + "\n")
                out.flush()
                ok = "PASS" if rec.get("pass_") else "FAIL"
                print(f"{ok} {rec['task']:42} f2p={rec.get('f2p')} p2p={rec.get('p2p')} "
                      f"apply_failed={rec.get('apply_failed')} {rec.get('error') or ''}", flush=True)
    print(f"\ngraded {sum(1 for r in recs if r.get('pass_'))}/{len(recs)} pass", flush=True)


if __name__ == "__main__":
    main()
