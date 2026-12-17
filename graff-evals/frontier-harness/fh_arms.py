"""Docker-free pieces of the DeepSWE arm comparison (used by fh_run.py, grade_swe.py, compare_arms.py).

* staging paths: env-configurable, /tmp defaults as documented in PROTOCOL.md
* arm resolution: baseline / branch-solo / branch-swarm -> binary, invocation, append
* `--json` event-log parsing into the same row fields the `-p` usage footer gives
* scratch stripping for collected patches (`.graff/` session state is not a change)
* subscription credential staging for the task container (refresh token removed)

Nothing here starts a container or calls a model.
"""
from __future__ import annotations

import base64
import hashlib
import json
import os
import re
import time
from dataclasses import dataclass, field
from pathlib import Path

HERE = Path(__file__).resolve().parent

ARMS = ("baseline", "branch-solo", "branch-swarm")
DEFAULT_SWARM_AGENTS = 6
# Two subscription routes reach a ChatGPT plan; each reads one record (see credential_spec).
SUBSCRIPTION_ROUTES = ("codex", "chatgpt-new")
CRED_MODES = ("auto", "none", "xai", "codex", "chatgpt-new")
DEFAULT_CRED_MIN_HOURS = 3.0


# ── staging paths ───────────────────────────────────────────────────────────

@dataclass(frozen=True)
class Paths:
    task_pack: str
    tb_tests: str
    deep_swe: str
    ca_bundle: str
    graff_bin: str          # the legacy single binary (no --arm)
    bin_baseline: str
    bin_branch: str
    stage: str | None


def staging_paths(env=None) -> Paths:
    """FH_STAGE moves every default under one durable dir; each FH_* path var still wins.

    Without FH_STAGE the defaults are the /tmp paths PROTOCOL.md documents.
    """
    env = os.environ if env is None else env
    stage = env.get("FH_STAGE") or None

    def pick(var, tmp_default, stage_rel):
        if env.get(var):
            return env[var]
        return os.path.join(stage, stage_rel) if stage else tmp_default

    graff_bin = pick("FH_GRAFF_BIN", "/tmp/graff-linux-x64", "bin/graff-linux-x64-main")
    return Paths(
        task_pack=pick("FH_TASK_PACK", "/tmp/frontier-harness-eval", "frontier-harness-eval"),
        tb_tests=pick("FH_TB_TESTS", "/tmp/tb-tests/original-tasks", "tb-tests/original-tasks"),
        deep_swe=pick("FH_DEEP_SWE", "/tmp/deep-swe", "deep-swe"),
        ca_bundle=pick("FH_CA_BUNDLE", "/tmp/fh-certs/ca-certificates.crt", "fh-certs/ca-certificates.crt"),
        graff_bin=graff_bin,
        bin_baseline=env.get("FH_BIN_BASELINE") or graff_bin,
        bin_branch=pick("FH_BIN_BRANCH", "/tmp/graff-linux-x64-branch", "bin/graff-linux-x64-branch"),
        stage=stage,
    )


# ── arms ────────────────────────────────────────────────────────────────────

@dataclass
class ArmConfig:
    arm: str | None            # None = legacy single-binary run (old defaults)
    graff_bin: str
    invoke: str                # "p" (graff -p) or "json" (graff --json, one request line)
    swarm: bool
    agents: int | None         # swarm width; None for single-agent arms
    model: str
    subagent_model: str | None
    append: str                # "coached" (BENCH_APPEND) or "none"
    cred: str
    effort: str | None
    image_source: str          # "pack" (task pack toml) or "deepswe" (deep-swe toml)
    docker_platform: str | None
    out: str
    run_root: str              # one dir per task: <run_root>/<task>/{meta.json,events.jsonl,...}
    extra: list = field(default_factory=list)


def runs_root(env=None) -> str:
    """Where per-run trace dirs live: FH_RUNS, else FH_STAGE/runs, else ./arms (gitignored)."""
    env = os.environ if env is None else env
    stage = staging_paths(env).stage
    return env.get("FH_RUNS") or (os.path.join(stage, "runs") if stage else str(HERE / "arms"))


