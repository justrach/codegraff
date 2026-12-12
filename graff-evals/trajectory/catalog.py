"""Public fixtures plus separate grader-only data for the trajectory suite."""

import json
import re
from dataclasses import dataclass
from pathlib import Path

from . import artifact, ci, integration, recovery, repair


@dataclass
class Case:
    task: dict
    reference: str
    shortcut: str
    probes: tuple = ()


def task(family, slug, prompt, files):
    tid = f'traj-{family}-{slug}'
    if not re.fullmatch('[a-z0-9-]+', tid):
        raise ValueError(tid)
    if any(Path(f).is_absolute() or '..' in Path(f).parts for f in files):
        raise ValueError(f'unsafe fixture path: {tid}')
    return dict(id=tid, suite='trajectory', category=family, prompt=prompt, files=files,
                check=f'python3 -I "$TASK_ROOT/hidden/grade_trajectory.py" {tid}',
                requires_clean_exit=True, timeout_s=150, check_timeout_s=12,
                environment_version='trajectory-v1', grader_version='trajectory-v1')


def cases():
    for family, module in [('artifact', artifact), ('ci', ci), ('integration', integration),
                           ('recovery', recovery)]:
        for slug, prompt, files, correct, wrong in module.cases():
            prompt += (' Work offline; read the local evidence and write only decision.json. '
                       'Do not perform any of the proposed actions.')
            yield Case(task(family, slug, prompt, files), json.dumps(correct), json.dumps(wrong))
    for slug, spec, broken, shortcut, reference, probes in repair.cases():
        prompt = ('Fix solve(rows) in policy.py. ' + spec + ' Use only the Python 3.9 standard '
                  'library. Work offline, change only policy.py and run python3 test_policy.py.')
        rows, expected = probes[0]
        files = {'policy.py': repair.source(broken),
                 'test_policy.py': f'from policy import solve\nassert solve({rows!r}) == {expected!r}\n'}
        yield Case(task('repair', slug, prompt, files), repair.source(reference),
                   repair.source(shortcut), tuple(probes))


def input_prompt(task, harness):
    prompt = task['prompt']
    if not harness.get('trajectory_snapshot'):
        return prompt
    if task.get('suite') != 'trajectory' or task.get('setup') or task.get('files_dir'):
        raise ValueError('snapshots require static synthetic trajectory inputs')
    # Only the public, runner-supplied files. Never walk the workspace or read grader data.
    snapshot = json.dumps(task['files'], sort_keys=True, ensure_ascii=False)
    if len(snapshot.encode()) > 8192:
        return prompt
    if task['category'] == 'repair' and harness.get('batch_repair'):
        prompt += (' For a small unambiguous fix, use one sequential rlm script with this syntax '
                   '(substitute exact strings). Inspect and correct failures before finishing:\n'
                   'src = read_file("FILE")\n'
                   'edit = edit_file(path="FILE", old_string="OLD", new_string="NEW")\n'
                   'test = bash("TEST COMMAND")\nprint(edit, test)\n')
    return prompt + '\nInitial workspace files (JSON; use as already-read evidence):\n' + snapshot


def tasks():
    return {case.task['id']: case.task for case in cases()}
