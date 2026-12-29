"""Offline paired benchmark for `graff benchmark`. No checkout or model account required."""
from __future__ import annotations

import argparse
import json
import math
import os
from pathlib import Path
import platform
import shlex
import shutil
from statistics import median
import subprocess
import sys
import tempfile
from time import perf_counter_ns

from mock_model import ScriptedModel


# Use the same files and answers on every release. Absolute host commands
# prevent Graff's automatic literal-count route from measuring Fire twice.
CASES = [
    ('grep', 'fgrep', ['-F', '-c', 'flagged', 'events.txt'], '1024'),
    ('fd', 'ffd', ['-t', 'f', '-g', 'report-*.txt', 'tree'],
     '\n'.join(f'tree/report-{i:03}.txt' for i in range(16))),
    ('du', 'fdu', ['-sk', 'tree'], None),
    ('jq', 'fjq', ['-r', '.id', 'items.jsonl'], '\n'.join(map(str, range(128)))),
    ('awk', 'fawk', ['/flagged/ {n++} END {print n}', 'events.txt'], '1024'),
]
FINAL = 'Fixture complete.'
SCHEMA = 1


def fixtures(work):
    work.mkdir()
    tree = work / 'tree'
    tree.mkdir()
    for i in range(256):
        stem = 'report' if i < 16 else 'data'
        (tree / f'{stem}-{i:03}.txt').write_bytes(b'fixture\n')
    (work / 'events.txt').write_bytes((b'flagged\n' + b'normal event\n' * 255) * 1024)
    (work / 'items.jsonl').write_bytes(b''.join(b'{"id":%d}\n' % i for i in range(128)))


def environment(root, home, work, port):
    home.mkdir()
    (work / '.graff').mkdir()
    (work / '.graff/.config.router').write_text(json.dumps({
        'id': 'localbench', 'base_url': f'http://127.0.0.1:{port}/v1',
        'env_key': 'LOCALBENCH_API_KEY', 'default_model': 'mock',
    }), encoding='utf-8')
    # No inherited credentials, plugins, user configuration or companion executables.
    env = dict(HOME=str(home), USERPROFILE=str(home), PATH=str(root / 'bin') + os.pathsep + os.defpath,
               TMPDIR=str(root), TMP=str(root), TEMP=str(root), LOCALBENCH_API_KEY='fixture', LC_ALL='C',
               GRAFF_NO_UPDATE_CHECK='1', GRAFF_NO_TELEMETRY='1', GRAFF_AUTO_ISOLATE='off',
               GRAFF_NO_SMOLIFY='1', GRAFF_NO_REPO_MAP='1', GRAFF_NO_ADOPT='1', GRAFF_FLEET='off',
               GRAFF_LEARN_AUTO='off', GRAFF_BEHAVIOR_UPLOAD='off', NO_COLOR='1')
    if os.name == 'nt':
        env['SystemRoot'] = os.environ['SystemRoot']
        env['PATH'] = str(Path(env['SystemRoot']) / 'System32')
    if 'GRAFF_FIRE_TOOLS' in os.environ:
        env['GRAFF_FIRE_TOOLS'] = '0'  # never trust a custom kit
    return env


class Model(ScriptedModel):
    def next_reply(self, body):
        if not self.requests:
            self.first = perf_counter_ns()
        return super().next_reply(body)


def call(case, direct):
    host, fire, args, _ = case
    if direct:
        return {'tool': fire, 'arguments': {'args': args}}
    return {'tool': 'shell', 'arguments': {'command': shlex.join([host, *args])}}


