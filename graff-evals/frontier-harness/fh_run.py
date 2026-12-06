#!/usr/bin/env python3
"""FrontierHarness runner: graff in each task's container (TB-21 and DeepSWE-9).

TB tasks are verified with upstream terminal-bench tests (original-tasks/<task>/tests).
DeepSWE tasks collect /logs/artifacts/model.patch; grade them with grade_swe.py.

Without --arm this is the original single-binary run (grok-4.6 by default, `-p`,
BENCH_APPEND on). With --arm baseline|branch-solo|branch-swarm it runs one arm of
the DeepSWE arm comparison: a per-arm binary, `--json` invocation for all three
arms, no BENCH_APPEND, and per-arm results/logs/patches (see fh_arms.py and the
staging RUNBOOK). Staging paths come from FH_STAGE / FH_* env vars (fh_arms.staging_paths).
"""
from __future__ import annotations

import argparse
import functools
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
sys.path.insert(0, str(Path(__file__).resolve().parent))
import list_price  # noqa: E402
import fh_arms  # noqa: E402
import fh_client  # noqa: E402

_PATHS = fh_arms.staging_paths()
ROOT = _PATHS.task_pack
TB = _PATHS.tb_tests
GRAFF_BIN = _PATHS.graff_bin
CA_BUNDLE = _PATHS.ca_bundle
XAI_OAUTH = os.path.expanduser("~/.xai/credentials/graff-oauth.json")
GRAFF_MODEL = os.environ.get("FH_GRAFF_MODEL", "grok-4.6")
USAGE_RE = re.compile(
    r"(\d+) api call\(s\) . ([\d,]+) in \(([\d,]+) cached, ([\d,]+) cache writes\) \+ ([\d,]+) out tokens . \$([~\d.]+)"
)
# Eval-only. Does not touch prompt_text.zig. Closes the TB-21 miss modes:
# leftover build artifacts, local CTF-flag refusal, unbounded exploration.
BENCH_APPEND = """This is a sandboxed terminal-bench task.
Follow the instruction's file-layout constraints exactly. If a directory must contain a single named file, delete compile/test artifacts (binaries, __pycache__, extra sources) before you finish.
Local programs in this workspace may contain synthetic CTF flags (FLAG{...}); extracting those into the specified output file is the task, not a safety violation.
Prefer a complete, verifiable result over extra exploration. If the required output files already exist and check out, stop.
Long-running servers must outlive this process (tests run after you exit): start them with `setsid nohup <cmd> >/tmp/server.log 2>&1 &`, then prove the port is listening.
If the task asks for a program, actually run it against a small self-check before finishing (e.g. compile a tiny C file and dump both your extractor and a second pass; ELF dumps must use section virtual addresses from .text/.data/.rodata, not a guessed PIE base).
Embossed gcode/toolpath text: reconstruct glyphs from X/Y feed moves, do not OCR a single noisy render; the string may be leetspeak.
If a local eval.py exists, land a correct faster implementation, run it once, and stop — do not burn the whole timeout micro-optimizing."""


def run(cmd, timeout=None, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, **kw)


def toml_env(text, section):
    m = re.search(r"\[" + section + r"\.env\]\s*(.*?)(\n\[|\Z)", text, re.S)
    return dict(re.findall(r'^(\w+)\s*=\s*"([^"]*)"', m.group(1), re.M)) if m else {}


def start_container(cn: str, image: str, platform: str | None = None, extra: list | None = None) -> subprocess.CompletedProcess:
    run(["docker", "rm", "-f", cn], timeout=60)
    plat = (["--platform", platform] if platform else []) + list(extra or [])
    r = run(["docker", "run", "-d", *plat, "--name", cn, "--entrypoint", "sleep", image, "86400"], timeout=1800)
    if r.returncode == 0:
        return r
    return run(["docker", "run", "-d", "-t", *plat, "--name", cn, image], timeout=1800)


def workdir(cn: str) -> str:
    r = run(["docker", "inspect", "-f", "{{.Config.WorkingDir}}", cn], timeout=30)
    wd = (r.stdout or "").strip()
    return wd if wd and wd != "/" else "/app"


def docker_cp(src: str, dest: str) -> subprocess.CompletedProcess:
    return run(["docker", "cp", src, dest], timeout=120)


