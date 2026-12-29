#!/usr/bin/env python3
"""Exercise native Fire selection or host fallback via a loopback model (macOS/Linux)."""
import argparse
import json
from pathlib import Path
import sys
import tempfile

import release_fire

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'benchmarks'))
from fire_graff import ScriptedModel, shell, trial


def check(binary, work, server, port, env, bundled):
    def run(command, **extra):
        [(text, failed, _)] = trial(binary, work, dict(env, **extra), server, [shell(command)])
        if failed:
            raise ValueError(f'{command}: {text[:200]}')
        return text.strip()

    fire_names = {'fire_pipe', *release_fire.TOOLS}

    def advertised():
        return {t['function']['name'] for t in server.requests[0]['tools']} & fire_names

    def direct(name, *args, **extra):
        call = {'tool': name, 'arguments': {'args': list(args)}}
        [(text, failed, _)] = trial(binary, work, dict(env, **extra), server, [call])
        return text.strip(), failed

    def pipe(stages, *, glob_ext=None, dir=None, **extra):
        arguments = {'stages': [{'tool': name, 'args': list(args)} for name, *args in stages]}
        if glob_ext is not None:
            arguments['glob_ext'] = glob_ext
        if dir is not None:
            arguments['dir'] = dir
        call = {'tool': 'fire_pipe', 'arguments': arguments}
        [(text, failed, _)] = trial(binary, work, dict(env, **extra), server, [call])
        return text.strip(), failed

    # A PATH sentinel distinguishes automatic selection from accidental success
    # using the host. Don't rely on having any Fire or system utilities installed.
    command = 'grep -Fc apple rows.txt'
    (work / 'rows.txt').write_text('apple apple\npear\napple\n')
    (work / 'data.json').write_text('{"name":"apple"}\n')
    (work / 'fruit').mkdir()
    (work / 'fruit/rows.txt').write_text('apple\n')
    (work / 'bin').mkdir()
    host = work / 'bin/grep'
    host.write_text('#!/bin/sh\necho host\n')
    host.chmod(0o700)
    assert run(command, GRAFF_FIRE_TOOLS='0') == 'host'
    assert not advertised()
    assert direct('fawk', 'BEGIN {print 42}', GRAFF_FIRE_TOOLS='0')[1]
    assert not (work / '.harness/fire-tools').exists()
    if not bundled:
        assert run(command) == 'host'
        assert not advertised()
        assert not (work / '.harness/fire-tools').exists()
        print('Fire: release without a native pin kept the host command')
        return
    assert run(command) == '2', 'literal count was not routed to the bundled kit'
    assert advertised() == {'fire_pipe'}, f'expected fire_pipe only, got {advertised()}'
    catalog = {t['function']['name']: t['function']['description'] for t in server.requests[0]['tools']}
    assert 'fgrep,ffd,fdu,fjq,fawk' in catalog['fire_pipe']
    assert pipe([('fawk', '{print $1}', 'rows.txt')]) == ('apple\npear\napple', False)
    assert pipe([('fjq', '-r', '.name', 'data.json')]) == ('apple', False)
    assert pipe([('ffd', 'rows', 'fruit')]) == ('fruit/rows.txt', False)
    size, failed = pipe([('fdu', 'fruit')])
    assert not failed and 'fruit' in size
    literal = "it's $(echo literal); *.txt"
    (work / 'file with spaces').write_text(literal + '\n')
    assert pipe([('fgrep', '-F', literal, 'file with spaces')]) == (literal, False)
    assert pipe([('fgrep', '-ni', 'apple|pear', 'rows.txt')]) == ('No matches.', False)
    assert pipe([('fgrep', '-Ein', 'other|PEAR', 'rows.txt')]) == ('2:pear', False)
    assert pipe([('fgrep', '-P', r'^(\w+) \1$', 'rows.txt')]) == ('apple apple', False)
    assert pipe([('fgrep', '-c', 'missing', 'rows.txt')]) == ('0', False)
    assert pipe([('fgrep', '-E', '[', 'rows.txt')])[1]
    assert pipe([('fgrep', 'apple', 'missing.txt')])[1]
    assert pipe([('fgrep', '-h', '"name"'), ('fjq', '-s', 'map(.name) | length')], glob_ext='json') == ('1', False)
    assert pipe([('fgrep', '-H', '-F', 'apple')], glob_ext='txt', dir='fruit') == ('fruit/rows.txt:apple', False)
    assert pipe([('ffd', '-g', '*.json'), ('fjq', '-s', 'length')], glob_ext='json')[1]
    assert pipe([('fawk', 'BEGIN {print 42}')], GRAFF_NO_LOCAL_TOOLS='1')[1]
    assert not advertised()
    # Legacy standalone tool names stay dispatchable for replay compatibility.
    assert direct('fawk', '{print $1}', 'rows.txt') == ('apple\npear\napple', False)
    assert direct('fjq', '-r', '.name', 'data.json') == ('apple', False)
    assert direct('ffd', 'rows', 'fruit') == ('fruit/rows.txt', False)
    size_d, failed_d = direct('fdu', 'fruit')
    assert not failed_d and 'fruit' in size_d
    assert direct('fgrep', '-F', literal, 'file with spaces') == (literal, False)
    assert direct('fawk', 1)[1]
    assert direct('fawk', 'BEGIN {print 42}', GRAFF_NO_LOCAL_TOOLS='1')[1]
    settings = work / '.harness/settings.json'
    settings.write_text(json.dumps({'hooks': {'pre_tool': [{
        'match': 'shell', 'command': 'echo fire-denied >&2; exit 2',
    }]}}))
    denied, failed = pipe([('fawk', 'BEGIN {print 42}')])
    assert failed and 'fire-denied' in denied
    settings.write_text(json.dumps({'policies': [{
        'action': 'tool.use', 'resource': 'shell', 'effect': 'deny',
    }]}))
    list(trial(binary, work, env, server, []))
    assert not advertised()
    settings.unlink()
    (work / 'dots.txt').write_text('a.b\naxb\n')
    assert run('grep -Fc a.b dots.txt') == '1', 'native fgrep requires -F for literal counts'
    [kit] = (work / '.harness/fire-tools').iterdir()
    assert {path.name for path in kit.iterdir()} == {*release_fire.TOOLS, 'LICENSE', 'VERSION', 'SHA256SUMS'}
    assert run('grep -c apple rows.txt') == 'host'
    assert run(command + ' | cat') == 'host'
    assert run(command, GRAFF_FIRE_TOOLS='/explicit') == 'host'
    # Inheriting the exact verified kit keeps fire_pipe active as the sole Fire tool.
    inherited = list(trial(binary, work, dict(env, GRAFF_FIRE_TOOLS=str(kit)), server, [{'tool': 'fire_pipe', 'arguments': {'stages': [{'tool': 'fgrep', 'args': ['-Ein', 'PEAR', 'rows.txt']}]}}]))
    assert inherited[0][0].strip() == '2:pear' and not inherited[0][1], inherited
    assert {t['function']['name'] for t in server.requests[0]['tools']} & fire_names == {'fire_pipe'}
    # Default -p lean mode keeps fire_pipe only, and in-cwd read-only fire_pipe runs without --yolo.
    import subprocess
    lean_server = ScriptedModel([{'tool': 'fire_pipe', 'arguments': {'stages': [{'tool': 'fgrep', 'args': ['-Ein', 'missing|PEAR', 'rows.txt']}]}}, {'text': 'done'}])
    lean_port = lean_server.start(0)
    try:
        (work / '.graff/.config.router').write_text(json.dumps({
            'id': 'localbench', 'base_url': f'http://127.0.0.1:{lean_port}/v1',
            'env_key': 'LOCALBENCH_API_KEY', 'default_model': 'mock',
        }))
        proc = subprocess.run([str(binary), '--model', 'localbench', '-p', 'find pear'], cwd=work, env=env, capture_output=True, text=True, timeout=30)
        assert proc.returncode == 0, proc.stderr
        lean_names = {t['function']['name'] for t in lean_server.requests[0]['tools']}
        assert lean_names & fire_names == {'fire_pipe'}, lean_names
        assert any('2:pear' in str(m.get('content')) for r in lean_server.requests[1:] for m in r.get('messages', [])), lean_server.requests
    finally:
        lean_server.stop()
        (work / '.graff/.config.router').write_text(json.dumps({
            'id': 'localbench', 'base_url': f'http://127.0.0.1:{port}/v1',
            'env_key': 'LOCALBENCH_API_KEY', 'default_model': 'mock',
        }))
    assert run('fjq -r .name data.json') == 'apple'
    assert run("fawk '{print $1}' rows.txt") == 'apple\npear\napple'
    assert 'rows.txt' in run('ffd rows fruit')
    assert 'fruit' in run('fdu fruit')
    # A tampered executable must neither run nor be overwritten in place.
    bad = kit / 'fgrep'
    bad.unlink()
    bad.write_text('#!/bin/sh\necho unexpected\n')
    bad.chmod(0o700)
    assert run(command) == 'host'
    assert not advertised()
    assert pipe([('fgrep', 'apple', 'rows.txt')])[1]
    assert direct('fgrep', 'apple', 'rows.txt')[1]
    assert 'unexpected' in bad.read_text()
    print('Fire: direct calls, shell selection, permissions, fallback and tamper rejection passed')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', type=Path)
    parser.add_argument('--release-target', choices=release_fire.TARGETS,
                        help='expect host tools for a release target without a native pin')
    args = parser.parse_args()
    bundled = args.release_target is None or args.release_target in release_fire.SHA256
    with tempfile.TemporaryDirectory(prefix='graff fire ') as tmp:
        work = Path(tmp)
        (work / '.graff').mkdir()
        env = dict(HOME=tmp, TMPDIR=tmp, PATH=f'{tmp}/bin:/usr/bin:/bin', LC_ALL='C',
                   GRAFF_NO_REPO_MAP='1', GRAFF_NO_TELEMETRY='1', GRAFF_FLEET='off',
                   GRAFF_NO_SMOLIFY='1', LOCALBENCH_API_KEY='local')
        server = ScriptedModel([])
        port = server.start(0)
        try:
            (work / '.graff/.config.router').write_text(json.dumps({
                'id': 'localbench', 'base_url': f'http://127.0.0.1:{port}/v1',
                'env_key': 'LOCALBENCH_API_KEY', 'default_model': 'mock',
            }))
            check(args.binary.resolve(), work, server, port, env, bundled)
        finally:
            server.stop()


if __name__ == '__main__':
    main()
