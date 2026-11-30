#!/usr/bin/env python3
"""Offline real-CLI regression for opt-in child findings and replayable joins.

Run: python3 scripts/test-worker-events.py --graff PATH
The local model's in-memory gates prevent either child finishing until the
parent has actually received both early events. No patched binary, user
configuration, external model, marker files, or GUI are involved.
"""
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
import traceback

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'scripts/eval'))
sys.path.insert(0, str(ROOT / 'scripts'))
from mock_model import ScriptedModel

spec = importlib.util.spec_from_file_location('fork_fixture', ROOT / 'scripts/test-subagent-fork.py')
fork = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fork)

TIMEOUT = 25


def call(name, **arguments):
    return {'tool': name, 'arguments': arguments}


def names(body):
    return {entry.get('function', entry).get('name') for entry in body.get('tools', [])}


def last_output(body):
    return next(m.get('content', '') for m in reversed(body['messages']) if m.get('role') == 'tool')


def expect_error(body, *words):
    text = str(last_output(body))
    assert text.startswith('[error] ') and all(word in text.lower() for word in words), text


def worker(body):
    # A later user-role completion notice may follow the fixture task. Look at
    # all user messages, never at model call counts to identify a child.
    users = '\n'.join(str(m.get('content', '')) for m in body['messages'] if m.get('role') == 'user')
    markers = re.findall(r'WORKER_EVENT:(ROOT|ALPHA|BETA|GAMMA|SILENT|FOREGROUND|IMPLICIT)', users)
    assert markers, 'missing fixture task marker'
    return markers[-1]


def receipt(body):
    text = str(last_output(body))
    pairs = re.findall(r'agent (\d+) started: (Alpha|Beta|Gamma)', text)
    ids = {label.upper(): int(ident) for ident, label in pairs}
    assert set(ids) == {'ALPHA', 'BETA', 'GAMMA'} and len(set(ids.values())) == 3, text
    return ids


def one_id(body):
    text = str(last_output(body))
    match = re.search(r'agent (\d+) started', text)
    assert match, text
    return int(match.group(1))


def event(body):
    raw = last_output(body)
    # OpenAI-style history prefixes failed tool results while retaining the
    # event payload. Successes and failures must both parse as event objects.
    payload = raw.removeprefix('[error] ') if isinstance(raw, str) else raw
    try:
        row = json.loads(payload) if isinstance(payload, str) else payload
    except (TypeError, ValueError) as exc:
        raise AssertionError('agent_output next did not return an event: ' + str(raw)) from exc
    assert isinstance(row, dict), row
    assert isinstance(row.get('id'), int) and isinstance(row.get('message'), str), row
    return row


class Model(ScriptedModel):
    def __init__(self):
        super().__init__([])
        self.lock = threading.Lock()
        self.counts = {}
        self.errors = []
        self.finished = False
        self.release = threading.Event()
        self.posted = threading.Event()

    def next_reply(self, body):
        super().next_reply(body)
        if not body.get('tools'):
            return {'text': 'Fixture'}  # optional automatic title request
        try:
            name = worker(body)
            with self.lock:
                self.counts[name] = self.counts.get(name, 0) + 1
                step = self.counts[name]
            return self.reply(name, step, body)
        except Exception:
            with self.lock:
                self.errors.append(traceback.format_exc())
            self.release.set()
            self.posted.set()
            return {'text': 'WORKER_EVENT_FIXTURE_FAILED'}

    def check(self):
        assert not self.errors, '\n'.join(self.errors)
        assert self.finished, ('parent did not finish', self.counts)