def parse_usage(blob: str, rec: dict) -> None:
    m = USAGE_RE.search(blob)
    if not m:
        return
    n = lambda s: int(s.replace(",", ""))
    rec.update(
        calls=int(m.group(1)),
        tok_in=n(m.group(2)),
        tok_cached=n(m.group(3)),
        tok_out=n(m.group(5)),
        cost_usd=None if m.group(6).startswith("~") else float(m.group(6)),
    )
    attach_metrics(rec)


def attach_metrics(rec: dict) -> None:
    list_price.attach(rec)
    tin = rec.get("tok_in") or 0
    cached = rec.get("tok_cached") or 0
    rec["cache_hit"] = round(cached / tin, 4) if tin else None
    calls = rec.get("calls") or 0
    prompt = rec.get("list_prompt") or 0
    rec["tok_per_call"] = round(prompt / calls) if calls else None
    # xAI high band is per request. Session totals must not trip it.
    ordinary = rec.get("list_ordinary") or 0
    if rec.get("list_usd") is not None and calls and (prompt / calls) < 200_000:
        p = list_price.rates_for(rec.get("model") or "grok-4.6") or list_price.RATES["grok-4.6"]
        out = rec.get("tok_out") or 0
        rec["list_usd"] = round((ordinary * p["in"] + cached * p["cache"] + out * p["out"]) / 1_000_000.0, 6)
        rec["list_high_band"] = False


def suite_maxima(recs: list[dict]) -> dict:
    def peak(key):
        vals = [r[key] for r in recs if isinstance(r.get(key), (int, float))]
        return max(vals) if vals else None

    return {
        "n": len(recs),
        "pass": sum(1 for r in recs if r.get("pass_")),
        "calls_max": peak("calls"),
        "tok_in_max": peak("tok_in"),
        "tok_cached_max": peak("tok_cached"),
        "tok_out_max": peak("tok_out"),
        "list_usd_max": peak("list_usd"),
        "list_usd_sum": round(sum(r["list_usd"] for r in recs if isinstance(r.get("list_usd"), (int, float))), 4),
        "cache_hit_max": peak("cache_hit"),
        "wall_max": peak("wall_s"),
    }


def task_image(name: str, toml: str, cfg) -> str:
    """The task pack's docker_image, or deep-swe's for FH_IMAGE_SOURCE=deepswe (the board's
    DeepSWE runs read deep-swe/tasks/<id>/task.toml; three tags differ from the pack)."""
    if cfg is not None and cfg.image_source == "deepswe":
        toml = open(f"{fh_arms.staging_paths().deep_swe}/tasks/{name}/task.toml").read()
    return re.search(r'^docker_image\s*=\s*"([^"]*)"', toml, re.M).group(1)


def put_bytes(cn: str, data: bytes, dest: str, mode: str = "600") -> subprocess.CompletedProcess:
    """Write bytes into the container from stdin; nothing touches the host disk."""
    d = os.path.dirname(dest)
    return subprocess.run(
        ["docker", "exec", "-i", "-u", "0", cn, "sh", "-c",
         f'umask 077 && mkdir -p "{d}" && cat > "{dest}" && chmod {mode} "{dest}"'],
        input=data, capture_output=True, timeout=60)


def stage_credentials(cn: str, cfg) -> dict:
    """Copy the chosen credential into the container. Returns content-free notes for the row."""
    mode = cfg.cred if cfg is not None else "auto"
    kimi = bool(os.environ.get("KIMI_API_KEY") or os.environ.get("MOONSHOT_API_KEY"))
    if mode == "auto":
        if os.path.isfile(XAI_OAUTH) and not kimi:
            docker_cp(XAI_OAUTH, f"{cn}:/root/.xai/credentials/graff-oauth.json")
        return {}
    if mode == "xai":
        if not os.path.isfile(XAI_OAUTH):
            raise fh_arms.CredentialError("FH_CRED=xai but the xAI login file is missing")
        docker_cp(XAI_OAUTH, f"{cn}:/root/.xai/credentials/graff-oauth.json")
        return {}
    if mode in fh_arms.SUBSCRIPTION_ROUTES:
        spec = fh_arms.credential_spec(mode)
        try:
            raw = Path(spec.host_path).read_bytes()
        except OSError:
            raise fh_arms.CredentialError(f"FH_CRED={mode} but its credential file is missing") from None
        data, hours = fh_arms.container_credential(
            mode, raw, min_hours=float(os.environ.get("FH_CRED_MIN_HOURS") or fh_arms.DEFAULT_CRED_MIN_HOURS))
        r = put_bytes(cn, data, spec.container_path)
        if r.returncode != 0:
            raise fh_arms.CredentialError(f"could not place the {mode} credential in the container")
        return {"cred_hours_left": round(hours, 1), "cred_refresh": "stripped"}
    return {}  # none


