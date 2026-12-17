#!/usr/bin/env python3
"""Offline live REPL and ACP regression for work while a background child runs.

Run: python3 scripts/test-worker-multitask.py --graff PATH
The child is held by an in-process event, not a timing assumption. No provider,
user configuration, desktop, or network service other than loopback is used.
"""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import re
import sys
import tempfile
import threading
import traceback

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'scripts'))
sys.path.insert(0, str(ROOT / 'scripts/eval'))
from mock_model import ScriptedModel


def fixture(name, file):
    spec = importlib.util.spec_from_file_location(name, ROOT / 'scripts' / file)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


events = fixture('worker_events_fixture', 'test-worker-events.py')
acp_background = fixture('acp_background_fixture', 'test-acp-background-subagent.py')

START = 'MULTITASK_ROOT Start a background inspection and independently read input.txt.'
FOLLOW = 'MULTITASK_FOLLOW Answer an unrelated question.'
COLLECT = 'MULTITASK_COLLECT Retrieve the worker notification.'
JOIN = 'Join the held worker now.'
STEER = 'Pause the wait and answer my question instead.'
STEERED = 'MULTITASK_ANSWERED_DURING_JOIN'
REPORT = 'MULTITASK_CHILD_REPORT_42'
FIRST = 'MULTITASK_INDEPENDENT_ANSWER'
SECOND = 'MULTITASK_FOLLOWUP_ANSWER'
DONE = 'MULTITASK_NOTIFICATION_OBSERVED'
TIMEOUT = 20


class Model(ScriptedModel):
    def __init__(self):
        super().__init__([])
        self.lock = threading.Lock()
        self.release = threading.Event()
        self.started = threading.Event()
        self.errors = []
        self.steps = 0
        self.ident = None
        self.notification = None
        self.test_join = False

    def next_reply(self, body):
        super().next_reply(body)
        if not body.get('tools'):
            return {'text': 'Fixture'}
        try:
            users = '\n'.join(str(m.get('content', '')) for m in body['messages'] if m.get('role') == 'user')
            # The child may quote the root task; its own last user message
            # carries a distinct marker. Tool folding can hide subagent.
            markers = re.findall(r'MULTITASK_(ROOT|CHILD|FOLLOW|COLLECT)', users)
            assert markers, 'model request has no task marker'
            if markers[-1] == 'CHILD':
                self.started.set()
                assert self.release.wait(60), 'worker was never released'
                return {'text': REPORT}
            with self.lock:
                self.steps += 1
                step = self.steps
            if step == 1:
                return events.call('subagent', description='Background inspection',
                                   prompt='MULTITASK_CHILD Inspect and report.',
                                   isolation='shared_cwd', run_in_background=True)
            if step == 2:
                self.ident = events.one_id(body)
                assert not self.release.is_set(), 'worker released before independent read'
                return events.call('read_file', path='input.txt')
            if step == 3:
                assert 'INDEPENDENT_INPUT_17' in str(events.last_output(body)), events.last_output(body)
                assert self.started.wait(TIMEOUT), 'worker did not start'
                assert not self.release.is_set()
                return {'text': FIRST}
            if step == 4:
                assert FOLLOW in users and not self.release.is_set(), (users, self.release.is_set())
                return {'text': SECOND}
            if self.test_join and step >= 5:
                if step == 5:
                    assert JOIN in users and not self.release.is_set()
                    return events.call('agent_output', id=self.ident, wait_ms=60000)
                if step == 6:
                    assert STEER in users and not self.release.is_set(), users
                    assert f'[agent {self.ident}: running]' in str(events.last_output(body)), events.last_output(body)
                    return {'text': STEERED}
                step -= 2
            if step == 5:
                assert self.release.is_set() and (COLLECT in users or f'[agent {self.ident} completed]' in users), users
                return events.call('agent_output', ids=[self.ident], mode='next', wait_ms=18000)
            if step == 6:
                row = events.event(body)
                assert row['id'] == self.ident and row.get('kind') == 'completed', row
                assert REPORT in row['message'], row
                self.notification = row
                return events.call('agent_output', ids=[self.ident], mode='next', wait_ms=100)
            if step == 7:
                assert REPORT not in str(events.last_output(body)), events.last_output(body)
                return {'text': DONE}
            raise AssertionError('unexpected root request: ' + str(step))
        except Exception:
            with self.lock:
                self.errors.append(traceback.format_exc())
            self.release.set()
            return {'text': 'MULTITASK_FIXTURE_FAILED'}

    def check(self):
        assert not self.errors, '\n'.join(self.errors)
        assert self.steps == (9 if self.test_join else 7) and self.notification, (self.steps, self.notification)


