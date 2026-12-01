"""Two-turn fx adapter. Receipts are private; missing evidence stays unknown."""
import json
import os
from pathlib import Path
import subprocess
import time

from reader_adapters import (SAFE_ID, FX_ROUTE, FX_START,
                             controlled_env, fx_evidence, run_process)


_SPEED = {"default": ["--no-fast", "--no-ultrafast"],
          "fast": ["--fast", "--no-ultrafast"], "ultrafast": ["--ultrafast"]}
_KEYS = ("input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens")


def _usage(value):
    if not isinstance(value, dict):
        return None
    out = {k: value.get(k) for k in _KEYS}
    if any(type(out[k]) is not int or out[k] < 0 for k in _KEYS[:2]):
        return None
    return out


def _sum_usage(rows):
    if any(row is None for row in rows):
        return None
    return {k: sum(row[k] for row in rows) if all(type(row.get(k)) is int for row in rows)
            else None for k in _KEYS}


def _turn(binary, work, dest, prompt, tier, timeout, provider, lead_model, session=None):
    dest.mkdir(mode=0o700)
    env = controlled_env(dest, "fx")
    speed = _SPEED[tier]
    command = [str(binary), "ask", "--full-access", "--provider", provider, "--provider-strict", "--model", lead_model,
               "--effort", "low", *speed, "--stream-events", "--no-color", "--timeout", "15"]
    if session is not None:
        command += ["--resume", session]
    command += ["--", prompt]
    epoch = time.time_ns() // 1_000_000
    events, code, elapsed, error = run_process(command, work, dest, env, timeout)
    result = next((e for e in reversed(events) if e.get("type") == "result"), {})
    start = next((e for e in events if e.get("type") == "turn_start"), None)
    trace = dest / "fx.trace"
    lines = trace.read_text(encoding="utf-8", errors="replace").splitlines() if trace.is_file() else None
    evidence = fx_evidence(result, lines or [], {}, tier, code, elapsed, error, epoch, turn_start=start)
    return result, evidence, lines, env


def _children(binary, work, dest, result, lines, env, deadline, provider, worker_model):
    """Require both per-turn native usage and matching saved child identity."""
    session = result.get("session_id")
    rows = result.get("subagents", [])
    if lines is None or not isinstance(rows, list) or not isinstance(session, str) or not SAFE_ID.fullmatch(session):
        return None
    ids, workers = set(), []
    inspect_env = {k: v for k, v in env.items() if not k.startswith("FX_TRACE")}
    for row in rows:
        if not isinstance(row, dict):
            return None
        ident, name = row.get("id"), row.get("name")
        if (not isinstance(ident, str) or not SAFE_ID.fullmatch(ident) or ident in ids or
                not isinstance(name, str) or not SAFE_ID.fullmatch(name)):
            return None
        ids.add(ident)
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError
        try:
            raw = subprocess.check_output([str(binary), "session", session + "/" + name, "--json"],
                                          cwd=work, env=inspect_env, stderr=subprocess.DEVNULL,
                                          timeout=min(20, remaining))
            record = json.loads(raw)
        except subprocess.TimeoutExpired:
            raise TimeoutError from None
        except (subprocess.SubprocessError, ValueError):
            return None
        if not isinstance(record, dict) or record.get("id") != ident or record.get("kind") != "session_detail":
            return None
        (dest / ("worker-" + ident + ".json")).write_text(json.dumps(record), encoding="utf-8")
        identity = any((m := FX_START.fullmatch(line)) and m.group(2) == ident and m.group(3) == session
                       for line in lines)
        routes = {(m.group(2), m.group(3), m.group(4)) for line in lines
                  if (m := FX_ROUTE.fullmatch(line)) and m.group(1) == ident}
        workers.append({"id": ident, "route_ok": identity and routes == {(provider, worker_model, "low")},
                        "usage": _usage(row.get("usage")), "record": record})
    # Trace-only children cannot be silently omitted from the native usage ledger.
    trace_ids = {m.group(2) for line in lines if (m := FX_START.fullmatch(line)) and m.group(3) == session}
    route_ids = {m.group(1) for line in lines if (m := FX_ROUTE.fullmatch(line))}
    if trace_ids != ids or route_ids != ids:
        return None
    return workers


def _root_record(binary, work, dest, result, env, deadline):
    session = result.get('session_id')
    if not isinstance(session, str) or not SAFE_ID.fullmatch(session):
        return None
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise TimeoutError
    try:
        raw = subprocess.check_output([str(binary), 'session', session, '--json'], cwd=work,
            env={k: v for k, v in env.items() if not k.startswith('FX_TRACE')},
            stderr=subprocess.DEVNULL, timeout=min(20, remaining))
        record = json.loads(raw)
    except subprocess.TimeoutExpired:
        raise TimeoutError from None
    except (subprocess.SubprocessError, ValueError):
        return None
    if not isinstance(record, dict) or record.get('kind') != 'session_detail' or record.get('id') != session:
        return None
    (dest / 'root.json').write_text(json.dumps(record), encoding='utf-8')
    return record