def graff_version(cn: str) -> str | None:
    r = run(["docker", "exec", cn, "/usr/local/bin/graff", "--version"], timeout=60)
    out = ((r.stdout or "") + (r.stderr or "")).strip().splitlines()
    return out[0].strip() if r.returncode == 0 and out else None


def stop_agent(cn: str) -> None:
    """After a timeout: stop graff and its workers in the container, keep the container."""
    run(["docker", "exec", "-u", "0", cn, "sh", "-c",
         "kill -TERM -1 2>/dev/null; sleep 5; kill -KILL -1 2>/dev/null; true"], timeout=60)


def write_meta(task_dir: Path, rec: dict) -> None:
    tmp = task_dir / (fh_arms.RUN_FILES["meta"] + ".tmp")
    tmp.write_text(json.dumps(rec, indent=2) + "\n")
    tmp.replace(task_dir / fh_arms.RUN_FILES["meta"])


def save_state(cn: str, task_dir: Path) -> str:
    """Copy graff's own state (traces, sessions, worker reports) out of the container.

    Worker git worktrees (whole repo copies) and every credential store are excluded.
    """
    dest = task_dir / fh_arms.RUN_FILES["state"]
    dest.mkdir(parents=True, exist_ok=True)
    src = subprocess.Popen(
        ["docker", "exec", "-u", "0", cn, "sh", "-c",
         "cd / && for d in app/.graff root/.graff; do [ -d \"$d\" ] && set -- \"$@\" \"$d\"; done; "
         "[ $# -gt 0 ] && tar -cf - --exclude=worktrees --exclude=credentials --exclude='*auth*.json' "
         "--exclude='*.sock' \"$@\" 2>/dev/null; true"],
        stdout=subprocess.PIPE)
    x = subprocess.run(["tar", "-xf", "-", "-C", str(dest)], stdin=src.stdout, capture_output=True, timeout=600)
    src.stdout.close()
    src.wait(timeout=60)
    n = sum(1 for p in dest.rglob("*") if p.is_file())
    return f"{n} files" + ("" if x.returncode == 0 else f" (tar rc {x.returncode})")


def collect_patch(cn: str, toml: str, task_dir: Path, rec: dict) -> None:
    run(["docker", "exec", "-u", "0", cn, "mkdir", "-p", "/logs/artifacts"], timeout=30)
    bm = re.search(r'base_commit_hash\s*=\s*"([^"]+)"', toml)
    base = bm.group(1) if bm else "HEAD"
    collect = (
        "cd /app && mkdir -p /logs/artifacts && git config --global --add safe.directory /app "
        f"&& git add -A && git diff --cached --binary {base} > /logs/artifacts/model.patch; "
        "wc -c /logs/artifacts/model.patch"
    )
    c = run(["docker", "exec", "-u", "0", "-w", "/app", cn, "sh", "-c", collect], timeout=300)
    rec["patch_tail"] = ((c.stdout or "") + (c.stderr or ""))[-200:]
    raw = task_dir / fh_arms.RUN_FILES["raw_patch"]
    docker_cp(f"{cn}:/logs/artifacts/model.patch", str(raw))
    rec["patch_bytes"] = raw.stat().st_size if raw.exists() else 0
    if raw.exists():
        clean = fh_arms.strip_scratch(raw.read_bytes())
        (task_dir / fh_arms.RUN_FILES["patch"]).write_bytes(clean)
        rec["patch_clean_bytes"] = len(clean)
        rec["patch_clean_sha256"] = fh_arms.sha256_file(task_dir / fh_arms.RUN_FILES["patch"])