def run(binary, work, env, model, cases=(), direct=False):
    calls = [call(case, direct) for case in cases]
    model.requests.clear()
    model.request_headers.clear()
    model.script = [*calls, {'text': FINAL}]
    start = perf_counter_ns()
    child = subprocess.run([binary, '--json', '--new', '--yolo', '--old', '--model', 'localbench/mock'],
                           input=b'{"type":"user","text":"Check this fixture."}\n',
                           cwd=work, env=env, capture_output=True, timeout=60)
    end = perf_counter_ns()
    if child.returncode or len(model.requests) != len(calls) + 1:
        raise ValueError(f'graff exited {child.returncode}; expected {len(calls)+1} local requests, saw {len(model.requests)}')
    events = [json.loads(line) for line in child.stdout.splitlines() if line]
    turns = [e['text'] for e in events if e['type'] == 'turn']
    if turns != [FINAL]:
        raise ValueError('missing or unexpected final response')
    groups = [[e for e in events if e['type'] == kind]
              for kind in ('tool_call_started', 'tool_result', 'tool_call_finished')]
    if any(len(group) != len(calls) for group in groups):
        raise ValueError('missing or extra tool events')
    tools = {}
    for i, (began, result, finished) in enumerate(zip(*groups)):
        name = calls[i]['tool']
        if (any(e['name'] != name or e['id'] != began['id'] for e in (began, result, finished)) or
                began['input'] != calls[i]['arguments'] or result['is_error'] or finished['is_error']):
            raise ValueError(f'{name}: failed or mismatched tool execution')
        content = result['text']
        sent = [m['content'] for m in model.requests[i+1]['messages'] if m['role'] == 'tool']
        if not sent or sent[-1] != content:
            raise ValueError(f'{name}: result missing from next request')
        answer = content.strip()
        if cases[i][1] == 'ffd':
            answer = '\n'.join(sorted(answer.replace('\\', '/').splitlines()))
        if answer != cases[i][3]:
            raise ValueError(f'{name}: incorrect fixture answer')
        tools[cases[i][1]] = (finished['ms'], len(content.encode('utf-8')))
    return (model.first - start) / 1e6, (end - start) / 1e6, tools


def host_cases(work, env):
    # Keep the host side to known absolute system/package paths. Never run a
    # command found under the caller's project or from the Fire override.
    paths = '/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin'
    for name, fire, args, expected in CASES:
        host = shutil.which(name, path=paths) if os.name == 'posix' else None
        if not host:
            continue
        if fire == 'fdu':
            # Allocation units and directory sizes are filesystem-specific.
            expected = subprocess.check_output([host, *args], cwd=work, env=env, timeout=10).decode().strip()
            if not expected.endswith('tree') or not expected.split()[0].isdigit():
                raise ValueError('unexpected du output')
        yield host, fire, args, expected


def measure(binary, rounds):
    model = Model([])
    with tempfile.TemporaryDirectory(prefix='graff-benchmark-') as path:
        root = Path(path).resolve()
        (root / 'bin').mkdir()
        if sys.platform == 'darwin':
            stub = root / 'bin/security'
            stub.write_bytes(b'#!/bin/sh\nexit 44\n')
            stub.chmod(0o700)
        work = root / 'fixture'
        fixtures(work)
        port = model.start(0)
        try:
            return collect(binary, rounds, root, work, model, port)
        finally:
            model.stop()


def collect(binary, rounds, root, work, model, port):
    samples = {}
    def record(key, value):
        samples.setdefault(key, []).append(round(value, 3))

    for n in range(rounds):
        home = root / f'home-{n}'
        empty = root / f'empty-{n}'
        empty.mkdir()
        env = environment(root, home, empty, port)
        for label in ('fresh', 'warm'):
            post, wall, _ = run(binary, empty, env, model)
            record(label + '_request_ms', post)
            record(label + '_turn_ms', wall)
    version = subprocess.check_output([binary, '--version'], cwd=empty, env=env, timeout=10).decode().strip()
    names = {t['function']['name'] for t in model.requests[0].get('tools', [])}
    bundled = all(case[1] in names for case in CASES)
    kit = None
    if bundled:
        versions = list((home / '.harness/fire-tools').glob('*/VERSION'))
        if len(versions) != 1:
            raise ValueError('expected one verified Fire kit')
        kit = versions[0].read_text(encoding='ascii').strip()
    env = environment(root, root / 'task-home', work, port)
    cases = list(host_cases(work, env))
    if cases:
        for n in range(-2, rounds):  # two untimed warmup pairs
            order = [False, True] if bundled else [False]
            for direct in order[::(-1 if n % 2 else 1)]:
                _, wall, tools = run(binary, work, env, model, cases, direct)
                if n < 0:
                    continue
                side = 'fire' if direct else 'host'
                record(side + '_task_ms', wall)
                for name, (ms, size) in tools.items():
                    record(f'{side}_{name}_ms', ms)
                    record(f'{side}_{name}_bytes', size)
    return dict(schema=SCHEMA, version=version, fire_version=kit, rounds=rounds,
                platform=platform.system() + '-' + platform.machine(),
                cases=[f'{Path(c[0]).name}/{c[1]}' for c in cases], samples=samples,
                medians={key: round(median(values), 3) for key, values in samples.items()})