def arm_root(arm: str, env=None, override: str | None = None) -> str:
    env = os.environ if env is None else env
    return override or env.get("FH_ARM_DIR") or os.path.join(runs_root(env), arm)


# Files in <run_root>/<task>/ (the trace a run keeps; scrub_traces.py publishes a subset).
RUN_FILES = {
    "meta": "meta.json",            # result row; written at start (status running) and at the end
    "events": "events.jsonl",       # complete --json stdout, streamed to disk as it arrives
    "stdout": "stdout.txt",         # -p stdout (when an arm is forced to --invoke p)
    "stderr": "stderr.txt",
    "request": "request.jsonl",     # the request line(s) the client wrote to graff's stdin first
    "raw_patch": "model.patch",     # /logs/artifacts/model.patch as collected
    "patch": "patch.diff",          # model.patch minus .graff/ scratch: what grade_swe.py grades
    "state": "graff-state",         # /app/.graff + /root/.graff (traces, sessions, worker reports)
    "grade": "grade.json",          # grade_swe.py row
    "grade_out": "grade-stdout.txt",  # full test.sh output
}


def _route_model(model: str, cred: str) -> str:
    """A bare model name gets the chosen subscription route's prefix, so the run cannot
    silently seat another provider that also catalogs the same name."""
    if model and "/" not in model and cred in SUBSCRIPTION_ROUTES:
        return f"{cred}/{model}"
    return model


def resolve_arm(args, env=None) -> ArmConfig:
    """Fold argparse values and FH_* env vars into one ArmConfig. Flags beat env.

    `args` needs: arm, graff_bin, invoke, agents, model, subagent_model, append, cred,
    effort, image_source, platform, out, arm_dir (any may be None).
    """
    env = os.environ if env is None else env
    paths = staging_paths(env)
    arm = getattr(args, "arm", None) or env.get("FH_ARM") or None
    if arm is not None and arm not in ARMS:
        raise ValueError(f"unknown arm {arm!r}; expected one of {', '.join(ARMS)}")
    cred = getattr(args, "cred", None) or env.get("FH_CRED") or "auto"
    if cred not in CRED_MODES:
        raise ValueError(f"unknown credential mode {cred!r}; expected one of {', '.join(CRED_MODES)}")

    if arm is None:
        default_bin = paths.graff_bin
    elif arm == "baseline":
        default_bin = paths.bin_baseline
    else:
        default_bin = paths.bin_branch
    graff_bin = getattr(args, "graff_bin", None) or default_bin

    swarm = arm == "branch-swarm"
    # Arms default to --json for all three so the tool surface is identical:
    # `-p` implies --lean (a slimmer tool catalog) and cannot carry a swarm turn.
    invoke = getattr(args, "invoke", None) or env.get("FH_INVOKE") or ("json" if arm else "p")
    if invoke not in ("p", "json"):
        raise ValueError("invoke must be 'p' or 'json'")
    if swarm and invoke != "json":
        raise ValueError("branch-swarm needs --invoke json: -p refuses slash commands")

    agents = None
    if swarm:
        raw = getattr(args, "agents", None) or env.get("FH_SWARM_AGENTS") or DEFAULT_SWARM_AGENTS
        agents = int(raw)
        if not 2 <= agents <= 8:
            raise ValueError("swarm agents must be 2..8 (graff clamps outside that range)")

    model = getattr(args, "model", None) or env.get("FH_GRAFF_MODEL") or ("gpt-6.2-astra" if arm else "grok-4.6")
    sub = getattr(args, "subagent_model", None) or env.get("FH_SUBAGENT_MODEL") or None
    model = _route_model(model, cred)
    sub = _route_model(sub, cred) if sub else None

    # BENCH_APPEND is task-shaped coaching the board never had (PROTOCOL.md): off for arms.
    append = getattr(args, "append", None) or env.get("FH_APPEND") or ("none" if arm else "coached")
    if append not in ("coached", "none"):
        raise ValueError("append must be 'coached' or 'none'")

    # deep-swe's task.toml names the images the board ran and its pinned tests expect; three
    # pack tags predate them (no go-ctrf-json-reporter etc.), so arms default to deepswe.
    image_source = getattr(args, "image_source", None) or env.get("FH_IMAGE_SOURCE") or ("deepswe" if arm else "pack")
    if image_source not in ("pack", "deepswe"):
        raise ValueError("image source must be 'pack' or 'deepswe'")

    if arm:
        run_root = arm_root(arm, env, getattr(args, "arm_dir", None))
        out = getattr(args, "out", None) or os.path.join(run_root, "results.jsonl")
    else:
        out = getattr(args, "out", None) or str(HERE / "results.jsonl")
        run_root = str(Path(out).with_suffix("")) + ".runs"
    return ArmConfig(
        arm=arm, graff_bin=graff_bin, invoke=invoke, swarm=swarm, agents=agents,
        model=model, subagent_model=sub, append=append, cred=cred,
        effort=getattr(args, "effort", None) or env.get("FH_EFFORT") or None,
        image_source=image_source,
        docker_platform=getattr(args, "platform", None) or env.get("FH_DOCKER_PLATFORM") or None,
        out=out, run_root=run_root,
        extra=(env.get("FH_GRAFF_EXTRA") or "").split(),
    )


