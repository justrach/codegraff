"""Private, bounded native Graff runner for retained-worker roster comparisons.

This module records operational evidence, not fixture correctness. Missing or
unattributable evidence remains unknown rather than being imputed from labels.
"""
import json
import re
import subprocess
from pathlib import Path

from reader_adapters import controlled_env, object_rows, run_process
from subagent_split import graff_rows

ID = re.compile(r"\b[0-9a-fA-F]{32}\b")


def _terminal(events):
    return [e for e in events if e.get('type') == 'turn' and e.get('complete') is True]


def _calls(events, name):
    return [e for e in events if e.get('type') == 'tool_call' and e.get('name') == name]


def _success(events, call):
    ident = call.get('id')
    return ident is not None and any(e.get('id') == ident and
        e.get('type') in ('tool_result', 'tool_call_finished') and e.get('is_error') is False
        for e in events)


def _records(work):
    records = {}
    for path in (work / '.graff/sessions').glob('*/workers/*.json'):
        if path.is_symlink() or not ID.fullmatch(path.stem):
            continue
        try:
            rec = json.loads(path.read_text(encoding='utf-8'))
        except (OSError, ValueError):
            continue
        if (isinstance(rec, dict) and rec.get('id') == path.stem and rec.get('family')
                and rec.get('messages') and not rec.get('deleted')):
            records[path.stem] = rec
    return records


def _warm_id(events, records):
    # The id must be a native tool receipt, not the model's answer or a label.
    ids = set()
    for e in events:
        if e.get('type') != 'tool_result' or e.get('name') not in ('subagent', 'agent_output'):
            continue
        if e.get('is_error') is not False:
            continue
        text = e.get('text', '')
        if isinstance(text, str):
            ids.update(m.group(0) for m in ID.finditer(text) if m.group(0) in records)
    return next(iter(ids)) if len(ids) == 1 and len(records) >= 1 else None


def _trace_rows(work):
    paths = sorted((work / '.graff/traces').glob('*.jsonl'))
    # A private fresh workspace should have one invocation, never mix runs.
    return object_rows(paths[0]) if len(paths) == 1 else []


def _usage(rows, turns):
    """Use cumulative native counters to prove the follow-up usage boundary."""
    api = [r for r in rows if r.get('ev') == 'api']
    usage = [r for r in rows if r.get('ev') == 'usage']
    if len(turns) != 2 or not api or len(api) != len(usage):
        return None
    first, last = turns
    fields = ('api_calls', 'input_tokens', 'output_tokens')
    if any(type(t.get(k)) is not int or t[k] < 0 for t in turns for k in fields):
        return None
    if any(t.get('missing_usage_calls') != 0 or t.get('unreported_failed_attempts') != 0 for t in turns):
        return None
    if any(r.get('is_error') is not False for r in api):
        return None
    if any(r.get('from_sub') not in (True, False) or any(type(r.get(k)) is not int or r[k] < 0
           for k in ('input_tokens', 'output_tokens')) for r in usage):
        return None
    n = first['api_calls']
    if n > len(usage) or last['api_calls'] != len(usage):
        return None
    for k in ('input_tokens', 'output_tokens'):
        if first[k] != sum(r[k] for r in usage[:n]) or last[k] != sum(r[k] for r in usage):
            return None
    return usage[n:]


def _worker_reads(records):
    reads = {}
    for rec in records.values():
        for m in rec['messages']:
            if m.get('type') != 'function_call' or m.get('name') != 'read_file':
                continue
            ident, args = m.get('call_id'), m.get('arguments')
            try:
                path = (json.loads(args) if isinstance(args, str) else args)['path']
            except (ValueError, TypeError, KeyError):
                return None
            if not isinstance(ident, str) or not isinstance(path, str) or ident in reads:
                return None
            reads[ident] = path
    return reads


def _report(work, done):
    if len(done) != 1:
        return None
    ident = done[0].get('id')
    if not isinstance(ident, str) or not re.fullmatch(r'sa-[A-Za-z0-9_-]+', ident):
        return None
    path = work / '.graff/subagents' / (ident + '.md')
    if not path.is_file() or path.is_symlink():
        return None
    _, marker, report = path.read_text(encoding='utf-8').partition('\n\n## report\n\n')
    return report.strip() if marker else None


