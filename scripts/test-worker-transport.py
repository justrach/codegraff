#!/usr/bin/env python3
"""Loopback-only: retained children on the ChatGPT sign-in restart from history.

The root rides the sign-in's WebSocket; its retained child keeps HTTP and is
resumed from its own history, over the JSON surface and ACP, and a cancel
stops a running child at once.

The private retained-worker WebSocket (GRAFF_RETAINED_WORKER_WS=1) served only
the old `codex` route, which ADR 0400 made an alias of the sign-in; it is not
reachable on the sign-in, so its connection-ownership and re-anchor cases are
gone with it.
"""

import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import threading
import time

from chatgpt_signin_fixture import assert_signin, signin_env
from codex_ws_mock import CodexMock, USAGE

ROOT = 'gpt-6.2-sol'
CHILD = 'gpt-6.2-astra'  # Loopback mock only; no live model is called.


def events(item, ident, delta):
    return [
        {'type': 'response.created'},
        {'type': 'response.output_item.added', 'item': item},
        delta,
        {'type': 'response.output_item.done', 'item': item},
        {'type': 'response.completed', 'response': {'id': ident, 'usage': USAGE}},
    ]


def call(name, args, ident):
    text = json.dumps(args)
    item = dict(
        type='function_call',
        id='fc_' + ident,
        call_id='call_' + ident,
        name=name,
        arguments=text,
        status='completed',
    )
    return events(item, 'resp_' + ident, {'type': 'response.function_call_arguments.delta', 'delta': text})


def answer(text, ident):
    item = dict(
        type='message',
        id='msg_' + ident,
        role='assistant',
        status='completed',
        content=[dict(type='output_text', text=text, annotations=[])],
    )
    return events(item, 'resp_' + ident, {'type': 'response.output_text.delta', 'delta': text})


