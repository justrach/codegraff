#!/usr/bin/env python3
"""Compare an explicit Fire tools kit with host commands on Graff inputs."""

import argparse
import os
from pathlib import Path
import shlex
import shutil
from statistics import median
import subprocess
import tempfile
import time


ROOT = Path(__file__).resolve().parents[1]


def fixtures(work):
    # No .git, caches, symlinks, or untracked files in the tree walk. Use the
    # same set of source bytes for both the single-file and recursive cases.
    files = subprocess.check_output(
        ['git', 'ls-files', '-z', '--', 'src/*.zig'], cwd=ROOT
    ).split(b'\0')
    with (work / 'all.zig').open('wb') as combined:
        for rel in filter(None, files):
            path = Path(os.fsdecode(rel))
            source = ROOT / path
            if source.is_symlink() or not source.is_file():
                continue
            data = source.read_bytes()
            (work / path).parent.mkdir(parents=True, exist_ok=True)
            (work / path).write_bytes(data)
            combined.write(data)
    shutil.copyfile(ROOT / 'evals/harness_behavior.jsonl', work / 'cases.jsonl')


# label, reference, candidate, arguments, unordered lines, expected exit
CASES = [
    ('one file', 'grep', 'fgrep', ['-n', '-F', 'read_file', 'src/exec.zig'], False, 0),
    ('literal count', 'grep', 'fgrep', ['-c', '-F', 'ctx.agent_cwd', 'all.zig'], False, 0),
    ('literal count', 'rg', 'fgrep', ['-c', '-F', 'ctx.agent_cwd', 'all.zig'], False, 0),
    ('literal miss', 'grep', 'fgrep', ['-n', '-F', '___no_such_symbol___', 'all.zig'], False, 1),
    ('recursive', 'grep', 'fgrep', ['-r', '-n', '-F', 'fn execTool', 'src'], True, 0),
    ('recursive', 'rg', 'fgrep', ['-n', '-F', 'fn execTool', 'src'], True, 0),
    ('Zig files', 'fd', 'ffd', ['-t', 'f', '-e', 'zig', '.', 'src'], True, 0),
    ('test files', 'fd', 'ffd', ['-t', 'f', '-g', '*_tests.zig', 'src'], True, 0),
    ('disk usage', 'du', 'fdu', ['-s', '-k', 'src'], False, 0),
    ('case IDs', 'jq', 'fjq', ['-r', '.id', 'cases.jsonl'], False, 0),
    ('tool names', 'jq', 'fjq', ['-r', '.script[] | .tool', 'cases.jsonl'], False, 0),
    ('count tests', 'awk', 'fawk', ['/^test "/ {n++} END {print n}', 'all.zig'], False, 0),
    ('test names', 'awk', 'fawk', ['-F', '"', '/^test "/ {print $2}', 'all.zig'], False, 0),
]


def measure(work, command, unordered, expected_exit):
    # Include /bin/sh startup and output capture, but not a provider turn.
    start = time.perf_counter_ns()
    run = subprocess.run(['/bin/sh', '-c', command], cwd=work, stdin=subprocess.DEVNULL,
                         capture_output=True, timeout=30)
    elapsed = (time.perf_counter_ns() - start) / 1e6
    if run.returncode != expected_exit or run.stderr:
        raise ValueError(f'exit {run.returncode}, stderr={run.stderr[:120]!r}')
    if bool(run.stdout) != (expected_exit == 0):
        raise ValueError('unexpected empty/nonempty stdout')
    output = sorted(run.stdout.splitlines(keepends=True)) if unordered else run.stdout
    return elapsed, output


def compare(work, kit, case, rounds):
    label, host, fire, args, unordered, expected_exit = case
    reference = shutil.which(host)
    candidate = kit / fire
    if not reference or not candidate.is_file() or not os.access(candidate, os.X_OK):
        raise ValueError('missing executable')
    if candidate.samefile(reference):
        raise ValueError('reference and candidate are the same executable')
    # rg recurses by default; its -r means replacement, not recursion.
    fire_args = ['-r', *args] if host == 'rg' and label == 'recursive' else args
    commands = [shlex.join([str(Path(reference).resolve()), *args]),
                shlex.join([str(candidate), *fire_args])]
    samples = [[], []]
    expected = None
    for pair in range(rounds + 2):  # two untimed warmup pairs
        for side in (0, 1) if pair % 2 == 0 else (1, 0):
            try:
                elapsed, output = measure(work, commands[side], unordered, expected_exit)
            except (ValueError, subprocess.TimeoutExpired) as exc:
                raise ValueError(f'{(host, fire)[side]}: {exc}') from exc
            if expected is None:
                expected = output
            elif output != expected:
                raise ValueError('stdout mismatch')
            if pair >= 2:
                samples[side].append(elapsed)
    return [median(values) for values in samples]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kit', type=Path, help='trusted directory of native Fire binaries')
    parser.add_argument('--rounds', type=int, default=12, help='timed pairs per case')
    args = parser.parse_args()
    if args.rounds < 1:
        parser.error('--rounds must be positive')
    os.environ['LC_ALL'] = 'C'
    os.environ.pop('RIPGREP_CONFIG_PATH', None)
    failures = 0
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        fixtures(work)
        print(f"{(work / 'all.zig').stat().st_size} source bytes; {args.rounds} pairs; medians")
        print('case            host  Fire    host ms   Fire ms   speedup')
        for case in CASES:
            label, host, fire = case[:3]
            prefix = f'{label:15} {host:5} {fire:6}'
            try:
                ref, new = compare(work, args.kit.resolve(), case, args.rounds)
            except ValueError as exc:
                failures += 1
                print(f'{prefix} FAIL: {exc}')
            else:
                print(f'{prefix} {ref:8.3f}  {new:8.3f}   {ref / new:5.2f}x')
    return int(failures > 0)


if __name__ == '__main__':
    raise SystemExit(main())