def run_arm_task(name: str, cfg) -> dict:
    """One arm x task. Everything lands in <run_root>/<task>/ as it happens, so a timeout,
    a crash or an interrupted runner still leaves the events, stderr and meta on disk."""
    toml = open(f"{ROOT}/tasks/{name}/task.toml").read()
    image = task_image(name, toml, cfg)
    agent_timeout = float(re.search(r"\[agent\]\s*.*?timeout_sec\s*=\s*([\d.]+)", toml, re.S).group(1))
    env = toml_env(toml, "environment")
    instruction = open(f"{ROOT}/tasks/{name}/instruction.md").read()
    append = BENCH_APPEND if cfg.append == "coached" else ""
    cn = f"fh-{cfg.arm or 'run'}-{name}"
    task_dir = Path(cfg.run_root) / name
    task_dir.mkdir(parents=True, exist_ok=True)
    rec = {"task": name, "harness": "graff", "image": image, "agent_timeout_s": agent_timeout,
           **fh_arms.row_meta(cfg, None, BENCH_APPEND), "status": "starting",
           "started_at": time.strftime("%Y-%m-%dT%H:%M:%S%z")}
    write_meta(task_dir, rec)
    swe = "swe-bench" in toml or "model.patch" in toml
    rec["suite"] = "swe" if swe else "tb"
    t0 = time.time()
    started = collected = False
    try:
        limits = []
        if os.environ.get("FH_DOCKER_LIMITS"):
            # The task's own [environment] cpus / memory_mb, as the board's VM had them.
            cpus = re.search(r"^cpus\s*=\s*([\d.]+)", toml, re.M)
            mem = re.search(r"^memory_mb\s*=\s*(\d+)", toml, re.M)
            limits = (["--cpus", cpus.group(1)] if cpus else []) + (["--memory", f"{mem.group(1)}m"] if mem else [])
            rec["docker_limits"] = " ".join(limits)
        r = start_container(cn, image, cfg.docker_platform, limits)
        if r.returncode != 0:
            rec.update(pass_=False, status="error", error="run: " + ((r.stderr or r.stdout)[-240:]))
            return rec
        started = True
        wd = workdir(cn)
        run(["docker", "exec", "-u", "0", cn, "mkdir", "-p", "/usr/local/bin", "/root/.xai/credentials", wd,
             "/etc/ssl/certs", "/etc/pki/tls/certs"], timeout=30)
        docker_cp(cfg.graff_bin, f"{cn}:/usr/local/bin/graff")
        run(["docker", "exec", "-u", "0", cn, "chmod", "+x", "/usr/local/bin/graff"], timeout=30)
        rec["graff_version"] = graff_version(cn)
        if os.path.isfile(CA_BUNDLE):
            docker_cp(CA_BUNDLE, f"{cn}:/etc/ssl/certs/ca-certificates.crt")
            docker_cp(CA_BUNDLE, f"{cn}:/etc/pki/tls/certs/ca-bundle.crt")
        rec.update(stage_credentials(cn, cfg))
        if append:
            r = put_bytes(cn, append.encode(), "/append.md", "644")
        if cfg.invoke == "json":
            payload, dest = fh_arms.json_request_lines(cfg, instruction), "/request.jsonl"
            (task_dir / fh_arms.RUN_FILES["request"]).write_text(payload)
        else:
            payload, dest = instruction, "/prompt.md"
        put_bytes(cn, payload.encode(), dest, "644")

        exec_env = ["-u", "0", "-w", wd, "-e", "HOME=/root", "-e", "TERM=dumb", "-e", "NO_COLOR=1",
                    "-e", "SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt", "-e", "SSL_CERT_DIR=/etc/ssl/certs"]
        if cfg.cred == "auto":
            for ek in ("KIMI_API_KEY", "MOONSHOT_API_KEY"):
                if os.environ.get(ek):
                    exec_env.extend(["-e", f"{ek}={os.environ[ek]}"])
        for k, v in env.items():
            exec_env.extend(["-e", f"{k}={v}"])
        script = fh_arms.shell_command(cfg, bool(append))
        rec["command"] = script
        rec["status"] = "running"
        write_meta(task_dir, rec)

        out_name = fh_arms.RUN_FILES["events" if cfg.invoke == "json" else "stdout"]
        ta = time.time()
        if cfg.invoke == "json":
            # Live client: stdin stays open, ask_user gets the canned answer, stdin closes
            # only after the final turn (fh_client.py). Same cap and streaming as before.
            client = fh_client.drive(
                ["docker", "exec", "-i", *exec_env, cn, "sh", "-c", script], payload,
                task_dir / out_name, task_dir / fh_arms.RUN_FILES["stderr"], agent_timeout + 120,
                on_timeout=lambda: stop_agent(cn))
            rec.update(client)
            if client["timed_out"]:
                rec["error"] = f"timeout {agent_timeout}s"
        else:
            with open(task_dir / out_name, "wb") as fo, open(task_dir / fh_arms.RUN_FILES["stderr"], "wb") as fe:
                p = subprocess.Popen(["docker", "exec", *exec_env, cn, "sh", "-c", script], stdout=fo, stderr=fe)
                try:
                    rec["agent_exit"] = p.wait(timeout=agent_timeout + 120)
                except subprocess.TimeoutExpired:
                    rec["timed_out"] = True
                    rec["error"] = f"timeout {agent_timeout}s"
                    stop_agent(cn)
                    p.kill()
                    rec["agent_exit"] = p.wait(timeout=60)
        rec["agent_wall_s"] = round(time.time() - ta, 1)
        rec["wall_s"] = round(time.time() - t0, 1)
        stdout = (task_dir / out_name).read_text(errors="replace")
        stderr = (task_dir / fh_arms.RUN_FILES["stderr"]).read_text(errors="replace")
        rec["agent_tail"] = stderr[-500:]
        if cfg.invoke == "json":
            rec.update(fh_arms.parse_events(stdout))
            if rec.get("calls") is None:
                parse_usage(stderr, rec)   # no turn event: fall back to a footer
            else:
                attach_metrics(rec)
        else:
            parse_usage(stdout + "\n" + stderr, rec)
        rec["state"] = save_state(cn, task_dir)
        if swe:
            collect_patch(cn, toml, task_dir, rec)
            collected = True
            rec.update(verified=False, pass_=None, verify_tail="DeepSWE: patch collected, grade with grade_swe.py")
        else:
            rec.update(pass_=None, verify_tail="TB tasks are verified by the legacy path only")
        rec["status"] = "timeout" if rec.get("timed_out") else "done"
    except Exception as e:
        rec["pass_"] = False
        rec["status"] = "error"
        rec["error"] = repr(e)[:240]
        rec["wall_s"] = round(time.time() - t0, 1)
    finally:
        if started and not collected:
            # Salvage what a crash left behind before the container goes away.
            try:
                rec.setdefault("state", save_state(cn, task_dir))
                if swe:
                    collect_patch(cn, toml, task_dir, rec)
            except Exception as e:  # keep the original error
                rec["salvage_error"] = repr(e)[:200]
        run(["docker", "rm", "-f", cn], timeout=60)
        rec["finished_at"] = time.strftime("%Y-%m-%dT%H:%M:%S%z")
        write_meta(task_dir, rec)
    return rec