def json_request_lines(cfg: ArmConfig, prompt: str) -> str:
    """stdin for `graff --json`: an optional effort control, then exactly one turn."""
    lines = []
    if cfg.effort:
        lines.append(json.dumps({"type": "set_effort", "level": cfg.effort}))
    if cfg.swarm:
        lines.append(json.dumps({"type": "swarm", "text": prompt, "agents": cfg.agents}))
    else:
        lines.append(json.dumps({"type": "user", "text": prompt}))
    return "\n".join(lines) + "\n"


def graff_argv(cfg: ArmConfig) -> list[str]:
    """argv after the binary, for `sh -c 'exec graff "$@"'`. The prompt for -p comes from
    /prompt.md and the append from /append.md, both expanded by the shell in the container."""
    argv = ["--model", cfg.model, "--yolo"]
    if cfg.invoke == "json":
        argv = ["--json", *argv]
    if cfg.subagent_model:
        argv += ["--subagent-model", cfg.subagent_model]
    return argv + list(cfg.extra)


def shell_command(cfg: ArmConfig, has_append: bool) -> str:
    """The exact `sh -c` script run in the container."""
    q = " ".join(_sh_quote(a) for a in graff_argv(cfg))
    app = ' --append-system-prompt "$(cat /append.md)"' if has_append else ""
    if cfg.invoke == "json":
        # stdin stays a live pipe held by the runner's client (fh_client.py), never a file:
        # graff offers ask_user under --json and reads the answer from stdin.
        return f"exec /usr/local/bin/graff {q}{app}"
    return f'exec /usr/local/bin/graff -p "$(cat /prompt.md)" {q}{app}'


def _sh_quote(s: str) -> str:
    return s if re.fullmatch(r"[A-Za-z0-9_./:=+-]+", s) else "'" + s.replace("'", "'\\''") + "'"


def row_meta(cfg: ArmConfig, version: str | None, bench_append_text: str) -> dict:
    """Fields every result row carries so a row is self-describing."""
    append_text = bench_append_text if cfg.append == "coached" else ""
    return {
        "arm": cfg.arm,
        "graff_version": version,
        "model": cfg.model,
        "subagent_model": cfg.subagent_model,
        "agents": cfg.agents,
        "invoke": cfg.invoke,
        "bench_append": cfg.append,
        "bench_append_sha256": hashlib.sha256(append_text.encode()).hexdigest()[:16] if append_text else None,
        "cred": cfg.cred,
        "effort": cfg.effort,
        "image_source": cfg.image_source,
    }


# ── --json event parsing ────────────────────────────────────────────────────

