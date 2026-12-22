#!/usr/bin/env python3
"""Paired, offline Fire tool trials through Graff's actual JSON tool loop."""

import argparse
import json
import os
from pathlib import Path
import shlex
import shutil
from statistics import median
import subprocess
import sys
import tempfile

from fire_tools import CASES, ROOT, fixtures

sys.path.insert(0, str(ROOT / 'scripts/eval'))
from mock_model import ScriptedModel


def cases():
    # Keep results inside the tool's inline limit. Comparing two overflow
    # previews would not establish that the commands gave the same answer.
    for label, host, fire, args, unordered, code in CASES:
        if label == 'Zig files':
            args = ['-t', 'f', '-e', 'zig', '^a', 'src']
        elif label == 'test names':
            args = ['-F', '"', '/^test "acp/ {print $2}', 'all.zig']
        yield label, host, fire, args, unordered, code
    # Equivalent hits only on this LF-terminated text fixture. This is not
    # a general substitute for native byte-preserving, bounded file reads.
    yield 'numbered hits', 'read_file', 'fgrep', ['-n', '-F', 'fn execTool', 'all.zig'], False, 0


def shell(command):
    return {'tool': 'shell', 'arguments': {'command': command}}


def trial(binary, work, env, model, calls):
    # One short, independent session per pair avoids duplicate-call guards,
    # compaction and exploration streaks affecting the next sample.
    model.script = [*calls, {'text': 'done'}]
    model.requests.clear()
    model.request_headers.clear()
    run = subprocess.run([str(binary), '--json', '--yolo', '--model', 'localbench/mock'],
                         input='{"type":"user","text":"Check the test fixture."}\n',
                         env=env, cwd=work, capture_output=True, text=True, timeout=60)
    if run.returncode or len(model.requests) != len(calls) + 1:
        raise ValueError(f'Graff exit {run.returncode}, {len(model.requests)} requests')
    events = [json.loads(line) for line in run.stdout.splitlines() if line.startswith('{')]
    results = [e for e in events if e['type'] == 'tool_result']
    finished = [e for e in events if e['type'] == 'tool_call_finished']
    started = [e for e in events if e['type'] == 'tool_call_started']
    if not len(started) == len(results) == len(finished) == len(calls):
        raise ValueError('missing or extra tool calls')
    for call, start, result, end in zip(calls, started, results, finished):
        if not (start['id'] == result['id'] == end['id'] and
                start['name'] == result['name'] == end['name'] == call['tool'] and
                start['input'] == call['arguments'] and result['is_error'] == end['is_error']):
            raise ValueError('mismatched tool events')
        yield result['text'], result['is_error'], end['ms']


def check_prompts(binary, work, env, model):
    # Inspect the actual system message, not the local template. Don't count
    # these prompt-only calls in tool latency or require live inference.
    for mode, overrides in [('full', {}), ('lean', {'GRAFF_LEAN': '1'})]:
        child = dict(env, GRAFF_NO_REPO_MAP='1', **overrides)
        kit = child.pop('GRAFF_FIRE_TOOLS')
        prefixes = []
        for override in (False, True):
            if override:
                child['GRAFF_FIRE_TOOLS'] = kit
            list(trial(binary, work, child, model, []))
            request = model.requests[0]
            system = [m for m in request['messages'] if m['role'] == 'system']
            prefix = json.dumps([system, request.get('tools')], ensure_ascii=False)
            if not system or not request.get('tools') or 'GRAFF_FIRE_TOOLS' in prefix or kit in prefix:
                raise ValueError(f'{mode}: missing prompt/catalog or leaked kit instructions')
            # Only the verified built-in kit can add direct tools. A user
            # override is for explicit shell calls and must never be trusted.
            fire = {'fgrep', 'ffd', 'fdu', 'fjq', 'fawk'}
            other = [t for t in request['tools'] if t['function']['name'] not in fire]
            if (override or mode == 'lean') and other != request['tools']:
                raise ValueError(f'{mode}: unexpected direct Fire schemas')
            prefixes.append((system, other))
        if prefixes[0] != prefixes[1]:
            raise ValueError(f'{mode}: kit changed the system prompt or unrelated tools')
    print('Full and lean: stable system messages and non-Fire schemas; no kit path leaked')


