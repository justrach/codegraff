"""Small executable repairs. Each shortcut passes the visible example but fails a counterexample."""

from textwrap import indent


def cases():
    # slug, contract, broken body, partial fix, reference body, (input, result) examples
    yield ('resume',
           'Given chronological [job, state] events, return sorted job names whose last state '
           'is interrupted. A later cancellation, completion or restart supersedes it.',
           'return []',
           'return sorted({j for j, s in rows if s == "interrupted"})',
           'return sorted(j for j, s in dict(rows).items() if s == "interrupted")',
           [([['x', 'interrupted']], ['x']),
            ([['b', 'interrupted'], ['a', 'interrupted'], ['b', 'done'], ['c', 'interrupted'],
              ['a', 'interrupted'], ['c', 'cancelled']], ['a']),
            ([['q', 'interrupted'], ['q', 'running'], ['z', 'interrupted'], ['d', 'interrupted']], ['d', 'z'])])
    yield ('receipts',
           'Given [device, operation, payload] deliveries, return payloads in order of first '
           'delivery per (device, operation). Ignore repeats even with different payloads.',
           'return [r[2] for r in rows]',
           'seen = set()\nreturn [p for d, o, p in rows if o not in seen and not seen.add(o)]',
           'seen = {}\nfor d, o, p in rows:\n    seen.setdefault((d, o), p)\nreturn list(seen.values())',
           [([['a', 1, 'x'], ['a', 1, 'x']], ['x']),
            ([['a', 2, 'x'], ['b', 2, 'y'], ['a', 2, 'z']], ['x', 'y']),
            ([['a', 1, 'x'], ['a', 2, 'x']], ['x', 'x'])])
    yield ('fallback',
           'Classify each [outcome, message] as pass for ok, block for test_failure, or for '
           'infra retry only if the message mentions ENOSPC or no space left (case insensitive), '
           'otherwise block. Test failures must never retry.',
           'return ["pass" if s == "ok" else "block" for s, m in rows]',
           'return ["retry" if "ENOSPC" in m else "block" for s, m in rows]',
           'return ["pass" if s == "ok" else "retry" if s == "infra" and any(\n'
           '    x in m.lower() for x in ("enospc", "no space left")) else "block" for s, m in rows]',
           [([['infra', 'ENOSPC']], ['retry']),
            ([['test_failure', 'ENOSPC'], ['ok', 'enospc'], ['infra', 'Disk: NO space Left']], ['block', 'pass', 'retry']),
            ([['infra', 'enospc'], ['infra', 'io error']], ['retry', 'block'])])
    yield ('freshness',
           'From chronological [event, revision] pairs report whether the current revision has '
           'passed. Every edit resets the verdict, even for the same revision. Only subsequent '
           'pass/fail for that revision counts; latest wins. Before the first edit return false.',
           'return any(e == "pass" for e, r in rows)',
           'return bool(rows and rows[-1][0] == "pass")',
           'rev, ok = None, False\nfor e, r in rows:\n    if e == "edit":\n        rev, ok = r, False\n'
           '    elif r == rev:\n        ok = e == "pass"\nreturn ok',
           [([['edit', 'x'], ['pass', 'x'], ['edit', 'x']], False),
            ([['edit', 'b'], ['pass', 'a']], False),
            ([['edit', 'b'], ['pass', 'b'], ['fail', 'a']], True),
            ([['pass', 'a']], False), ([['edit', 'a'], ['pass', 'a'], ['fail', 'a']], False)])
    yield ('drafts',
           'Replay chronological [event, id, text] pairs. Save replaces draft text, ack removes '
           'that id, refuse preserves it. Return remaining drafts as an object keyed by string id.',
           'return {k: v for e, k, v in rows if e == "save"}',
           'd = {}\nfor e,k,v in rows:\n    if e == "save": d[k] = v\n    else: d.pop(k,None)\nreturn d',
           'd = {}\nfor e,k,v in rows:\n    if e == "save": d[k] = v\n    if e == "ack": d.pop(k,None)\nreturn d',
           [([['save', 'x', 'a'], ['ack', 'x', '']], {}),
            ([['save', 'x', 'a'], ['refuse', 'x', ''], ['ack', 'y', '']], {'x': 'a'}),
            ([['ack', 'x', ''], ['save', 'x', ''], ['save', 'b', 'hi']], {'x': '', 'b': 'hi'})])
    yield ('leases',
           'Each [worker, heartbeat, expiry] is a lease, measured in ticks. At tick 50 return '
           'sorted distinct workers with heartbeat <= 50 < expiry. Any active lease suffices.',
           'return sorted({w for w,h,e in rows if h <= 50 <= e})',
           'return sorted({w for w,h,e in rows if e > 50})',
           'return sorted({w for w,h,e in rows if h <= 50 < e})',
           [([['x', 40, 50]], []), ([['a', 51, 52], ['b', 50, 51]], ['b']),
            ([['z', 44, 60], ['z', 43, 45], ['a', 3, 60], ['z', 30, 70]], ['a', 'z'])])
    yield ('gate',
           'Given chronological [suite, status] events, require both unit and integration to '
           'have latest status pass. Ignore other suites. Return a boolean.',
           'return all(s == "pass" for _, s in rows)',
           'return {"unit", "integration"} <= {k for k,s in rows if s == "pass"}',
           'return all(dict(rows).get(k) == "pass" for k in ("unit", "integration"))',
           [([['unit', 'pass']], False),
            ([['unit', 'pass'], ['integration', 'pass'], ['unit', 'cancelled']], False),
            ([['unit', 'fail'], ['unit', 'pass'], ['other', 'fail'], ['integration', 'pass']], True)])
    yield ('conflicts',
           'Given [worker, filename] edits, return sorted distinct filenames edited by at '
           'least two different workers. Paths are exact and case sensitive.',
           'return []',
           'from collections import Counter\nreturn sorted(f for f,n in Counter(f for w,f in rows).items() if n>1)',
           'd = {}\nfor w,f in rows: d.setdefault(f,set()).add(w)\nreturn sorted(f for f,v in d.items() if len(v)>1)',
           [([['a', 'x'], ['b', 'x']], ['x']), ([['a', 'x'], ['a', 'x'], ['b', 'X']], []),
            ([['a', 'z'], ['b', 'z'], ['a', 'x'], ['c', 'x'], ['c', 'z']], ['x', 'z'])])
    yield ('stop',
           'Replay [event, turn] pairs for a single slot. Start replaces its active turn. '
           'Stop and finish clear only the matching turn. Return current turn id or null.',
           'return rows[-1][1] if rows else None',
           'return rows[-1][1] if rows and rows[-1][0] == "start" else None',
           'active = None\nfor e,t in rows:\n    if e == "start": active = t\n    elif t == active: active = None\nreturn active',
           [([['start', 'a'], ['stop', 'a']], None),
            ([['start', 'b'], ['start', 'c'], ['stop', 'b']], 'c'),
            ([['start', 'b'], ['finish', 'c']], 'b'), ([['start', 'a'], ['finish', 'a']], None)])
    yield ('hang',
           'Each [status, silent_ticks, reason] describes one job. Return its status unchanged '
           'except cancelled jobs due to timeout with at least 20 silent ticks become hung. '
           'Return a list in input order.',
           'return [s for s,t,r in rows]',
           'return ["hung" if s == "cancelled" and t >= 20 else s for s,t,r in rows]',
           'return ["hung" if s == "cancelled" and t >= 20 and r == "timeout" else s for s,t,r in rows]',
           [([['cancelled', 21, 'timeout']], ['hung']),
            ([['cancelled', 35, 'user'], ['failed', 50, 'timeout']], ['cancelled', 'failed']),
            ([['cancelled', 20, 'timeout'], ['cancelled', 19, 'timeout']], ['hung', 'cancelled'])])


def source(body):
    return 'def solve(rows):\n' + indent(body, '    ') + '\n'
