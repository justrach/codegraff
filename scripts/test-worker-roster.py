#!/usr/bin/env python3
"""Offline retained-worker roster regression: python3 scripts/test-worker-roster.py --graff PATH."""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import queue
import re
import subprocess
import sys
import tempfile
import threading
import time

SCRIPTS = Path(__file__).resolve().parent
# Run the read-only helper modules without leaving __pycache__ in the tree.
old_bytecode = sys.dont_write_bytecode
sys.dont_write_bytecode = True
sys.path.insert(0, str(SCRIPTS / 'eval'))
try:
    from mock_model import ScriptedModel

    spec = importlib.util.spec_from_file_location('acp_load', SCRIPTS / 'test-acp-session-load.py')
    acp_load = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(acp_load)
finally:
    sys.path.pop(0)
    sys.dont_write_bytecode = old_bytecode

NAME = 'Parser Reader'
NOTICE = '[retained workers]'
FIRST = 'ROSTER_FIRST: Run a synchronous retained reader called Parser Reader in the shared cwd.'
WORK = 'ROSTER_WORK: Read this fixture and report once.'
SECOND = 'ROSTER_SECOND: Continue from the previous turn and reply once.'
WARM = 'ROSTER_WARM_ANSWER'
FIRST_DONE = 'ROSTER_FIRST_DONE'
SECOND_DONE = 'ROSTER_SECOND_DONE'
TIMEOUT = 60
TASK_ID = re.compile(r'\btask_id ([a-f0-9]{32})\b')


def require(condition, detail):
    if not condition:
        raise AssertionError(detail)


def dump(value):
    return json.dumps(value, ensure_ascii=False)


def environment(home, port, enabled):
    allowed = {'PATH', 'LANG', 'LC_ALL', 'LC_CTYPE', 'SYSTEMROOT', 'WINDIR', 'COMSPEC', 'PATHEXT'}
    env = {key: value for key, value in os.environ.items() if key.upper() in allowed}
    env.update(HOME=str(home), USERPROFILE=str(home), APPDATA=str(home / 'appdata'),
               LOCALAPPDATA=str(home / 'localappdata'), TMPDIR=str(home), TMP=str(home), TEMP=str(home),
               XDG_CONFIG_HOME=str(home / '.config'), XDG_CACHE_HOME=str(home / '.cache'),
               XDG_DATA_HOME=str(home / '.local/share'), XDG_STATE_HOME=str(home / '.local/state'),
               CODEX_HOME=str(home / '.codex'), CLAUDE_CONFIG_DIR=str(home / '.claude'),
               GIT_CONFIG_NOSYSTEM='1', NO_PROXY='*', no_proxy='*', NO_COLOR='1',
               AI_GATEWAY_API_KEY='local', GRAFF_VERCEL_URL=f'http://127.0.0.1:{port}/v1/chat/completions',
               GRAFF_FLEET='off', GRAFF_NO_TELEMETRY='1', GRAFF_BEHAVIOR_UPLOAD='off',
               GRAFF_NO_SMOLIFY='1', GRAFF_LEARN_AUTO='off',
               GRAFF_MCP_CONFIG=str(home / 'empty-mcp.json'), GRAFF_WORKER_ROSTER=str(int(enabled)))
    return env


class Client(acp_load.Acp):
    """Use the existing bounded ACP reader and process cleanup for both surfaces."""

    def __init__(self, binary, root, env, surface):
        args = ['acp'] if surface == 'acp' else ['--json', '--no-lean']
        self.err = open(root / 'graff.stderr', 'w', encoding='utf-8')
        try:
            self.proc = subprocess.Popen(
                [str(binary), *args, '--yolo', '--old', '--model', 'vercel'],
                cwd=root, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                stderr=self.err, start_new_session=True)
        except BaseException:
            self.err.close()
            raise
        self.chunks = queue.SimpleQueue()
        self.pending = b''
        self.next_id = 0
        self.events = []
        self.reader = threading.Thread(target=self._read_stdout, daemon=True)
        self.reader.start()

    def json_turn(self, prompt, answer):
        self.proc.stdin.write((dump({'type': 'user', 'text': prompt}) + '\n').encode('utf-8'))
        self.proc.stdin.flush()
        deadline = time.monotonic() + TIMEOUT
        while time.monotonic() < deadline:
            while b'\n' in self.pending:
                line, self.pending = self.pending.split(b'\n', 1)
                row = json.loads(line)
                if row.get('type') == 'turn' and row.get('complete') is True:
                    require(row.get('text', '').strip() == answer, 'unexpected completed turn')
                    return
            try:
                chunk = self.chunks.get(timeout=max(0, deadline - time.monotonic()))
            except queue.Empty:
                break
            if chunk is None:
                raise AssertionError('JSON exited before answering: ' + self.exit_detail())
            self.pending += chunk
        raise AssertionError(f'JSON timed out waiting for {answer}')

    def two_turns(self, surface):
        if surface == 'json':
            self.json_turn(FIRST, FIRST_DONE)
            self.json_turn(SECOND, SECOND_DONE)
            self.proc.stdin.close()
            require(self.proc.wait(timeout=10) == 0, self.exit_detail())
            return
        init = self.request('initialize', {'protocolVersion': 1}, timeout=TIMEOUT)
        require('result' in init, init)
        new = self.request('session/new', {'cwd': self.cwd, 'mcpServers': []}, timeout=TIMEOUT)
        sid = new['result']['sessionId']
        for prompt in (FIRST, SECOND):
            reply = self.request('session/prompt', {'sessionId': sid,
                'prompt': [{'type': 'text', 'text': prompt}]}, timeout=TIMEOUT)
            require(reply.get('result', {}).get('stopReason') == 'end_turn', reply)