def _history(record):
    if not isinstance(record, dict) or record.get('kind') != 'session_detail':
        return None
    history = record.get('history')
    return history if isinstance(history, list) else None


def _reads(items, work):
    """Return direct fixture reads only when every call and result is accounted for."""
    safe = {'subagent', 'agent_output', 'agent_message', 'subagent_resume',
            'load_tool_schemas', 'attempt_completion'}
    reads, names = [], []
    fixture_names = {p.name for p in Path(work).glob('*.txt') if p.is_file() and not p.is_symlink()}
    for item in items:
        if not isinstance(item, dict) or item.get('kind') != 'assistant':
            return None
        ex = item.get('execution')
        if not isinstance(ex, dict) or ex.get('schema_version') != 3 or not isinstance(ex.get('tool_steps'), list):
            return None
        for step in ex['tool_steps']:
            if not isinstance(step, dict) or not isinstance(step.get('tool_calls'), list) or not isinstance(step.get('tool_results'), list):
                return None
            calls, results = step['tool_calls'], step['tool_results']
            if any(not isinstance(x, dict) for x in calls + results):
                return None
            ids = [c.get('id') for c in calls]
            result_ids = [r.get('tool_call_id') for r in results]
            if (any(not isinstance(i, str) or not i for i in ids + result_ids) or
                    len(set(ids)) != len(ids) or len(set(result_ids)) != len(result_ids) or set(ids) != set(result_ids)):
                return None
            by_id = {r['tool_call_id']: r for r in results}
            for call in calls:
                name = call.get('name')
                if not isinstance(name, str) or by_id[call['id']].get('status') not in ('success', 'completed', 'ok'):
                    return None
                names.append(name)
                tool = name.lower().split('.')[-1]
                args = call.get('tool_arguments', call.get('arguments_json', call.get('arguments', call.get('input'))))
                if isinstance(args, str):
                    try:
                        args = json.loads(args)
                    except ValueError:
                        return None
                if not isinstance(args, dict):
                    return None
                if tool == 'read_file':
                    path = args.get('path')
                    if not isinstance(path, str) or not path:
                        return None
                    p = Path(path)
                    if p.is_absolute():
                        try:
                            p = p.relative_to(Path(work).resolve())
                        except ValueError:
                            return None
                    if len(p.parts) != 1 or p.name in ('.', '..'):
                        return None
                    if p.suffix == '.txt':
                        if p.name not in fixture_names:
                            return None
                        reads.append(p.name)
                elif tool not in safe:
                    return None
    return reads, names


def _duplicate_reads(work, turns, roots, children):
    if len(turns) != 2 or len(roots) != 2 or len(children) != 2 or any(c is None for c in children):
        return None
    histories = [_history(r) for r in roots]
    if any(h is None for h in histories) or len(histories[0]) != 1 or len(histories[1]) != 2 or histories[1][:1] != histories[0]:
        return None
    groups = [[histories[0][0]], [histories[1][1]]]
    for i in range(2):
        parsed = _reads(groups[i], work)
        ledger = turns[i][0].get('tool_calls')
        if (parsed is None or not isinstance(ledger, list) or
                any(not isinstance(r, dict) or not isinstance(r.get('name'), str) or
                    r.get('status') not in ('success', 'completed', 'ok') for r in ledger) or
                sorted(parsed[1]) != sorted(r['name'] for r in ledger)):
            return None
    previous = {}
    for i, workers in enumerate(children):
        for worker in workers:
            hist = _history(worker.get('record'))
            if hist is None:
                return None
            old = previous.get(worker['id'])
            if old is None:
                if len(hist) != 1:
                    return None
                new = hist
            else:
                if len(hist) != len(old) + 1 or hist[:len(old)] != old:
                    return None
                new = hist[len(old):]
            groups[i].extend(new)
            previous[worker['id']] = hist
    parsed = [_reads(group, work) for group in groups]
    if any(p is None for p in parsed):
        return None
    warm = set(parsed[0][0])
    return sum(name in warm for name in parsed[1][0])