def compare(current, previous):
    if not isinstance(previous, dict) or any(current[k] != previous.get(k) for k in ('schema', 'platform', 'cases')):
        raise ValueError('baseline has a different benchmark schema, platform or workload')
    old = previous.get('medians')
    if not isinstance(old, dict) or current['medians'].keys() != old.keys():
        raise ValueError('baseline has a different set of measurements')
    changes = {}
    for key, value in current['medians'].items():
        base = old[key]
        if type(base) not in (float, int) or not math.isfinite(base) or base < 0:
            raise ValueError('invalid baseline median')
        changes[key] = round(value - base, 3)
    return changes


def display(report):
    data = report['medians']
    def timing(key):
        value = f'{data[key]:.2f}'
        if 'delta' in report:
            value += f" ({report['delta'][key]:+.2f})"
        return value

    print(f"{report['version']} | offline | {report['rounds']} rounds | median ms")
    if 'delta' in report:
        print('Parentheses: change from baseline in ms (negative is faster).')
    print('Launch to first local request / final process exit')
    for label in ('fresh', 'warm'):
        print(f"  {label:5} home   {timing(label + '_request_ms')} / {timing(label + '_turn_ms')}")
    if not report['fire_version']:
        print('Fire unavailable (unbundled, disabled or overridden); no Fire comparison.')
    else:
        print(f"Direct Fire {report['fire_version']} vs shell commands")
    if not report['cases']:
        print('No supported host comparisons; tool task skipped.')
        return
    print(f"{'Case':14} {'Host':>19} {'Fire':>19} {'Host/Fire':>10} {'Result bytes':>14}")
    for label in [*report['cases'], 'Task (wall)']:
        name = label.split('/')[-1] if '/' in label else 'task'
        a, b = f'host_{name}_ms', f'fire_{name}_ms'
        ratio = f'{data[a]/data[b]:.2f}x' if data.get(b) and data[a] else '-'
        size = '' if name == 'task' else str(int(data[f'host_{name}_bytes']))
        print(f"{label:14} {timing(a):>19} {timing(b) if b in data else '-':>19} {ratio:>10} {size:>14}")
    for side in ('host', 'fire'):
        if f'{side}_task_ms' in data:
            size = sum(v for k, v in data.items() if k.startswith(side + '_') and k.endswith('_bytes'))
            print(f'{side} tool results: {size:.0f} bytes (~{math.ceil(size / 4)} tokens at 4 bytes/token, not billing)')


class Parser(argparse.ArgumentParser):
    def error(self, message):
        self.exit(1, f'graff benchmark: {message}\n')


def main():
    parser = Parser(prog='graff benchmark', allow_abbrev=False,
                    description='Run offline Graff tasks with a loopback model and synthetic files. No API key needed.')
    parser.add_argument('--rounds', type=int, default=5, help='timed rounds (1-50, default 5)')
    parser.add_argument('--json', action='store_true', help='print samples and medians as JSON')
    parser.add_argument('--compare', type=Path, metavar='FILE', help='show changes from an earlier JSON report')
    # Only the launcher supplies the executable. A second --graff is not a CLI option.
    if sys.argv[1:2] != ['--graff'] or len(sys.argv) < 3:
        parser.error('run this benchmark through graff')
    args = parser.parse_args(sys.argv[3:])
    if not 1 <= args.rounds <= 50:
        parser.error('--rounds must be between 1 and 50')
    try:
        if args.compare:
            if not args.compare.is_file() or args.compare.stat().st_size > 1_000_000:
                raise ValueError('expected a small JSON benchmark report')
            previous = json.loads(args.compare.read_text(encoding='utf-8'))
        report = measure(sys.argv[2], args.rounds)
        if args.compare:
            report['delta'] = compare(report, previous)
        if args.json:
            print(json.dumps(report, allow_nan=False))
        else:
            display(report)
    except (OSError, ValueError, subprocess.SubprocessError, KeyError, OverflowError) as exc:
        parser.error(str(exc))
