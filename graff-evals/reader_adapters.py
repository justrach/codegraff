"""Bounded process and native evidence helpers for the roster grid."""
import collections
import json
import os
from pathlib import Path
import queue
import re
import signal
import subprocess
import sys
import threading
import time

SAFE_ID = re.compile(r"[A-Za-z0-9_-]{1,80}\Z")
CONTROLLED = ("HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "XDG_CONFIG_HOME", "CODEX_HOME")

def controlled_env(artifact, harness):
    env = {key: os.environ[key] for key in CONTROLLED if key in os.environ}
    env.update(PATH=os.pathsep.join(dict.fromkeys((str(Path(sys.executable).parent), "/usr/bin", "/bin"))),
               NO_COLOR="1", DO_NOT_TRACK="1", GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
    if harness == "graff":
        mcp_config = artifact / "mcp-off.json"
        mcp_config.write_text('{"mcpServers":{}}', encoding="utf-8")
        env.update(GRAFF_MCP_CONFIG=str(mcp_config), GRAFF_NO_TELEMETRY="1", GRAFF_FLEET="off",
                   GRAFF_LEARN_AUTO="off", GRAFF_BEHAVIOR_UPLOAD="off", GRAFF_NO_UPDATE_CHECK="1",
                   GRAFF_AUTO_ISOLATE="off", GRAFF_NO_SMOLIFY="1", GRAFF_NO_CODEDB_GUARD="1")
    else:
        if os.environ.get("FX_HOME"):
            env["FX_HOME"] = os.environ["FX_HOME"]
        env.update(FX_AUTO_UPGRADE="0", FX_MAX_AGENT_STEPS="16", FX_SOUND="off",
                   FX_TRACE_LOG=str(artifact / "fx.trace"), FX_TRACE_SCOPES="subagent,mailbox,turn")
    return env


def fx_preflight(binary, root, tier, provider, lead_model, worker_model):
    env = controlled_env(root, 'fx')
    env.update(FX_PROVIDER=provider, FX_MODEL=lead_model, FX_ULTRAFAST='1' if tier == 'ultrafast' else '0')
    def query(*args):
        return json.loads(subprocess.check_output([binary, *args, '--json'], cwd=root, env=env,
                          stderr=subprocess.DEVNULL, timeout=20))
    try:
        status, mcp, catalog = query('status'), query('mcp', 'list'), query('models')
    except (OSError, ValueError, subprocess.SubprocessError):
        return False, None
    if not isinstance(status, dict) or status.get('model') != lead_model or not isinstance(mcp, dict) or mcp.get('servers') != []:
        return False, None
    if str(status.get('auth', '')).casefold() != (provider + ' subscription').casefold():
        return False, None
    rows = catalog.get('models') if isinstance(catalog, dict) else catalog
    by_name = {r.get('id'): r for r in rows if isinstance(r, dict)} if isinstance(rows, list) else {}
    if lead_model not in by_name or worker_model not in by_name:
        return False, None
    capabilities = by_name[lead_model]
    if tier == 'ultrafast' and (status.get('ultrafast_requested') is False or capabilities.get('supports_ultrafast') is False):
        return False, None  # choose a matched tier explicitly
    if tier == 'fast' and capabilities.get('supports_fast') is False:
        return False, None
    return True, tier  # requested tier; observed service metadata is separately nullable


def object_rows(path):
    if not path.is_file():
        return []
    out = []
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        try:
            row = json.loads(line)
        except ValueError:
            continue
        if isinstance(row, dict):
            out.append(row)
    return out


def tokens(row):
    return {key: row.get(key) for key in ("input_tokens", "output_tokens", "cache_read_tokens")}


def common(tier, code=None, elapsed=None, terminal=None, error=None):
    return dict(requested_tier=tier, root_tier_ack=None, root_observed_tier=None,
                worker_requested_tier="default", root_model=None, root_provider=None,
                workers=[], exit_code=code, turn_complete=False, wall_s=elapsed,
                prompt_to_turn_s=terminal, failure=error, timing=None)


def kill_and_wait(proc):
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    proc.wait()


def run_process(command, workspace, artifact, env, timeout, recipe=None, on_control=None):
    """Stream stdout privately; record the timestamp when each complete line arrives."""
    start = time.monotonic()
    deadline = start + timeout
    events, error = [], None
    prompt_at = None if recipe is not None else start
    with (artifact / "stderr.log").open("wb") as stderr, (artifact / "events.jsonl").open("wb") as raw:
        with subprocess.Popen(command, cwd=workspace, env=env, start_new_session=True,
                              stdin=subprocess.PIPE if recipe else subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=stderr) as proc:
            inbox = queue.Queue()

            def collect():
                try:
                    for line in proc.stdout:
                        inbox.put((time.monotonic(), line))
                finally:
                    inbox.put(None)

            thread = threading.Thread(target=collect, daemon=True)
            thread.start()

            def send(row):
                proc.stdin.write((json.dumps(row) + "\n").encode())
                proc.stdin.flush()

            def receive():
                try:
                    item = inbox.get(timeout=max(0, deadline - time.monotonic()))
                except queue.Empty:
                    raise TimeoutError from None
                if item is None:
                    return None
                stamp, line = item
                raw.write(line)
                try:
                    event = json.loads(line)
                except ValueError:
                    return {}
                if not isinstance(event, dict):
                    return {}
                event = {**event, "_elapsed_s": stamp - start, "_prompt_s": stamp - prompt_at if prompt_at else None}
                events.append(event)
                return event

            try:
                if recipe:
                    config, prompt = recipe
                    for command_row, wanted in config:
                        send(command_row)
                        while True:
                            event = receive()
                            if event is None or event.get("type") == "error":
                                raise ValueError("control_rejected")
                            if event.get("type") == wanted["type"]:
                                if not all(event.get(k) == v for k, v in wanted.items()):
                                    raise ValueError("control_not_applied")
                                if on_control is not None:
                                    on_control(event)
                                break
                    prompt_at = time.monotonic()
                    send(dict(type="user", text=prompt))
                    proc.stdin.close()
                while receive() is not None:
                    pass
                proc.wait(timeout=max(0, deadline - time.monotonic()))
            except (TimeoutError, subprocess.TimeoutExpired):
                error = "timeout"
                kill_and_wait(proc)
            except (ValueError, BrokenPipeError) as exc:
                error = str(exc) if isinstance(exc, ValueError) else "closed_input"
                kill_and_wait(proc)
            except BaseException:
                kill_and_wait(proc)
                raise
            finally:
                thread.join(timeout=2)
                # Keep already-read trailing events on failure for local diagnosis only.
                while not inbox.empty():
                    item = inbox.get_nowait()
                    if item:
                        raw.write(item[1])
    return events, proc.returncode, time.monotonic() - start, error


def unique_route(rows):
    resolvable = {(row.get("provider"), row.get("model")) for row in rows}
    return resolvable.pop() if len(resolvable) == 1 else (None, None)


def span_metrics(spans, turn_end_ms, boundary):
    if not spans or any(w["start_ms"] is None or w["end_ms"] is None for w in spans):
        return None
    starts = [w["start_ms"] for w in spans]
    ends = [w["end_ms"] for w in spans]
    durations = [end - start for start, end in zip(starts, ends)]
    first, last = min(starts), max(ends)
    critical = last - first
    return {
        "boundary": boundary,
        "first_worker_s": first / 1000,
        "spawn_spread_s": (max(starts) - first) / 1000,
        "slowest_worker_s": max(durations) / 1000,
        "worker_critical_s": critical / 1000,
        "overlap_ratio": sum(durations) / critical if critical > 0 else None,
        "integration_s": (turn_end_ms - last) / 1000 if turn_end_ms is not None and turn_end_ms >= last else None,
    }


def observed_tier(row):
    # Only accept explicit reported service metadata, not an ack, a requested
    # speed, a model ladder rung named `tier`, or an inferred decode rate.
    value = row.get("observed_service_tier")
    if value in ("priority", "fast"):
        return "fast"
    return value if value in ("default", "ultrafast") else None


FX_ROUTE = re.compile(r"^\d+ \[subagent\] child turn routed child_id=(\S+) provider=(\S+) model=(\S+) effort=(\S+)$")
FX_START = re.compile(r"^(\d+) \[subagent\] event=trace_identity .*?child_id=(\S+) parent_id=(\S+) work_id=(\S+)$")
FX_QUEUED = re.compile(r"^(\d+) \[mailbox\] event=report_queued .*?from=(\S+) work=(\S+) .*$")


def fx_evidence(result, lines, reports, tier, code, elapsed, error, epoch_ms, *, turn_start=None):
    term_s = result.get("_elapsed_s")
    out = common(tier, code, elapsed, term_s, error)
    if out["failure"] is None and not result:
        out["failure"] = "no_terminal_event"
    elif out["failure"] is None and result.get("exit_code") != 0:
        native_error = result.get("error")
        out["failure"] = (native_error if native_error in ("UltrafastUnavailable", "FastUnavailable", "MissingCredentials")
                          else "fx_failed")
    out["worker_requested_tier"] = None  # fx has no per-message speed override.
    complete = result.get("exit_code") == 0 and bool(result.get("final_output")) and not result.get("partial")
    provider = result.get("resolved_provider")
    # Direct subscriptions may omit the resolved route in the result. Only
    # accept the native start for this same successful session and model.
    if (provider is None and complete and turn_start and result.get("session_id")
            and turn_start.get("session_id") == result["session_id"]
            and turn_start.get("model") == result.get("model")):
        provider = turn_start.get("provider")
    out.update(turn_complete=complete, root_model=result.get("model"), root_provider=provider,
               root_observed_tier=observed_tier(result), root_steps=result.get("steps"))
    route, starts, ends = collections.defaultdict(list), collections.defaultdict(dict), collections.defaultdict(dict)
    for line in lines:
        if match := FX_ROUTE.fullmatch(line):
            ident, provider, model, _ = match.groups()
            route[ident].append(dict(provider=provider, model=model))
        if match := FX_START.fullmatch(line):
            stamp, ident, parent, work = match.groups()
            if parent == result.get("session_id"):
                starts[ident][work] = int(stamp)
        if match := FX_QUEUED.fullmatch(line):
            stamp, ident, work = match.groups()
            ends[ident].setdefault(work, int(stamp))
    for row in result.get("subagents", []):
        ident = row.get("id")
        provider, model = unique_route(route[ident])
        work = starts[ident]
        start, end = None, None
        if len(work) == 1:
            work_id, start = next(iter(work.items()))
            end = ends[ident].get(work_id)
        ok, report = reports.get(ident, (False, ""))
        out["workers"].append(dict(label=row.get("name"), provider=provider, model=model,
                                   ok=ok, report=report, calls=None, tool_calls=None, observed_tier=None,
                                   usage=tokens(row.get("usage") or {}),
                                   start_ms=start - epoch_ms if start is not None else None,
                                   end_ms=end - epoch_ms if end is not None else None))
    out["timing"] = span_metrics(out["workers"], term_s * 1000 if term_s is not None else None,
                                 "child execution entry to native report queued (upper bound); since process start")
    return out