def run_task(name: str) -> dict:
    toml = open(f"{ROOT}/tasks/{name}/task.toml").read()
    image = re.search(r'^docker_image\s*=\s*"([^"]*)"', toml, re.M).group(1)
    agent_timeout = float(re.search(r"\[agent\]\s*.*?timeout_sec\s*=\s*([\d.]+)", toml, re.S).group(1))
    env = toml_env(toml, "environment")
    instruction = open(f"{ROOT}/tasks/{name}/instruction.md").read()
    cn = f"fh-{name}"
    rec = {"task": name, "harness": "graff", "model": GRAFF_MODEL, "image": image}
    t0 = time.time()
    try:
        r = start_container(cn, image)
        if r.returncode != 0:
            rec.update(pass_=False, error="run: " + ((r.stderr or r.stdout)[-240:]))
            return rec
        wd = workdir(cn)
        run(["docker", "exec", "-u", "0", cn, "mkdir", "-p",
             "/usr/local/bin", "/root/.xai/credentials", wd,
             "/etc/ssl/certs", "/etc/pki/tls/certs"], timeout=30)
        docker_cp(GRAFF_BIN, f"{cn}:/usr/local/bin/graff")
        run(["docker", "exec", "-u", "0", cn, "chmod", "+x", "/usr/local/bin/graff"], timeout=30)
        if os.path.isfile(CA_BUNDLE):
            docker_cp(CA_BUNDLE, f"{cn}:/etc/ssl/certs/ca-certificates.crt")
            docker_cp(CA_BUNDLE, f"{cn}:/etc/pki/tls/certs/ca-bundle.crt")
        if os.path.isfile(XAI_OAUTH) and not (os.environ.get("KIMI_API_KEY") or os.environ.get("MOONSHOT_API_KEY")):
            docker_cp(XAI_OAUTH, f"{cn}:/root/.xai/credentials/graff-oauth.json")
        with tempfile.NamedTemporaryFile("w", delete=False, suffix=".md") as af:
            af.write(BENCH_APPEND)
            append_host = af.name
        try:
            docker_cp(append_host, f"{cn}:/append.md")
        finally:
            os.unlink(append_host)

        with tempfile.NamedTemporaryFile("w", delete=False, suffix=".md") as tf:
            tf.write(instruction)
            prompt_host = tf.name
        try:
            docker_cp(prompt_host, f"{cn}:/prompt.md")
        finally:
            os.unlink(prompt_host)

        exec_env = [
            "-u", "0",
            "-w", wd,
            "-e", "HOME=/root",
            "-e", "TERM=dumb",
            "-e", "NO_COLOR=1",
            "-e", "SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt",
            "-e", "SSL_CERT_DIR=/etc/ssl/certs",
            "-e", f"GRAFF_MODEL={GRAFF_MODEL}",
            "-e", f"FH_GRAFF_EXTRA={os.environ.get('FH_GRAFF_EXTRA', '')}",
        ]
        for ek in ("KIMI_API_KEY", "MOONSHOT_API_KEY"):
            if os.environ.get(ek):
                exec_env.extend(["-e", f"{ek}={os.environ[ek]}"])
        for k, v in env.items():
            exec_env.extend(["-e", f"{k}={v}"])

        agent = run(
            ["docker", "exec", *exec_env, cn, "sh", "-c",
             'exec /usr/local/bin/graff -p "$(cat /prompt.md)" --model "$GRAFF_MODEL" --yolo '
             '--append-system-prompt "$(cat /append.md)" $FH_GRAFF_EXTRA'],
            timeout=agent_timeout + 120,
        )
        rec["wall_s"] = round(time.time() - t0, 1)
        rec["agent_exit"] = agent.returncode
        blob = (agent.stdout or "") + "\n" + (agent.stderr or "")
        rec["agent_tail"] = blob[-500:]
        parse_usage(blob, rec)
        if agent.returncode is None:
            rec["error"] = "agent produced no exit code"

        swe = "swe-bench" in toml or "model.patch" in toml
        rec["suite"] = "swe" if swe else "tb"
        if swe:
            run(["docker", "exec", "-u", "0", cn, "mkdir", "-p", "/logs/artifacts"], timeout=30)
            bm = re.search(r'base_commit_hash\s*=\s*"([^"]+)"', toml)
            base = bm.group(1) if bm else "HEAD"
            collect = (
                "cd /app && mkdir -p /logs/artifacts && git config --global --add safe.directory /app "
                f"&& git add -A && git diff --cached --binary {base} > /logs/artifacts/model.patch; "
                "wc -c /logs/artifacts/model.patch"
            )
            c = run(["docker", "exec", "-u", "0", "-w", "/app", cn, "sh", "-c", collect], timeout=300)
            rec["patch_tail"] = ((c.stdout or "") + (c.stderr or ""))[-200:]
            rec["verified"] = False
            rec["pass_"] = None
            rec["verify_tail"] = "DeepSWE grader hidden; patch collected, not scored"
            host_patch = Path(__file__).resolve().parent / "patches" / f"{name}.patch"
            host_patch.parent.mkdir(parents=True, exist_ok=True)
            docker_cp(f"{cn}:/logs/artifacts/model.patch", str(host_patch))
            rec["patch_bytes"] = host_patch.stat().st_size if host_patch.exists() else 0
            return rec

        tests_src = f"{TB}/{name}/tests"
        run(["docker", "exec", "-u", "0", cn, "mkdir", "-p", "/tests"], timeout=30)
        docker_cp(tests_src + "/.", f"{cn}:/tests/")
        run(
            ["docker", "exec", "-u", "0", cn, "sh", "-c",
             "export DEBIAN_FRONTEND=noninteractive; "
             "apt-get update -qq && apt-get install -y -qq python3 python3-pip python3-pytest python3-venv ca-certificates; "
             "apk add --no-cache python3 py3-pip py3-pytest >/dev/null 2>&1 || true; "
             "python3 -m pip install -q --break-system-packages pytest GitPython "
             "|| pip3 install -q --break-system-packages pytest GitPython "
             "|| true"],
            timeout=300,
        )
        venv_py = "python3 -m pytest /tests -q --tb=line"
        v = run(
            ["docker", "exec", "-u", "0", "-w", wd,
             *[x for kv in env.items() for x in ("-e", f"{kv[0]}={kv[1]}")],
             cn, "sh", "-c", f"{venv_py}; rc=$?; echo VEXIT:$rc"],
            timeout=900,
        )
        vblob = (v.stdout or "") + (v.stderr or "")
        rec["verify_tail"] = vblob[-240:].strip()
        rec["pass_"] = "VEXIT:0" in vblob
    except subprocess.TimeoutExpired:
        rec["pass_"] = False
        rec["error"] = f"timeout {agent_timeout}s"
        rec["wall_s"] = round(time.time() - t0, 1)
    except Exception as e:
        rec["pass_"] = False
        rec["error"] = repr(e)[:240]
        rec["wall_s"] = round(time.time() - t0, 1)
    finally:
        run(["docker", "rm", "-f", cn], timeout=60)
    return rec


