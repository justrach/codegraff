#!/usr/bin/env python3
"""A real TLS peer resets HTTP/2 uploads but accepts HTTP/1.1 (#1730)."""
import importlib.util
import json
import os
from pathlib import Path
import queue
import subprocess
import tempfile
import threading

REPO = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('h2_fixture', REPO/'scripts/test-acp-http2.py')
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)


def exercise(root):
    fixture.certificates(root)
    fixture.build(root)  # pinned dependency with the disposable CA added
    log = root/'server.jsonl'
    log.touch()
    server = subprocess.Popen(['node', str(REPO/'scripts/eval/http2-retry-mock.cjs'),
                               str(root/'server.key'), str(root/'server.pem'), str(log)],
                              stdout=subprocess.PIPE, text=True, start_new_session=True)
    try:
        ports = queue.Queue()
        threading.Thread(target=lambda: ports.put(server.stdout.readline()), daemon=True).start()
        port = int(ports.get(timeout=10))
        env = dict(os.environ, GRAFF_UPLOAD_TEST_PORT=str(port), GRAFF_UPLOAD_TEST_CA=str(root/'ca.pem'))
        try:
            run = fixture.run(['zig', 'build', 'unit', '--system', str(root/'packages'),
                               '--cache-dir', str(root/'cache'), '-Dtest-filter=loopback HTTP2 upload reset',
                               '--summary', 'all'], cwd=REPO, env=env, timeout=240)
        finally:
            rows = [json.loads(line) for line in log.read_text().splitlines()]
            events = [r for r in rows if r['event'] in ('reset', 'post')]
            print('Wire:', [r.get('protocol', 'H2 reset') for r in events], flush=True)
        assert 'tests passed' in run.stderr and 'skip' not in run.stderr, run.stderr
        assert [r['event'] for r in events] == ['reset', 'post', 'reset', 'reset'], rows
        assert events[1]['protocol'] == 'h1' and events[1]['bytes'] > 1024 * 1024, rows
        assert events[1]['atMs'] - events[0]['atMs'] >= 200, 'retry bypassed backoff'
        print('PASS: upload recovered within two attempts; budget and no-resend both stopped after one reset')
    finally:
        fixture.terminate(server)


if __name__ == '__main__':
    with tempfile.TemporaryDirectory(prefix='graff-upload-') as tmp:
        exercise(Path(tmp))