def _duplicate_reads(work, warm, follow, rows, initial=None, final=None):
    # Reconcile streamed calls and checkpoint-native calls by call ID; if
    # some worker history is not retained, require a complete trace count.
    safe = {'read_file', 'subagent', 'subagent_resume', 'agent_output',
            'agent_message', 'load_tool_schemas', 'attempt_completion'}
    tool_rows = [r for r in rows if r.get('ev') == 'tool']
    if not rows or any(r.get('name') not in safe for r in tool_rows):
        return None
    if any(r.get('is_error') for r in tool_rows if r.get('name') == 'read_file'):
        return None
    if initial is None or final is None:
        initial, final = {}, {}
    if any(final.get(key) != path for key, path in initial.items()):
        return None
    observed = [dict(initial), {k: v for k, v in final.items() if k not in initial}]
    for events, bucket in zip((warm, follow), observed):
        for c in _calls(events, 'read_file'):
            args, key = c.get('input'), c.get('id')
            if not isinstance(args, dict) or not isinstance(args.get('path'), str) or not isinstance(key, str):
                return None
            if key in bucket and bucket[key] != args['path']:
                return None
            bucket[key] = args['path']
    if (observed[0].keys() & observed[1].keys() or
            sum(map(len, observed)) != sum(r.get('name') == 'read_file' for r in tool_rows)):
        return None
    names = {p.name for p in work.glob('*.txt') if p.is_file()}
    def reads(bucket):
        result = []
        for raw in bucket.values():
            path = Path(raw)
            if path.is_absolute():
                try:
                    path = path.relative_to(work.resolve())
                except ValueError:
                    return None
            if len(path.parts) != 1:
                return None
            if path.name in names:
                result.append(path.name)
        return result
    a, b = map(reads, observed)
    return sum(name in set(a) for name in b) if a is not None and b is not None else None


def grade(work, events, code, wall, error, solo, warm_reads=None, provider=None, lead_model=None, worker_model=None):
    turns = _terminal(events)
    answers = [e.get('text', '') if isinstance(e.get('text'), str) else '' for e in turns[:2]]
    answers += [''] * (2 - len(answers))
    boundary = events.index(turns[0]) if turns else len(events)
    warm, follow = events[:boundary + 1], events[boundary + 1:]
    rows = _trace_rows(work)
    split = graff_rows(rows)
    children = split.get('child_events', [])
    ids = {c['id'] for c in children}
    warm_done = [e for e in warm if e.get('type') == 'agent_usage' and e.get('id') in ids and e.get('ok') is True]
    follow_done = [e for e in follow if e.get('type') == 'agent_usage' and e.get('id') in ids and e.get('ok') is True]
    records = _records(work)
    owned = _warm_id(warm, records)
    warm_usages = [e for e in warm if e.get('type') == 'agent_usage']
    warm_ok = bool(owned and len(warm_done) == len(warm_usages) == 1 and
                   len(_calls(warm, 'subagent')) == 1 and not _calls(warm, 'subagent_resume'))
    usage = [r for r in rows if r.get('ev') == 'usage']
    roots = [r for r in usage if r.get('from_sub') is False]
    workers = [r for r in usage if r.get('from_sub') is True]
    route = bool(roots and len(roots) + len(workers) == len(usage) and
        all(r.get('provider') == provider and r.get('model') == lead_model for r in roots) and
        all(r.get('provider') == provider and r.get('model') == worker_model for r in workers))
    if solo:
        route = route and not workers and not children and not _calls(events, 'subagent') and not _calls(events, 'subagent_resume')
    else:
        route = route and warm_ok and bool(workers) and len(children) >= 1
        if owned:
            rec = records[owned]
            route = route and rec.get('provider') == provider and rec.get('model') == worker_model
    resume = [c for c in _calls(follow, 'subagent_resume') if isinstance(c.get('input'), dict)
              and c['input'].get('task_id') == owned and c['input'].get('action', 'resume') == 'resume'
              and _success(follow, c)]
    fresh = [c for c in _calls(follow, 'subagent') if _success(follow, c)]
    spawned = _calls(follow, 'subagent') + _calls(follow, 'subagent_resume')
    continuation = 'unknown'
    if len(turns) == 2:
        if (solo or warm_ok) and not spawned and not any(e.get('type') == 'agent_usage' for e in follow):
            continuation = 'solo'
        elif warm_ok and len(resume) == 1 and len(spawned) == 1 and len(follow_done) == 1:
            continuation = 'reuse'
        elif warm_ok and len(fresh) == 1 and len(spawned) == 1 and len(follow_done) == 1 and follow_done[0].get('id') not in {e.get('id') for e in warm_done}:
            continuation = 'fresh'
    follow_usage = _usage(rows, turns)
    def total(selected):
        return sum(r['input_tokens'] + r['output_tokens'] for r in selected)
    root_tokens = total([r for r in follow_usage if r['from_sub'] is False]) if follow_usage is not None else None
    worker_tokens = total([r for r in follow_usage if r['from_sub'] is True]) if follow_usage is not None else None
    duration = None
    if len(turns) == 2 and all(isinstance(t.get('_elapsed_s'), (int, float)) for t in turns):
        duration = max(0, turns[1]['_elapsed_s'] - turns[0]['_elapsed_s'])
    final_reads = _worker_reads(records)
    if warm_reads is None and warm_ok and not spawned and not follow_done:
        warm_reads = final_reads  # no worker ran after the first turn
    return dict(answers=answers, wall_s=wall, follow_s=duration, valid_route=bool(route),
                warm_worker_answer=_report(work, warm_done), follow_worker_answer=_report(work, follow_done),
                roster_seen=any(r.get('ev') == 'worker_roster' for r in rows),
                continuation=continuation, warm_retained=warm_ok if not solo else None,
                duplicate_reads=_duplicate_reads(work, warm, follow, rows, warm_reads, final_reads) if len(turns) == 2 else None,
                calls=len(follow_usage) if follow_usage is not None else None,
                tokens=total(follow_usage) if follow_usage is not None else None,
                root_tokens=root_tokens, worker_tokens=worker_tokens,
                worker_count=len(children) if rows and 'children' in split else None,
                error=error or ('process_failed' if code != 0 else 'incomplete_turns' if len(turns) != 2 else None))