class Handshake(Model):
    """Opted-in findings and a quiet child share one real batch."""
    def __init__(self, per_task):
        super().__init__()
        self.per_task = per_task
        self.ids = {}
        self.notes = {}
        self.terminals = {}
        self.joined_result = None
        self.failed_result = None

    def next_call(self):
        return call('agent_output', ids=list(self.ids.values()), mode='next', wait_ms=18000)

    def reply(self, name, step, body):
        if name != 'ROOT':
            assert name in ('ALPHA', 'BETA', 'GAMMA') and 'subagent' not in names(body), (name, step, names(body))
            if name == 'GAMMA':
                assert step == 1 and 'report_finding' not in names(body), (name, step, names(body))
                assert self.release.wait(TIMEOUT), 'quiet child finished before early findings were read'
                return {'text': 'FINAL_GAMMA'}
            if step == 1:
                assert 'report_finding' in names(body), (name, step, names(body))
                kind = 'finding' if name == 'ALPHA' else 'blocker'
                return call('report_finding', to='parent', kind=kind, message='EARLY_' + name)
            assert step == 2, (name, step)
            assert 'queued' in str(last_output(body)).lower(), last_output(body)
            assert self.release.wait(TIMEOUT), 'parent did not receive both early events before final'
            if name == 'BETA':
                # A terminal provider rejection produces a genuine failed job,
                # not a successful child report containing the word failure.
                return {'http_status': 400, 'error': 'invalid request: FIXTURE_REJECTED'}
            return {'text': 'FINAL_ALPHA'}
        assert 'report_finding' not in names(body), 'parent was offered child-only tool'
        if step == 1:
            assert {'subagent', 'agent_output'} <= names(body), names(body)
            tasks = [{'description': label.title(), 'prompt': 'WORKER_EVENT:' + label + ' Inspect and report.'}
                     for label in ('ALPHA', 'BETA', 'GAMMA')]
            if self.per_task:
                # Opt in the two scouts, leaving the auditor quiet by default.
                tasks[0]['early_findings'] = tasks[1]['early_findings'] = True
                return call('subagent', tasks=tasks, isolation='shared_cwd', run_in_background=True)
            # Also exercise an explicit per-task opt-out from the batch default.
            tasks[2]['early_findings'] = False
            return call('subagent', tasks=tasks, isolation='shared_cwd',
                        early_findings=True, run_in_background=True)
        if step == 2:
            self.ids = receipt(body)
            return self.next_call()
        if step in (3, 4):
            row = event(body)
            assert row.get('kind') in ('finding', 'blocker'), row
            expected = 'ALPHA' if row['kind'] == 'finding' else 'BETA'
            assert row['id'] == self.ids[expected] and row['message'] == 'EARLY_' + expected, row
            assert expected not in self.notes, 'finding was delivered twice'
            self.notes[expected] = row
            if step == 4:
                assert set(self.notes) == {'ALPHA', 'BETA'}, self.notes
                self.release.set()
            return self.next_call()
        if step in (5, 6, 7):
            row = event(body)
            by_id = {ident: label for label, ident in self.ids.items()}
            expected = by_id.get(row['id'])
            assert expected is not None and expected not in self.terminals, row
            assert row.get('kind') == ('failed' if expected == 'BETA' else 'completed'), row
            if expected == 'BETA':
                assert 'fail' in row['message'].lower(), row
            else:
                assert 'FINAL_' + expected in row['message'], row
            self.terminals[expected] = row
            if step < 7:
                return self.next_call()
            assert set(self.terminals) == {'ALPHA', 'BETA', 'GAMMA'}, self.terminals
            return call('agent_output', ids=list(self.ids.values()), wait_ms=18000)
        if step == 8:
            self.joined_result = str(last_output(body))
            for row in self.terminals.values():
                assert row['message'] in self.joined_result, (row, self.joined_result)
            return call('agent_output', ids=list(self.ids.values()), wait_ms=18000)
        if step == 9:
            assert str(last_output(body)) == self.joined_result, last_output(body)
            return call('agent_output', id=self.ids['BETA'], wait_ms=18000)
        if step == 10:
            self.failed_result = str(last_output(body))
            assert self.terminals['BETA']['message'] in self.failed_result, self.failed_result
            expect_error(body)
            return call('agent_output', id=self.ids['BETA'], wait_ms=18000)
        assert step == 11 and str(last_output(body)) == self.failed_result, (step, last_output(body))
        expect_error(body)
        self.finished = True
        return {'text': 'WORKER_HANDSHAKE_OK'}