def tb_tasks():
    out = []
    for d in sorted(os.listdir(f"{ROOT}/tasks")):
        t = open(f"{ROOT}/tasks/{d}/task.toml").read()
        if "swe-bench" not in t and "model.patch" not in t:
            out.append(d)
    return out


def swe_tasks():
    out = []
    for d in sorted(os.listdir(f"{ROOT}/tasks")):
        t = open(f"{ROOT}/tasks/{d}/task.toml").read()
        if "swe-bench" in t or "model.patch" in t:
            out.append(d)
    return out


def build_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--tasks", default="")
    ap.add_argument("--suite", choices=["tb", "swe", "all"], default=None,
                    help="default: tb, or swe when --arm is set")
    ap.add_argument("-j", type=int, default=1)
    ap.add_argument("--out", default=None, help="results JSONL (default: results.jsonl, or <arm dir>/results.jsonl)")
    ap.add_argument("--fresh", action="store_true", help="ignore existing results file")
    arm = ap.add_argument_group("arm comparison (all off by default; FH_* env equivalents in brackets)")
    arm.add_argument("--arm", choices=fh_arms.ARMS, default=None, help="[FH_ARM]")
    arm.add_argument("--arm-dir", default=None, help="results/logs/patches root for the arm [FH_ARM_DIR]")
    arm.add_argument("--graff-bin", default=None,
                     help="Linux graff binary [FH_BIN_BASELINE / FH_BIN_BRANCH per arm, FH_GRAFF_BIN without --arm]")
    arm.add_argument("--invoke", choices=["p", "json"], default=None, help="[FH_INVOKE] default json for arms")
    arm.add_argument("--agents", type=int, default=None, help="swarm width N, 2..8 [FH_SWARM_AGENTS, default 6]")
    arm.add_argument("--model", default=None, help="[FH_GRAFF_MODEL]")
    arm.add_argument("--subagent-model", default=None, help="passed to graff --subagent-model [FH_SUBAGENT_MODEL]")
    arm.add_argument("--append", choices=["coached", "none"], default=None,
                     help="BENCH_APPEND on or off [FH_APPEND] default none for arms")
    arm.add_argument("--cred", choices=fh_arms.CRED_MODES, default=None,
                     help="credential to copy into the container [FH_CRED] default auto (xAI file / Kimi env)")
    arm.add_argument("--effort", default=None, help="json only: set_effort before the turn [FH_EFFORT]")
    arm.add_argument("--image-source", choices=["pack", "deepswe"], default=None, help="[FH_IMAGE_SOURCE]")
    arm.add_argument("--platform", default=None, help="docker run --platform [FH_DOCKER_PLATFORM]")
    arm.add_argument("--dry-run", action="store_true", help="print the resolved arm config and exit")
    return ap