def check(binary, surface='json', cancel=False):
    with tempfile.TemporaryDirectory(prefix='reader-transport-') as temp:
        root = Path(temp).resolve()
        home = root / 'home'
        home.mkdir()
        (root / '.harness').mkdir()
        (root / '.harness/settings.json').write_text('{"ai_title":false,"session_recap":false}')
        (root / 'mcp.json').write_text('{"mcpServers":{}}')
        (root / 'evidence.txt').write_text('reader-literal')
        leaders = []
        children = []
        ready = threading.Event()
        release = threading.Event()

        def reply(req):
            model = req.body.get('model')
            data = json.dumps(req.body.get('input', []))
            if model == ROOT:
                leaders.append(req)
                if len(leaders) == 1:
                    return call(
                        'subagent',
                        {
                            'description': 'reader',
                            'prompt': 'Read evidence.txt and return its contents.',
                            'retained': True,
                            'run_in_background': False,
                            'model': CHILD,
                            'isolation': 'shared_cwd',
                        },
                        'warm',
                    )
                if len(leaders) == 2 and not cancel:
                    match = re.search(r'task_id ([0-9a-f]{32})', data)
                    if match:
                        return call(
                            'subagent_resume',
                            {'task_id': match[1], 'message': 'Read evidence.txt again now.', 'wait': True},
                            'follow',
                        )
                return answer('COMPLETE', 'parent')
            if model != CHILD:
                return answer('WRONG_ROUTE', 'wrong')
            children.append(req)
            n = len(children)
            if cancel:
                ready.set()
                release.wait(4)
                return answer('CANCEL_FIXTURE', 'cancel')
            if n in (1, 3):
                return call('read_file', {'path': 'evidence.txt'}, 'read' + str(n))
            return answer('reader-literal', 'evidence' + str(n))

        mock = CodexMock(events_for_request=reply)
        port = mock.start()
        env = dict(
            PATH=os.pathsep.join((str(Path(sys.executable).parent), '/usr/bin', '/bin')),
            HOME=str(home),
            USERPROFILE=str(home),
            # `codex/` below is the sign-in's alias (ADR 0400).
            **signin_env(home, port),
            GRAFF_CODEX_WS='1',
            GRAFF_WS_PREWARM='0',
            GRAFF_WORKER_LATENCY='1',
            GRAFF_MCP_CONFIG=str(root / 'mcp.json'),
            GRAFF_FLEET='off',
            GRAFF_NO_SMOLIFY='1',
            GRAFF_NO_TELEMETRY='1',
            GRAFF_NO_UPDATE_CHECK='1',
            GRAFF_SERVER_COMPACT='0',
            NO_COLOR='1',
        )
        args = [
            '--yolo',
            '--no-resume',
            '--no-orchestrator',
            '--model',
            'codex/' + ROOT,
            '--subagent-model',
            CHILD,
            '--max-model-calls',
            '15',
        ]
        try:
            if surface == 'acp':
                spec = importlib.util.spec_from_file_location(
                    'acp_fixture', Path(__file__).with_name('test-acp-session-load.py')
                )
                module = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(module)
                cli = module.Acp(str(binary), root, home, port, extra_env=env, extra_args=args)
                try:
                    assert 'result' in cli.request('initialize', {'protocolVersion': 1})
                    sid = cli.request('session/new', {'cwd': str(root), 'mcpServers': []})['result'][
                        'sessionId'
                    ]
                    result = cli.request(
                        'session/prompt',
                        {'sessionId': sid, 'prompt': [{'type': 'text', 'text': 'Use the reader.'}]},
                    )
                    assert result.get('result', {}).get('stopReason') == 'end_turn', result
                finally:
                    cli.close()
            else:
                proc = subprocess.Popen(
                    [str(binary), '--json', *args],
                    cwd=root,
                    env=env,
                    text=True,
                    encoding='utf-8',
                    stdin=subprocess.PIPE,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                )
                try:
                    prompt = '{"type":"user","text":"Use the reader."}\n'
                    if cancel:
                        proc.stdin.write(prompt)
                        proc.stdin.flush()
                        assert ready.wait(12), 'worker did not start'
                        began = time.monotonic()
                        out, err = proc.communicate('{"type":"cancel"}\n', timeout=3)
                        assert time.monotonic() - began < 3 and len(children) == 1 and len(leaders) == 1, (
                            len(children),
                            len(leaders),
                        )
                        assert 'CANCEL_FIXTURE' not in out and 'interrupt' in out.lower(), out[-1400:]
                        return
                    out, err = proc.communicate(prompt, timeout=25)
                    assert proc.returncode == 0 and 'COMPLETE' in out, (out[-1200:], err[-500:])
                finally:
                    release.set()
                    if proc.poll() is None:
                        proc.kill()
                        proc.wait()
            assert len(leaders) == 3 and len(children) == 4, (len(leaders), len(children))
            for r in leaders + children:
                assert_signin(r)
            assert all(r.transport == 'ws' for r in leaders) and len({r.connection_id for r in leaders}) == 1
            assert all(r.transport == 'sse' for r in children), [r.transport for r in children]
            assert all('previous_response_id' not in r.body for r in children)
            # The resumed child restarts from its own history: the first run's
            # read and its answer go out again with the follow-up.
            resumed = json.dumps(children[2].body['input'])
            assert 'Read evidence.txt again now.' in resumed and 'reader-literal' in resumed, resumed[-1200:]
            rows = [
                json.loads(l) for f in root.glob('.graff/traces/*.jsonl') for l in f.read_text().splitlines()
            ]
            traces = [r for r in rows if r.get('ev') == 'worker_transport']
            assert len(traces) == len(children), len(traces)
            assert all(
                r['worker_id']
                and r['stages_ms']['frame'] is not None
                and r['route'] == 'http1'
                for r in traces
            )
            assert 'reader-literal' not in json.dumps(traces) and 'local-fixture' not in json.dumps(traces)
        finally:
            release.set()
            mock.stop()


if __name__ == '__main__':
    binary = Path(sys.argv[1]).resolve()
    for surface, cancel in [('json', False), ('acp', False), ('json', True)]:
        check(binary, surface, cancel)
        print(f'PASS {surface}: retained worker over HTTP on the sign-in, cancel={cancel}', flush=True)