def compare(binary, work, env, model, case, rounds):
    label, host, fire, args, unordered, code = case
    reference = 'grep' if host == 'read_file' else host
    source = shutil.which(reference, path=env['PATH'])
    target = Path(env['GRAFF_FIRE_TOOLS']) / fire
    if not source or not target.is_file() or not os.access(target, os.X_OK):
        raise ValueError('missing executable')
    if target.samefile(source):
        raise ValueError('candidate is the host executable')
    # Independent reference, not part of the measured calls. Also catches
    # two identical refusals, empty hits or two truncated answers.
    ref = subprocess.run([source, *args], cwd=work, env=env, capture_output=True, timeout=30)
    if ref.returncode != code or ref.stderr or bool(ref.stdout) != (code == 0):
        raise ValueError('invalid reference result')
    expected = ref.stdout.decode() if not code else f'\n[exit code {code}]'
    native = expected
    if host == 'read_file':
        baseline = {'tool': host, 'arguments': {'path': args[-1], 'contains': args[-2]}}
        native = ''.join(line.replace(':', ': ', 1) for line in expected.splitlines(True))
    else:
        baseline = shell(shlex.join([host, *args]))
    fire_args = ['-r', *args] if host == 'rg' and label == 'recursive' else args
    candidate = shell(f'"$GRAFF_FIRE_TOOLS"/{fire} ' + shlex.join(fire_args))
    calls = (baseline, candidate)
    samples = [[], []]
    for pair in range(rounds + 2):
        order = (0, 1) if pair % 2 == 0 else (1, 0)
        results = trial(binary, work, env, model, [calls[i] for i in order])
        for side, (text, error, ms) in zip(order, results):
            want = (native, expected)[side]
            equal = sorted(text.splitlines(True)) == sorted(want.splitlines(True)) if unordered else text == want
            if error != bool(code) or not equal:
                raise ValueError(f'{(host, fire)[side]}: unexpected tool result (error={error}, {len(text)} chars)')
            if pair >= 2:
                samples[side].append(ms)
    return median(samples[0]), median(samples[1]), sum(b < a for a, b in zip(*samples))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kit', type=Path, help='trusted directory of native Fire tools')
    parser.add_argument('--graff', type=Path, default=ROOT / 'zig-out/bin/graff')
    parser.add_argument('--rounds', type=int, default=12)
    args = parser.parse_args()
    if args.rounds < 1:
        parser.error('--rounds must be positive')
    failures = 0
    with tempfile.TemporaryDirectory(prefix='graff-fire-') as tmp:
        work = Path(tmp)
        fixtures(work)
        # Keep real credentials, user settings, MCP companions and host tool
        # overrides out of this local scripted run. Only fixed commands execute.
        tools = work / 'bin'
        tools.mkdir()
        for name in {case[1] for case in CASES}:
            if path := shutil.which(name):
                (tools / name).symlink_to(Path(path).absolute())
        env = dict(HOME=tmp, PATH=f'{tools}:/usr/bin:/bin', LC_ALL='C', NO_COLOR='1',
                   GRAFF_NO_TELEMETRY='1', GRAFF_FLEET='off', GRAFF_NO_SMOLIFY='1',
                   GRAFF_FIRE_TOOLS=str(args.kit.resolve()), LOCALBENCH_API_KEY='local')
        model = ScriptedModel([])
        port = model.start(0)
        try:
            (work / '.graff').mkdir()
            (work / '.graff/.config.router').write_text(json.dumps({
                'id': 'localbench', 'base_url': f'http://127.0.0.1:{port}/v1',
                'env_key': 'LOCALBENCH_API_KEY', 'default_model': 'mock',
            }))
            check_prompts(args.graff.resolve(), work, env, model)
            print(f"{(work / 'all.zig').stat().st_size} bytes; {args.rounds} pairs; Graff tool_call_finished medians")
            print('case            host       Fire    host ms  Fire ms  speedup  Fire wins')
            for case in cases():
                label, host, fire = case[:3]
                prefix = f'{label:15} {host:10} {fire:6}'
                try:
                    old, new, wins = compare(args.graff.resolve(), work, env, model, case, args.rounds)
                except (ValueError, subprocess.TimeoutExpired) as exc:
                    failures += 1
                    print(f'{prefix} FAIL: {exc}', flush=True)
                else:
                    ratio = f'{old / new:.2f}x' if old and new else '<1ms'
                    print(f'{prefix} {old:7.1f}  {new:7.1f}  {ratio:>7}  {wins}/{args.rounds}', flush=True)
        finally:
            model.stop()
    return int(failures > 0)


if __name__ == '__main__':
    raise SystemExit(main())