class ScalarHandshake(Model):
    """The scalar background path offers findings and preserves its join."""
    def __init__(self):
        super().__init__()
        self.ident = None
        self.result = None

    def reply(self, name, step, body):
        if name == 'ALPHA':
            assert 'subagent' not in names(body), names(body)
            if step == 1:
                assert 'report_finding' in names(body), names(body)
                return call('report_finding', to='parent', kind='finding', message='EARLY_SCALAR')
            assert step == 2 and 'queued' in str(last_output(body)).lower(), last_output(body)
            self.posted.set()
            assert self.release.wait(TIMEOUT), 'scalar child finished before parent received its finding'
            return {'text': 'FINAL_SCALAR'}
        assert name == 'ROOT' and 'report_finding' not in names(body), (name, names(body))
        if step == 1:
            assert {'subagent', 'agent_output'} <= names(body), names(body)
            return call('subagent', description='Scalar child', prompt='WORKER_EVENT:ALPHA Inspect and report.',
                        isolation='shared_cwd', early_findings=True, run_in_background=True)
        if step == 2:
            self.ident = one_id(body)
            assert self.posted.wait(TIMEOUT) and not self.errors, 'scalar finding was not queued'
            # The note is already queued: an ambiguous request must not consume it.
            return call('agent_output', id=self.ident, ids=[self.ident], mode='next', wait_ms=18000)
        if step == 3:
            expect_error(body, 'id')
            return call('agent_output', ids=[self.ident], mode='next', wait_ms=18000)
        if step == 4:
            row = event(body)
            assert (row['id'], row.get('kind'), row['message']) == (self.ident, 'finding', 'EARLY_SCALAR'), row
            self.release.set()
            return call('agent_output', id=self.ident, wait_ms=18000)
        if step == 5:
            self.result = str(last_output(body))
            assert 'FINAL_SCALAR' in self.result, self.result
            return call('agent_output', id=self.ident, wait_ms=18000)
        assert step == 6 and str(last_output(body)) == self.result, (step, last_output(body))
        self.finished = True
        return {'text': 'WORKER_SCALAR_OK'}


class Policy(Model):
    """A default background child and non-detached children have no mailbox."""
    def __init__(self, default_background):
        super().__init__()
        self.default_background = default_background

    def reply(self, name, step, body):
        if name != 'ROOT':
            assert name in ('SILENT', 'FOREGROUND', 'IMPLICIT'), name
            assert 'report_finding' not in names(body) and 'subagent' not in names(body), (name, names(body))
            if name == 'SILENT' and step == 1:
                # A forged tool call must not create a note just because the
                # model can name a tool that was absent from its catalog.
                return call('report_finding', to='parent', kind='finding', message='FORGED_CHILD')
            if name == 'SILENT':
                assert step == 2, step
                expect_error(body, 'report_finding')
            else:
                assert step == 1, (name, step)
            return {'text': 'REPORT_' + name}
        assert 'report_finding' not in names(body), 'parent was offered child-only tool'
        if step == 1:
            return call('report_finding', to='parent', kind='finding', message='FORGED_PARENT')
        if step == 2:
            expect_error(body, 'report_finding')
            return call('subagent', description='Silent child', prompt='WORKER_EVENT:SILENT Inspect and report.',
                        isolation='shared_cwd', run_in_background=True)
        if step == 3:
            return call('agent_output', id=one_id(body), wait_ms=18000)
        if step == 4:
            assert 'REPORT_SILENT' in str(last_output(body)), last_output(body)
            return call('subagent', description='Foreground child', prompt='WORKER_EVENT:FOREGROUND Inspect and report.',
                        isolation='shared_cwd', early_findings=True, run_in_background=False)
        if step == 5:
            expect_error(body, 'early_findings', 'background')
            return call('subagent', description='Foreground child', prompt='WORKER_EVENT:FOREGROUND Inspect and report.',
                        isolation='shared_cwd', run_in_background=False)
        if step == 6:
            assert 'REPORT_FOREGROUND' in str(last_output(body)), last_output(body)
            if not self.default_background:
                return call('subagent', description='Implicit child', prompt='WORKER_EVENT:IMPLICIT Inspect and report.',
                            isolation='shared_cwd', early_findings=True)
        if step == 7:
            expect_error(body, 'early_findings', 'background')
            return call('subagent', description='Implicit child', prompt='WORKER_EVENT:IMPLICIT Inspect and report.',
                        isolation='shared_cwd')
        if step == 8:
            assert 'REPORT_IMPLICIT' in str(last_output(body)), last_output(body)
        assert (step == 6 and self.default_background) or step == 8, step
        assert self.counts.get('FOREGROUND') == 1, self.counts
        assert self.counts.get('IMPLICIT', 0) == (0 if self.default_background else 1), self.counts
        self.finished = True
        return {'text': 'WORKER_POLICY_OK'}