def parse_events(text: str) -> dict:
    """Derive row metrics from a `graff --json` stdout capture.

    Token and call totals come from the LAST `turn` event: it is a snapshot of the
    process-wide cost tally (root + every worker), the same tally the `-p` `[usage]`
    footer renders, so `calls`/`tok_*` mean the same thing on both paths. Root tool
    calls are the `tool_call_finished` events on the root stream; worker activity is
    only visible through `agent_usage` (one per finished worker).
    """
    events, bad = [], 0
    for line in text.splitlines():
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            ev = json.loads(line)
        except json.JSONDecodeError:
            bad += 1
            continue
        if isinstance(ev, dict):
            events.append(ev)
    by = lambda t: [e for e in events if e.get("type") == t]
    turns = by("turn")
    workers = [{k: e.get(k) for k in ("id", "ok", "duration_ms", "tool_calls", "context_tokens", "cache_read_tokens")}
               for e in by("agent_usage")]
    finished = by("tool_call_finished")
    root_tools = len(finished) if finished else len(by("tool_call"))
    worker_tools = sum(int(w.get("tool_calls") or 0) for w in workers)
    rec = {
        "events": len(events),
        "events_unparsed": bad,
        "turns": len(turns),
        "root_model_calls": len(by("model_call_started")),
        "root_tool_calls": root_tools,
        "root_tool_errors": sum(1 for e in finished if e.get("is_error")),
        "tool_rejected": len(by("tool_rejected")),
        "workers": len(workers),
        "workers_ok": sum(1 for w in workers if w.get("ok")),
        "worker_tool_calls": worker_tools,
        "tool_calls": root_tools + worker_tools,
        "agent_usage": workers,
        "event_errors": [str(e.get("message", ""))[:240] for e in by("error")][:10],
    }
    sw = by("swarm")
    if sw:
        rec["swarm_event"] = {k: sw[-1].get(k) for k in ("agents", "requested")}
    if turns:
        t = turns[-1]
        rec.update(
            calls=t.get("api_calls"),
            tok_in=t.get("input_tokens"),
            tok_cached=t.get("cache_read_tokens"),
            tok_out=t.get("output_tokens"),
            cost_usd=t.get("cost_usd"),
            tok_subscription_calls=t.get("subscription_calls"),
            tok_usage_complete=t.get("usage_complete"),
            tok_missing_usage_calls=t.get("missing_usage_calls"),
            turn_complete=t.get("complete"),
            final_text_tail=(t.get("text") or "")[-500:],
        )
    return rec


# ── patches ─────────────────────────────────────────────────────────────────

_DIFF_HDR = re.compile(rb"^diff --git a/(\S+) b/(\S+)", re.M)
SCRATCH_PREFIXES = (".graff/",)


def strip_scratch(patch: bytes, prefixes=SCRATCH_PREFIXES) -> bytes:
    """Drop whole file sections under graff's own session/worktree state."""
    starts = [m.start() for m in _DIFF_HDR.finditer(patch)]
    if not starts:
        return patch
    keep = [patch[:starts[0]]]
    for i, s in enumerate(starts):
        chunk = patch[s:starts[i + 1] if i + 1 < len(starts) else len(patch)]
        m = _DIFF_HDR.match(chunk)
        a, b = m.group(1).decode("utf-8", "replace"), m.group(2).decode("utf-8", "replace")
        if any(a.startswith(p) or b.startswith(p) for p in prefixes):
            continue
        keep.append(chunk)
    return b"".join(keep)


def sha256_file(path) -> str | None:
    try:
        return hashlib.sha256(Path(path).read_bytes()).hexdigest()
    except OSError:
        return None