def message_text(message):
    content = message.get('content', '')
    if isinstance(content, list):
        return '\n'.join(part.get('text', '') for part in content if isinstance(part, dict))
    return content if isinstance(content, str) else ''


def check_wire(requests, root, enabled):
    require(len(requests) == 4, f'expected root, worker, root continuation, second root; got {len(requests)} requests')
    first, worker, continuation, second = [body['messages'] for body in requests]
    for messages, marker in ((first, FIRST), (worker, WORK), (continuation, FIRST), (second, SECOND)):
        require(any(m.get('role') == 'user' and marker in message_text(m) for m in messages),
                f'missing user prompt {marker!r}')
    for label, messages in (('first root request', first), ('worker request', worker),
                            ('first root continuation', continuation)):
        require(NOTICE not in dump(messages), f'roster leaked into {label}')

    calls = [call for m in continuation if m.get('role') == 'assistant'
             for call in m.get('tool_calls', []) if call.get('function', {}).get('name') == 'subagent']
    require(len(calls) == 1, f'expected one subagent call, got {calls}')
    call_id = calls[0]['id']

    def retained_result(messages):
        results = [message_text(m) for m in messages if m.get('role') == 'tool'
                   and m.get('tool_call_id') == call_id]
        require(len(results) == 1 and WARM in results[0], f'missing synchronous warm tool result: {results}')
        match = TASK_ID.search(results[0])
        require(match is not None, f'missing durable task ID: {results[0]}')
        return match[1]

    ident = retained_result(continuation)
    require(retained_result(second) == ident, 'normal tool history lost or changed the task ID')
    require(any(m.get('role') == 'assistant' and FIRST_DONE in message_text(m) for m in second),
            'second request did not preserve the completed first turn')
    records = list(root.glob(f'.graff/sessions/*/workers/{ident}.json'))
    require(len(records) == 1, f'no unique retained checkpoint for {ident}: {records}')
    record = json.loads(records[0].read_text(encoding='utf-8'))
    require(record['id'] == ident and not record['pending'] and WARM in dump(record['messages']),
            'retained checkpoint does not contain the completed worker answer')

    tagged = [m for m in second if NOTICE in message_text(m)]
    if not enabled:
        require(not tagged and NOTICE not in dump(second), 'disabled roster appeared on the second turn')
        return
    require(len(tagged) == 1, f'expected one separate roster notice, got {tagged}')
    notice = tagged[0]
    content = message_text(notice)
    require(notice.get('role') in ('system', 'developer', 'user') and
            FIRST not in content and SECOND not in content and not notice.get('tool_call_id'),
            f'roster is not separate from conversational history: {notice}')
    require(NAME in content and re.search(rf'\b{re.escape(ident)}\b', content),
            f'roster does not name {NAME} with task ID {ident}: {content}')


def check(binary, surface, enabled):
    with tempfile.TemporaryDirectory(prefix='graff-worker-roster-') as temporary:
        root = Path(temporary).resolve()
        home = root / 'home'
        home.mkdir()
        (home / 'empty-mcp.json').write_text('{"mcpServers":{}}', encoding='utf-8')
        settings = root / '.harness'
        settings.mkdir()
        (settings / 'settings.json').write_text('{"ai_title":false}', encoding='utf-8')
        fixture = ScriptedModel([
            {'tool': 'subagent', 'arguments': {'description': NAME, 'prompt': WORK,
             'isolation': 'shared_cwd', 'retained': True, 'run_in_background': False}},
            {'text': WARM}, {'text': FIRST_DONE}, {'text': SECOND_DONE},
        ])
        port = fixture.start(0)
        try:
            client = Client(binary, root, environment(home, port, enabled), surface)
            try:
                client.cwd = str(root)
                client.two_turns(surface)
                check_wire(fixture.requests, root, enabled)
            finally:
                client.close()
        finally:
            fixture.stop()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--graff', required=True, type=Path)
    binary = parser.parse_args().graff.resolve()
    if not binary.is_file() or not os.access(binary, os.X_OK):
        parser.error(f'not an executable file: {binary}')
    for surface in ('json', 'acp'):
        for enabled in (True, False):
            label = f'{surface} GRAFF_WORKER_ROSTER={int(enabled)}'
            try:
                check(binary, surface, enabled)
            except (AssertionError, KeyError, OSError, subprocess.SubprocessError) as exc:
                raise SystemExit(f'FAIL {label}: {exc}') from exc
            print(f'PASS {label}', flush=True)


if __name__ == '__main__':
    main()