def repl(binary, work, home, port, model):
    from pty_harness import PtySession
    model.test_join = True
    env = events.isolated_env(home, port)
    env['GRAFF_NO_NATIVE_FOLD'] = '1'
    unset = [key for key in os.environ if key not in env]
    with PtySession(str(binary), ['repl', '--yolo', '--old', '--no-lean', '--model', 'vercel'],
                    cwd=str(work), env=env, unset_env=unset, timeout=TIMEOUT) as session:
        session.wait_for_prompt(timeout=TIMEOUT)
        cursor = len(session.raw)
        session.send_line(START)
        session.wait_for(FIRST, start=cursor, timeout=TIMEOUT)
        session.wait_for_prompt(start=cursor, timeout=TIMEOUT)
        assert model.started.is_set() and not model.release.is_set()
        cursor = len(session.raw)
        session.send(b'\x18')  # Empty composer: inspect the still-running job without a model turn.
        session.wait_for_literal('recent agents', start=cursor)
        session.wait_for_literal('Background inspection', start=cursor)
        session.wait_for_literal('Enter inspect', start=cursor)
        cursor = len(session.raw)
        session.send_text('q')
        session.wait_for_prompt(start=cursor)
        assert not model.release.is_set() and model.steps == 3
        cursor = len(session.raw)
        first, second = FOLLOW.split(' ', 1)
        session.send_text(first + ' ')
        session.send(b'\x18')  # Nonempty composer: do not submit or discard the draft.
        session.send_line(second)
        session.wait_for(SECOND, start=cursor, timeout=TIMEOUT)
        session.wait_for_prompt(start=cursor, timeout=TIMEOUT)
        assert not model.release.is_set(), 'follow-up did not finish while worker was held'
        cursor = len(session.raw)
        session.send_line(JOIN)
        session.wait_for_literal(f'Agent {model.ident} · running · Background inspection · /workers · send a follow-up',
                                 start=cursor, timeout=TIMEOUT)
        session.send_line(STEER)
        session.wait_for_literal(STEERED, start=cursor, timeout=TIMEOUT)
        session.wait_for_prompt(start=cursor, timeout=TIMEOUT)
        cursor = len(session.raw)
        model.release.set()  # The idle prompt must wake on its own, without a collection nudge.
        session.wait_for(DONE, start=cursor, timeout=TIMEOUT + 5)
        session.wait_for_prompt(start=cursor, timeout=TIMEOUT)
        model.check()
        session.send_key('ctrl-d')
        result = session.read_until_exit(timeout=15)
        assert not result.timed_out and result.exit_code == 0, result.text[-2000:]


def acp(binary, work, home, port, model):
    # Match the legacy fixture's unfolded tool surface for stable routing.
    original = events.isolated_env
    def unfolded(home_dir, model_port):
        env = original(home_dir, model_port)
        env['GRAFF_NO_NATIVE_FOLD'] = '1'
        return env
    events.isolated_env = unfolded
    try:
        client = events.IsolatedAcp(binary, work, home, port)
    finally:
        events.isolated_env = original
    try:
        init = client.request('initialize', {'protocolVersion': 1,
            'clientCapabilities': {'_meta': {'graff/backgroundSubagents': True}}})
        assert init['result']['agentCapabilities']['_meta']['graff/backgroundSubagents'] is True
        sid = client.request('session/new', {'cwd': str(work), 'mcpServers': []})['result']['sessionId']
        def prompt(text):
            start = len(client.events)
            response = client.request('session/prompt', {'sessionId': sid,
                'prompt': [{'type': 'text', 'text': text}]}, timeout=TIMEOUT)
            assert response.get('result', {}).get('stopReason') == 'end_turn', response
            return json.dumps(client.events[start:])
        assert FIRST in prompt(START)
        assert model.started.is_set() and not model.release.is_set()
        assert SECOND in prompt(FOLLOW)
        assert not model.release.is_set(), 'follow-up did not finish while worker was held'
        listing = client.request('graff/agents', {'action': 'list', 'scope': 'device'})
        assert any(row.get('session') == sid for row in listing['result']['agents']), listing
        assert not model.release.is_set()
        waiting = [r['params']['update'].get('_meta', {}).get('graff/waiting', {}) for r in client.events
                   if r.get('method') == 'session/update' and r['params'].get('sessionId') == sid]
        assert any(any(a['id'] == model.ident and a['label'] == 'Background inspection' for a in w.get('agents', [])) for w in waiting), waiting
        rows = acp_background.child_events(client)
        assert rows and rows[0]['event']['type'] == 'spawn', rows
        assert not any(row['event']['type'] == 'terminal' for row in rows), rows
        model.release.set()
        terminal = acp_background.drain_until(client, lambda row: row.get('method') == 'graff/subagent_event'
            and row['params']['event']['type'] == 'terminal', timeout=TIMEOUT)
        assert terminal['params']['event']['state'] == 'completed', terminal
        assert DONE in prompt(COLLECT)
        rows = acp_background.child_events(client)
        assert sum(row['event']['type'] == 'terminal' for row in rows) == 1, rows
        assert [row['seq'] for row in rows] == list(range(len(rows))), rows
        model.check()
    finally:
        model.release.set()
        client.close()


def check(binary, surface):
    with tempfile.TemporaryDirectory(prefix='graff-worker-multitask-') as temporary:
        work = Path(temporary).resolve()
        home = work / 'home'
        home.mkdir()
        (home / '.harness').mkdir()
        (home / '.harness/settings.json').write_text('{"ai_title":false,"skills":{"codedbpro":false}}')
        (home / 'empty-mcp.json').write_text('{"mcpServers":{}}')
        (work / 'input.txt').write_text('INDEPENDENT_INPUT_17\n')
        model = Model()
        port = model.start(0)
        try:
            (repl if surface == 'repl' else acp)(binary, work, home, port, model)
        except Exception as exc:
            raise AssertionError(
                f'{surface} failed: root model calls={model.steps}, '
                f'child_started={model.started.is_set()}, released={model.release.is_set()}\n'
                + '\n'.join(model.errors)) from exc
        finally:
            model.release.set()
            model.stop()
    print('PASS', surface, 'independent read and follow-up before child release; one notification')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--graff', type=Path, required=True)
    args = parser.parse_args()
    binary = args.graff.resolve()
    if not binary.is_file():
        parser.error('Graff binary not found: ' + str(binary))
    failures = []
    for surface in ('repl', 'acp'):
        if surface == 'repl' and os.name == 'nt':
            print('SKIP repl: PTY unavailable on Windows')
            continue
        try:
            check(binary, surface)
        except Exception:
            failures.append(surface)
            traceback.print_exc()
    if failures:
        raise SystemExit('FAILED: ' + ', '.join(failures))


if __name__ == '__main__':
    main()