def local_env(home, port):
    env = dict(HOME=str(home), AI_GATEWAY_API_KEY='local', GRAFF_FLEET='off',
               GRAFF_VERCEL_URL=f'http://127.0.0.1:{port}/v1/chat/completions',
               GRAFF_NO_TELEMETRY='1', GRAFF_BEHAVIOR_UPLOAD='off', GRAFF_NO_SMOLIFY='1',
               GRAFF_LEARN_AUTO='off', GRAFF_MCP_CONFIG=str(home / 'empty-mcp.json'),
               CODEX_HOME=str(home / '.codex'), CLAUDE_CONFIG_DIR=str(home / '.claude'),
               XDG_CONFIG_HOME=str(home / '.config'), XDG_CACHE_HOME=str(home / '.cache'),
               XDG_DATA_HOME=str(home / '.local/share'), GIT_CONFIG_NOSYSTEM='1',
               **fork.LOCAL_NETWORK_ENV)
    return env


def isolated_env(home, port):
    # Keep platform essentials, not the invoking user's credentials, routes,
    # configuration overrides, proxy settings, or Graff flags.
    allowed = {'PATH', 'LANG', 'LC_ALL', 'LC_CTYPE', 'TMPDIR', 'TMP', 'TEMP',
               'SYSTEMROOT', 'WINDIR', 'COMSPEC', 'PATHEXT'}
    env = {key: value for key, value in os.environ.items() if key.upper() in allowed}
    env.update(local_env(home, port))
    return env


def json_turn(binary, root, home, port, prompt):
    env = isolated_env(home, port)
    env['NO_COLOR'] = '1'
    done = subprocess.run([str(binary), '--json', '--yolo', '--old', '--no-lean', '--model', 'vercel'],
                          cwd=root, env=env, input=json.dumps({'type': 'user', 'text': prompt}) + '\n',
                          text=True, encoding='utf-8', capture_output=True, timeout=120)
    assert done.returncode == 0, (done.returncode, done.stdout[-2000:], done.stderr[-2000:])


class IsolatedAcp(fork.Acp):
    """Reuse the project's ACP reader/requests/cleanup with a clean env."""
    def __init__(self, binary, root, home, port):
        env = isolated_env(home, port)
        env['NO_COLOR'] = '1'
        self.err = open(root / 'acp.stderr', 'w')
        try:
            self.proc = subprocess.Popen([str(binary), 'acp', '--yolo', '--old', '--model', 'vercel'],
                                         cwd=root, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                         stderr=self.err, start_new_session=True)
        except BaseException:
            self.err.close()
            raise
        self.chunks = queue.SimpleQueue()
        self.reader = threading.Thread(target=self._read_stdout, daemon=True)
        self.reader.start()
        self.pending = b''
        self.next_id = 0
        self.events = []


def acp_turn(binary, root, home, port, prompt):
    client = IsolatedAcp(binary, root, home, port)
    try:
        assert 'result' in client.request('initialize', {'protocolVersion': 1})
        sid = client.request('session/new', {'cwd': str(root), 'mcpServers': []})['result']['sessionId']
        response = client.request('session/prompt', {'sessionId': sid,
            'prompt': [{'type': 'text', 'text': prompt}]}, timeout=120)
        assert response.get('result', {}).get('stopReason') == 'end_turn', response
    finally:
        client.close()