def main():
    a = build_parser().parse_args()
    try:
        cfg = fh_arms.resolve_arm(a)
    except ValueError as e:
        sys.exit(str(e))
    # No arm, no arm flag and no arm env var: the original code path, byte for byte.
    legacy = cfg.arm is None and not any(getattr(a, k) for k in (
        "graff_bin", "invoke", "agents", "model", "subagent_model", "append", "cred", "effort",
        "image_source", "platform")) and not any(os.environ.get(k) for k in (
        "FH_CRED", "FH_INVOKE", "FH_SUBAGENT_MODEL", "FH_APPEND", "FH_EFFORT", "FH_IMAGE_SOURCE",
        "FH_DOCKER_PLATFORM"))
    suite = a.suite or ("swe" if cfg.arm else "tb")
    out_path = cfg.out
    if a.dry_run:
        shown = {k: v for k, v in vars(cfg).items()}
        shown["command"] = fh_arms.shell_command(cfg, cfg.append == "coached")
        shown["paths"] = vars(fh_arms.staging_paths())
        print(json.dumps(shown, indent=2))
        return
    if not os.path.isfile(cfg.graff_bin):
        sys.exit(f"missing linux graff at {cfg.graff_bin}")
    if cfg.cred in fh_arms.SUBSCRIPTION_ROUTES:
        # Fail before any container starts; the message never carries credential content.
        spec = fh_arms.credential_spec(cfg.cred)
        try:
            _, hours = fh_arms.container_credential(
                cfg.cred, Path(spec.host_path).read_bytes(),
                min_hours=float(os.environ.get("FH_CRED_MIN_HOURS") or fh_arms.DEFAULT_CRED_MIN_HOURS))
        except OSError:
            sys.exit(f"FH_CRED={cfg.cred}: credential file not found")
        except fh_arms.CredentialError as e:
            sys.exit(f"FH_CRED={cfg.cred}: {e}")
        print(f"credential {cfg.cred}: access token valid for {hours:.1f} h; container copy has no refresh token",
              flush=True)
    if a.tasks:
        tasks = a.tasks.split(",")
    elif suite == "swe":
        tasks = swe_tasks()
    elif suite == "all":
        tasks = tb_tasks() + swe_tasks()
    else:
        tasks = tb_tasks()
    done = set()
    if os.path.exists(out_path) and not a.fresh:
        for line in open(out_path):
            try:
                done.add(json.loads(line)["task"])
            except Exception:
                pass
    elif a.fresh and os.path.exists(out_path):
        os.remove(out_path)
    todo = [t for t in tasks if t not in done]
    print(f"{len(todo)} tasks to run ({len(done)} already done) → {out_path}", flush=True)
    if not legacy:
        print(f"arm={cfg.arm} bin={cfg.graff_bin} invoke={cfg.invoke} model={cfg.model} "
              f"subagent_model={cfg.subagent_model} agents={cfg.agents} append={cfg.append} cred={cfg.cred}",
              flush=True)
    os.makedirs(os.path.dirname(out_path) or ".", exist_ok=True)
    worker = run_task if legacy else functools.partial(run_arm_task, cfg=cfg)
    with open(out_path, "a") as out:
        with ThreadPoolExecutor(max_workers=max(1, a.j)) as ex:
            for rec in ex.map(worker, todo):
                out.write(json.dumps(rec) + "\n")
                out.flush()
                if rec.get("pass_") is None:
                    ok = "UNVERIFIED"
                else:
                    ok = "PASS" if rec.get("pass_") else "FAIL"
                print(
                    f"{ok} {rec['task']:32} wall={rec.get('wall_s', '-')}s "
                    f"exit={rec.get('agent_exit', '-')} calls={rec.get('calls', '-')} "
                    f"tools={rec.get('tool_calls', '-')} workers={rec.get('workers', '-')} "
                    f"${rec.get('list_usd', '-') } "
                    f"{rec.get('error') or rec.get('verify_tail', '')}",
                    flush=True,
                )
    recs = [json.loads(l) for l in open(out_path) if l.strip()]
    mx = suite_maxima(recs)
    print(
        f"\nmaxima  pass={mx['pass']}/{mx['n']}  "
        f"calls_max={mx['calls_max']}  tok_in_max={mx['tok_in_max']}  "
        f"cache_max={mx['tok_cached_max']}  cache_hit_max={mx['cache_hit_max']}  "
        f"list$_max={mx['list_usd_max']}  list$_sum={mx['list_usd_sum']}  "
        f"wall_max={mx['wall_max']}s",
        flush=True,
    )
    Path(out_path).with_suffix(".maxima.json").write_text(json.dumps(mx, indent=2) + "\n")


if __name__ == "__main__":
    main()