def run_graff(binary, work, dest, warm, follow, solo, tier, timeout, provider, lead_model, worker_model, roster=False):
    binary = str(Path(binary).resolve())
    work, dest = Path(work).resolve(), Path(dest).resolve()
    dest.mkdir(parents=True, exist_ok=True)
    env = controlled_env(dest, 'graff')
    if roster is not None:
        env['GRAFF_WORKER_ROSTER'] = '1' if roster else '0'
    names = [provider + '/' + lead_model, provider + '/' + worker_model]
    try:
        route = subprocess.check_output([str(binary), 'route', *names], cwd=work, env=env,
                                        text=True, stderr=subprocess.DEVNULL, timeout=20)
    except (OSError, subprocess.SubprocessError):
        return grade(work, [], None, 0, 'route_preflight_failed', solo)
    if not all('→ ' + name + ' · auth: OAuth/login · billing: subscription' in route for name in names):
        return grade(work, [], None, 0, 'subscription_route_unverified', solo)
    config_dir = work / '.harness'
    config_dir.mkdir(exist_ok=True)
    settings = config_dir / 'settings.json'
    if not settings.exists():
        settings.write_text('{"ai_title":false,"skills":{"codedbpro":false}}', encoding='utf-8')
    cmd = [str(binary), '--yolo', '--json', '--no-resume', '--no-orchestrator', '--model', names[0],
           '--subagent-model', worker_model, '--no-telemetry', '--learning-privacy', 'local',
           '--max-model-calls', '28', '--max-tool-calls', '20', '--max-run-tool-calls', '55']
    config = [(dict(type='set_service_tier', tier=tier), dict(type='fast', tier=tier, ok=True, applies=True)),
              (dict(type='set_effort', level='low'), dict(type='effort', level='low', ok=True, applies=True)),
              (dict(type='user', text=warm), dict(type='turn', complete=True))]
    snapshot = {}
    def checkpoint_at_boundary(event):
        if event.get('type') == 'turn':
            snapshot['reads'] = _worker_reads(_records(work))
    try:
        events, code, elapsed, error = run_process(cmd, work, dest, env, timeout, (config, follow), checkpoint_at_boundary)
    except OSError:
        return grade(work, [], None, 0, 'process_start_failed', solo)
    return grade(work, events, code, elapsed, error, solo, snapshot.get('reads'), provider, lead_model, worker_model)
