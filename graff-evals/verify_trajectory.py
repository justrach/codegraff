#!/usr/bin/env python3
"""Exercise the actual external checks offline, without a model or real workspace."""

import os
from collections import Counter
from pathlib import Path
import subprocess
import tempfile

import run
from trajectory.catalog import cases


def verify(case, root):
    task = case.task
    workspace = root / task['id']
    run.materialize(task, workspace)
    output = workspace / ('policy.py' if case.probes else 'decision.json')
    for stage, submission in [('untouched', None), ('shortcut', case.shortcut),
                              ('reference', case.reference), ('tampered', case.reference)]:
        if submission is not None:
            output.write_text(submission)
        if stage == 'tampered':
            evidence = next(p for p in task['files'] if p != 'policy.py')
            (workspace / evidence).write_text('modified')
        check = subprocess.run(['/bin/sh', '-c', task['check']], cwd=workspace,
                               env=dict(os.environ, TASK_ROOT=run.ROOT), capture_output=True,
                               text=True, timeout=task['check_timeout_s'])
        if check.returncode != (0 if stage == 'reference' else 1) or 'Traceback' in check.stderr:
            raise RuntimeError(f"{task['id']} {stage}: exit {check.returncode}: {check.stderr}")


def main():
    fixtures = list(cases())
    expected = dict.fromkeys(('artifact', 'ci', 'integration', 'recovery', 'repair'), 10)
    if Counter(c.task['category'] for c in fixtures) != expected:
        raise ValueError('expected ten cases per family')
    default, expanded = run.load_tasks(), run.load_tasks(include_trajectory=True)
    if len(expanded) - len(default) != 50 or any(expanded[c.task['id']] != c.task for c in fixtures):
        raise ValueError('task collision or unstable catalog')
    with tempfile.TemporaryDirectory() as tmp:
        for case in fixtures:
            verify(case, Path(tmp))
    print('50 graders: rejected untouched, shortcut and tampered; accepted reference')


if __name__ == '__main__':
    main()
