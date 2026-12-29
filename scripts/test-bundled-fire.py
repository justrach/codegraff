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

    def rlm_call(code, **extra):
        call = {'tool': 'rlm', 'arguments': {'code': code}}
        [(text, failed, _)] = trial(binary, work, dict(env, **extra), server, [call])
        return text.strip(), failed

    def rlm_desc():
        for t in server.requests[0]['tools']:
            if t['function']['name'] == 'rlm':
                return t['function']['description']
        return ''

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
    assert 'fgrep' not in rlm_desc()
    assert direct('fawk', 'BEGIN {print 42}', GRAFF_FIRE_TOOLS='0')[1]
    assert not (work / '.harness/fire-tools').exists()
    if not bundled:
        assert run(command) == 'host'
        assert not advertised()
        assert not (work / '.harness/fire-tools').exists()
        print('Fire: release without a native pin kept the host command')
        return
    assert run(command) == '2', 'literal count was not routed to the bundled kit'
    # With rlm active (default), Fire tools live inside rlm (0 extra top-level schemas).
    assert advertised() == set(), f'expected 0 top-level Fire tools with rlm active, got {advertised()}'
    assert 'fgrep/ffd/fdu/fjq/fawk' in rlm_desc(), rlm_desc()
    assert rlm_call('rows = fgrep("-h", "\\"name\\"", glob_ext="json")\nout = fjq(rows, "-s", "map(.name) | length")\nprint(out)') == ('1', False)
    assert rlm_call('f = ffd("-e", "txt")\nn = len(f)\nprint(n)') == ('2', False)
    assert rlm_call('h = fgrep("-h", "-F", "apple", glob_ext="txt,json")\nn = len(h)\nprint(n)') == ('4', False)
    printed_ffd, failed = rlm_call('print(ffd("-e", "txt"))')
    assert not failed and 'rows.txt' in printed_ffd and 'fruit/rows.txt' in printed_ffd
    assert rlm_call('ffd("-e", "txt", dir="fruit")') == ('fruit/rows.txt', False)
    assert rlm_call('ffd("-g", "fruit/*.txt")') == ('fruit/rows.txt', False)
    assert rlm_call('fgrep("-n", "apple", "fruit")') == ('fruit/rows.txt:1:apple', False)
    (work / '.graff/hidden_noise.txt').write_text('apple_graff_skip\n')
    rec_hits, rec_fail = rlm_call('fgrep("-En", "apple|pear")')
    assert not rec_fail and 'rows.txt' in rec_hits and 'apple_graff_skip' not in rec_hits, rec_hits
    (work / '.graff/hidden_noise.txt').unlink()
    assert rlm_call('doc = read_file("rows.txt")\nhits = fgrep(doc, "-Ein", "other|PEAR")\nprint(hits)') == ('2:pear', False)
    assert rlm_call('fgrep("-H", "-F", "apple", glob_ext="txt", dir="fruit")') == ('fruit/rows.txt:apple', False)
    assert rlm_call('fgrep("-H", "-F", "apple", "fruit", glob_ext="txt")') == ('fruit/rows.txt:apple', False)
    assert rlm_call('fawk("{print $1}", "rows.txt")') == ('apple\npear\napple', False)
    assert rlm_call('fawk("-F", "\\t", "{print $1}", "rows.txt")') == ('apple apple\npear\napple', False)
    assert rlm_call('fjq("-r", ".name", "data.json")') == ('apple', False)
    assert rlm_call('ffd("rows", "fruit")') == ('fruit/rows.txt', False)
    size, failed = rlm_call('fdu("fruit")')
    assert not failed and 'fruit' in size
    literal = "it's $(echo literal); *.txt"
    (work / 'file with spaces').write_text(literal + '\n')
    assert rlm_call(f'fgrep("-F", "{literal}", "file with spaces")') == (literal, False)
    assert rlm_call('fgrep("-ni", "apple|pear", "rows.txt")') == ('No matches.', False)
    assert rlm_call('r = fgrep("-ni", "apple|pear", "rows.txt")\nfawk(r, "END{print n+0}")') == ('0', False)
    assert rlm_call('fgrep("-P", "^(\\\\w+) \\\\1$", "rows.txt")') == ('apple apple', False)
    assert rlm_call('fgrep("-c", "missing", "rows.txt")') == ('0', False)
    assert rlm_call('fgrep("-E", "[", "rows.txt")')[1]
    assert rlm_call('fgrep("apple", "missing.txt")')[1]
    assert rlm_call('ffd("-g", "*.json", glob_ext="json")')[1]
    assert rlm_call('fawk("BEGIN {print 42}")', GRAFF_NO_LOCAL_TOOLS='1')[1]
    assert not advertised()
    # --no-rlm fallback advertises top-level fire_pipe only.
    import subprocess
    norlm_server = ScriptedModel([{'tool': 'fire_pipe', 'arguments': {'stages': [{'tool': 'fgrep', 'args': ['-Ein', 'PEAR', 'rows.txt']}]}} , {'text': 'done'}])
    norlm_port = norlm_server.start(0)
    try:
        (work / '.graff/.config.router').write_text(json.dumps({
            'id': 'localbench', 'base_url': f'http://127.0.0.1:{norlm_port}/v1',
            'env_key': 'LOCALBENCH_API_KEY', 'default_model': 'mock',
        }))
        proc = subprocess.run([str(binary), '--model', 'localbench', '--no-rlm', '-p', 'find pear'], cwd=work, env=env, capture_output=True, text=True, timeout=30)
        assert proc.returncode == 0, proc.stderr
        norlm_names = {t['function']['name'] for t in norlm_server.requests[0]['tools']}
        assert norlm_names & fire_names == {'fire_pipe'}, norlm_names
        assert any('2:pear' in str(m.get('content')) for r in norlm_server.requests[1:] for m in r.get('messages', [])), norlm_server.requests
    finally:
        norlm_server.stop()
        (work / '.graff/.config.router').write_text(json.dumps({
            'id': 'localbench', 'base_url': f'http://127.0.0.1:{port}/v1',
            'env_key': 'LOCALBENCH_API_KEY', 'default_model': 'mock',
        }))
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
    denied, failed = rlm_call('fawk("BEGIN {print 42}")')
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
    # Inheriting the exact verified kit keeps Fire inside rlm active.
    inherited = list(trial(binary, work, dict(env, GRAFF_FIRE_TOOLS=str(kit)), server, [{'tool': 'rlm', 'arguments': {'code': 'fgrep("-Ein", "PEAR", "rows.txt")'}}]))
    assert inherited[0][0].strip() == '2:pear' and not inherited[0][1], inherited
    assert {t['function']['name'] for t in server.requests[0]['tools']} & fire_names == set()
    # Default -p lean mode keeps Fire inside rlm, and in-cwd read-only fgrep runs without --yolo.
    lean_server = ScriptedModel([{'tool': 'rlm', 'arguments': {'code': 'fgrep("-Ein", "missing|PEAR", "rows.txt")'}}, {'text': 'done'}])
    lean_port = lean_server.start(0)
    try:
        (work / '.graff/.config.router').write_text(json.dumps({
            'id': 'localbench', 'base_url': f'http://127.0.0.1:{lean_port}/v1',
            'env_key': 'LOCALBENCH_API_KEY', 'default_model': 'mock',
        }))
        proc = subprocess.run([str(binary), '--model', 'localbench', '-p', 'find pear'], cwd=work, env=env, capture_output=True, text=True, timeout=30)
        assert proc.returncode == 0, proc.stderr
        lean_names = {t['function']['name'] for t in lean_server.requests[0]['tools']}
        assert lean_names & fire_names == set() and 'rlm' in lean_names, lean_names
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
    assert 'fgrep' not in rlm_desc()
    assert rlm_call('fgrep("apple", "rows.txt")')[1]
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