def _worker_answers(children):
    """Expose a single verified worker report per turn, never a label-derived answer."""
    answers = [None, None]
    if len(children) != 2 or any(c is None for c in children) or len(children[0]) > 1:
        return answers
    if children[0]:
        first = _history(children[0][0].get('record'))
        if not children[0][0].get('route_ok') or first is None or len(first) != 1:
            return answers
    baseline = {}
    for i, workers in enumerate(children):
        if len(workers) != 1:
            continue
        worker = workers[0]
        hist = _history(worker.get('record'))
        if not worker.get('route_ok') or hist is None:
            continue
        old = baseline.get(worker['id'])
        if old is None:
            if len(hist) != 1:
                continue
        elif len(hist) != len(old) + 1 or hist[:len(old)] != old:
            continue
        baseline[worker['id']] = hist
        item = hist[-1]
        if isinstance(item, dict) and item.get('kind') == 'assistant' and isinstance(item.get('assistant'), str):
            answers[i] = item['assistant']
    return answers


def run_fx(binary, work, dest, warm, follow, solo, tier, timeout, provider, lead_model, worker_model):
    """Run a saved session twice; the caller performs fx_preflight first."""
    started = time.monotonic()
    out = dict(answers=[], wall_s=None, follow_s=None, valid_route=False,
               continuation="unknown", duplicate_reads=None, calls=None, tokens=None,
               root_tokens=None, worker_tokens=None, worker_count=None, error=None,
               warm_worker_answer=None, follow_worker_answer=None)
    dest = Path(dest).resolve()
    repo = Path(__file__).resolve().parent.parent
    if dest == repo or repo in dest.parents:
        out.update(error="nonprivate_destination", wall_s=time.monotonic() - started)
        return out
    if tier not in _SPEED or timeout <= 0:
        out.update(error="invalid_options", wall_s=time.monotonic() - started)
        return out
    try:
        dest.mkdir(mode=0o700, parents=True, exist_ok=True)
        os.chmod(dest, 0o700)
        turns, children, roots = [], [], []
        # Route pin only: worker creation and task allocation remain native model decisions.
        pin = "\n\nThroughout this session, any native reader uses " + worker_model + ", low effort and default speed."
        for index, prompt in enumerate((warm, follow)):
            remaining = timeout - (time.monotonic() - started)
            if remaining <= 0:
                out["error"] = "timeout"
                break
            session = turns[0][0].get("session_id") if index else None
            if index and (not isinstance(session, str) or not SAFE_ID.fullmatch(session)):
                out["error"] = "missing_session"
                break
            before = time.monotonic()
            result, evidence, lines, env = _turn(binary, work, dest / ("warm" if index == 0 else "follow"),
                                                   prompt + (pin if not solo and not index else ""), tier, remaining, provider, lead_model, session)
            if index:
                out["follow_s"] = time.monotonic() - before
            turns.append((result, evidence))
            answer = result.get("final_output")
            out["answers"].append(answer if evidence["turn_complete"] and isinstance(answer, str) else "")
            if evidence.get("failure") or not evidence["turn_complete"] or evidence.get("exit_code") != 0:
                out["error"] = evidence.get("failure") or "incomplete_turn"
                break
            if index and result.get("session_id") != session:
                out["error"] = "session_mismatch"
                break
            children.append(_children(binary, work, dest / ("warm" if index == 0 else "follow"), result, lines, env, started + timeout, provider, worker_model))
            roots.append(_root_record(binary, work, dest / ("warm" if index == 0 else "follow"), result, env, started + timeout))
        if len(turns) == 2 and len(children) == 2:
            out['duplicate_reads'] = _duplicate_reads(work, turns, roots, children)
            out['warm_worker_answer'], out['follow_worker_answer'] = _worker_answers(children)
            roots_ok = all(e["root_provider"] == provider and e["root_model"] == lead_model
                           and e.get("root_observed_tier") in (None, tier) for _, e in turns)
            if all(c is not None for c in children):
                a, b = children
                out["worker_count"] = len(b)
                if solo:
                    out["continuation"] = "solo" if not a and not b else "unknown"
                    workers_ok = not a and not b
                else:
                    workers_ok = len(a) == 1 and all(w["route_ok"] for w in a + b)
                    if workers_ok and not b:
                        out["continuation"] = "solo"
                    elif workers_ok and len(b) == 1:
                        old, new = {w["id"] for w in a}, {w["id"] for w in b}
                        if old == new:
                            out["continuation"] = "reuse"
                        elif old.isdisjoint(new):
                            out["continuation"] = "fresh"
                out["valid_route"] = bool(roots_ok and workers_ok)
                out["observed_tier"] = turns[1][1].get('root_observed_tier')
                child_usage = _sum_usage([w["usage"] for w in b])
                root_usage = _usage(turns[1][0].get("usage"))
                for key, usage in (("root_tokens", root_usage), ("worker_tokens", child_usage),
                                   ("tokens", _sum_usage([root_usage, child_usage]))):
                    if usage is not None:
                        out[key] = usage['input_tokens'] + usage['output_tokens']
    except TimeoutError:
        out["error"] = "timeout"
    except (OSError, ValueError, TypeError):
        out["error"] = "adapter_error"
    finally:
        out["wall_s"] = time.monotonic() - started
    return out