# ── subscription credentials ────────────────────────────────────────────────
# Read from graff's source (origin/main and feat/swarm-followups are identical here):
#   codex:       $CODEX_HOME/auth.json, default $HOME/.codex/auth.json
#                (oauth.loadCodexAuthFrom / oauth_helpers.readCodexAuth: tokens.access_token,
#                 tokens.account_id; tokens.refresh_token + id_token only on refresh)
#   chatgpt-new: $HOME/.graff/credentials/chatgpt-new.json
#                (oauth_chatgpt.recordPath; legacy $HOME/.openai/credentials/graff-oauth.json is
#                 adopted on read; chatgpt-new-host-id is only used by `graff login`)
# Both routes REFRESH by spending a single-use refresh token and writing the rotated
# pair back to that file. A container that refreshed would burn the host's login and
# keep the new token in a container that is deleted afterwards, and parallel containers
# would race on one token. So the container copy carries an empty refresh_token: graff
# then never refreshes (refresh.len == 0 returns the on-disk access token), and a run
# whose access token expires fails with an auth error instead of touching the login.

@dataclass(frozen=True)
class CredSpec:
    route: str
    host_path: str
    container_path: str
    container_dirs: tuple


def credential_spec(route: str, env=None) -> CredSpec:
    env = os.environ if env is None else env
    home = env.get("HOME") or os.path.expanduser("~")
    if route == "codex":
        host = os.path.join(env.get("CODEX_HOME") or os.path.join(home, ".codex"), "auth.json")
        return CredSpec(route, env.get("FH_CODEX_AUTH") or host, "/root/.codex/auth.json", ("/root/.codex",))
    if route == "chatgpt-new":
        host = os.path.join(home, ".graff", "credentials", "chatgpt-new.json")
        return CredSpec(route, env.get("FH_CHATGPT_RECORD") or host,
                        "/root/.graff/credentials/chatgpt-new.json", ("/root/.graff", "/root/.graff/credentials"))
    raise ValueError(f"no subscription credential for route {route!r}")


class CredentialError(Exception):
    """Raised with a message that never includes credential content."""


def _jwt_exp(token: str) -> int | None:
    try:
        payload = token.split(".")[1]
        payload += "=" * (-len(payload) % 4)
        v = json.loads(base64.urlsafe_b64decode(payload.encode()))
        exp = v.get("exp")
        return int(exp) if isinstance(exp, (int, float)) else None
    except Exception:
        return None


def container_credential(route: str, raw: bytes, now: float | None = None,
                         min_hours: float = DEFAULT_CRED_MIN_HOURS) -> tuple[bytes, float]:
    """The bytes to place in the container (refresh token blanked) and hours of access left.

    Raises CredentialError (content-free message) when the record is unusable or the
    access token has less than `min_hours` left.
    """
    now = time.time() if now is None else now
    try:
        obj = json.loads(raw)
    except Exception:
        raise CredentialError(f"{route} credential is not valid JSON") from None
    if not isinstance(obj, dict):
        raise CredentialError(f"{route} credential is not a JSON object")
    if route == "codex":
        tokens = obj.get("tokens")
        if not isinstance(tokens, dict) or not tokens.get("access_token"):
            raise CredentialError("codex auth.json has no tokens.access_token")
        exp = _jwt_exp(tokens["access_token"])
        tokens["refresh_token"] = ""
    elif route == "chatgpt-new":
        if not obj.get("access_token"):
            raise CredentialError("chatgpt-new record has no access_token")
        if "chatgpt.tokens.use.direct" not in (obj.get("scopes") or []):
            raise CredentialError("chatgpt-new record lacks the plan scope")
        exp = obj.get("expires_at") if isinstance(obj.get("expires_at"), (int, float)) and obj.get("expires_at") else None
        exp = int(exp) if exp else _jwt_exp(obj["access_token"])
        obj["refresh_token"] = ""
    else:
        raise CredentialError(f"no subscription credential for route {route!r}")
    if exp is None:
        raise CredentialError(f"{route} access token has no readable expiry")
    hours = (exp - now) / 3600.0
    if hours < min_hours:
        raise CredentialError(
            f"{route} access token has {hours:.1f} h left, under the {min_hours:g} h floor "
            f"(FH_CRED_MIN_HOURS); refresh the login on the host first")
    return json.dumps(obj).encode(), hours
