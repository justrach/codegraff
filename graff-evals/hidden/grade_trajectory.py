"""External trajectory grader. Never import a submission into the grader process."""

import json
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from trajectory.catalog import cases


DRIVER = '''
import json, runpy, sys
solve = runpy.run_path('policy.py')['solve']
print(json.dumps([solve(rows) for rows in json.load(sys.stdin)], allow_nan=False))
'''


def unique(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise ValueError('duplicate JSON key')
    return obj


def canonical(text):
    return json.dumps(json.loads(text, object_pairs_hook=unique), sort_keys=True, allow_nan=False)


def check(case):
    output = 'policy.py' if case.probes else 'decision.json'
    for name, content in case.task['files'].items():
        if name != output and (Path(name).is_symlink() or Path(name).read_bytes() != content.encode()):
            return 'modified evidence or visible test'
    path = Path(output)
    if path.is_symlink() or not path.is_file():
        return f'missing or invalid {output}'
    if case.probes:
        inputs, outputs = zip(*case.probes)
        p = subprocess.run([sys.executable, '-I', '-S', '-c', DRIVER], input=json.dumps(inputs),
                           text=True, capture_output=True, timeout=5)
        if p.returncode or canonical(p.stdout) != canonical(json.dumps(outputs)):
            return 'policy failed regression probes'
    elif canonical(path.read_text()) != canonical(case.reference):
        return 'incorrect decision'
    return None


if __name__ == '__main__':
    case = next(c for c in cases() if c.task['id'] == sys.argv[1])
    try:
        sys.exit(check(case))
    except (ValueError, OSError, subprocess.TimeoutExpired) as exc:
        sys.exit(f'invalid submission: {type(exc).__name__}')