def repl_turn(binary, root, home, port, prompt, expected, model):
    from pty_harness import PtySession  # PTYs are unavailable on Windows.
    env = isolated_env(home, port)
    # PtySession overlays its env on the current process. Remove everything
    # else explicitly, including NO_COLOR so the real line editor is enabled.
    unset = [key for key in os.environ if key not in env]
    with PtySession(str(binary), ['repl', '--yolo', '--old', '--no-lean', '--model', 'vercel'],
                    cwd=str(root), env=env, unset_env=unset, color=True, timeout=60) as session:
        session.wait_for_prompt(timeout=60)
        cursor = len(session.raw)
        session.send_line(prompt)
        session.wait_for(re.compile(re.escape(expected) + '|WORKER_EVENT_FIXTURE_FAILED'), start=cursor, timeout=75)
        model.check()  # Do not turn a fixture assertion into a 75s PTY timeout.
        session.wait_for_prompt(start=cursor, timeout=20)
        session.send_key('ctrl-d')
        result = session.read_until_exit(timeout=15)
        assert not result.timed_out and result.exit_code == 0, result.text[-2000:]


def oneshot_turn(binary, root, home, port, prompt, expected, model):
    env = isolated_env(home, port)
    env['NO_COLOR'] = '1'
    done = subprocess.run([str(binary), '--yolo', '--model', 'vercel', '-p', prompt],
                          cwd=root, env=env, text=True, encoding='utf-8', capture_output=True, timeout=100)
    model.check()
    assert done.returncode == 0 and expected in done.stdout, (done.returncode, done.stdout[-2000:], done.stderr[-2000:])


def check(binary, surface, model_class):
    with tempfile.TemporaryDirectory(prefix='graff-worker-events-') as temporary:
        work = Path(temporary).resolve()
        home = work / 'home'
        home.mkdir()
        (home / '.harness').mkdir()
        (home / '.harness/settings.json').write_text('{"ai_title":false,"skills":{"codedbpro":false}}')
        (home / 'empty-mcp.json').write_text('{"mcpServers":{}}')
        # Independent fixture inputs satisfy normal delegation admission. They
        # do not coordinate execution; only threading.Event barriers do that.
        for file in ('alpha.txt', 'beta.txt', 'gamma.txt'):
            (work / file).write_text('Synthetic review input.\n', encoding='utf-8')
        if model_class is Policy:
            model = Policy(surface in ('acp', 'repl'))
        elif model_class is Handshake:
            model = Handshake(per_task=surface in ('json', 'repl'))
        else:
            model = model_class()
        port = model.start(0)
        try:
            prompt = ('WORKER_EVENT:ROOT Use subagents to inspect alpha.txt, beta.txt and gamma.txt '
                      'in parallel. Run the worker event fixture.')
            expected = {Policy: 'WORKER_POLICY_OK', ScalarHandshake: 'WORKER_SCALAR_OK',
                        Handshake: 'WORKER_HANDSHAKE_OK'}[model_class]
            if surface == 'repl':
                repl_turn(binary, work, home, port, prompt, expected, model)
            elif surface == 'oneshot':
                oneshot_turn(binary, work, home, port, prompt, expected, model)
            else:
                runner = acp_turn if surface == 'acp' else json_turn
                runner(binary, work, home, port, prompt)
            model.check()
        finally:
            model.release.set()
            model.stop()
    detail = {Policy: 'opt-in policy', ScalarHandshake: 'scalar finding and replay',
              Handshake: 'mixed batch findings, quiet child, terminals and replay'}[model_class]
    print('PASS', surface, detail)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--graff', required=True, type=Path)
    parser.add_argument('--surface', choices=('json', 'acp', 'repl', 'oneshot'), action='append')
    args = parser.parse_args()
    binary = args.graff.resolve()
    if not binary.is_file():
        parser.error('Graff binary not found: ' + str(binary))
    for surface in args.surface or ('json', 'acp', 'repl', 'oneshot'):
        if surface == 'repl' and os.name == 'nt':
            print('SKIP repl: PTY fixture is unavailable on Windows')
            continue
        for model in ((ScalarHandshake, Handshake) if surface == 'oneshot'
                      else (Policy, ScalarHandshake, Handshake)):
            check(binary, surface, model)


if __name__ == '__main__':
    main()
