#!/usr/bin/env python3
"""Offline real-binary /swarm regression (ADR 0380).

`/swarm -n 3 <goal>` must reach the root model as one swarm brief with the
launch tool loaded; a batch wider than the cap is refused whole; the allowed
batch runs its children concurrently on one seat; and the root's final turn
sees every report framed as unverified. Surfaces: ACP slash command, --json
`{"type":"swarm"}`, and the piped line REPL. Over ACP, a parked swarm's idle
wake keeps the cap, and the joined collection leads with a summary line and
ends with the per-agent table, a failed member included (ADR 0383). The
same wake runs over a PTY: piped input has no idle wake polling.

Run: python3 scripts/test-swarm.py --graff PATH
"""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import threading
import traceback

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / 'scripts/eval'))
from mock_model import ScriptedModel

spec = importlib.util.spec_from_file_location('fork_fixture', REPO / 'scripts/test-subagent-fork.py')
fork_fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fork_fixture)

CAP = 3
LABELS = ('ALPHA', 'BETA', 'GAMMA')
GOAL = 'SWARM_TASK:ROOT Write one note per fixture file.'
MARKER = '[harness note: swarm turn'
TIMEOUT = 30


def tool(name, **args):
    return {'tool': name, 'arguments': args}


def last_output(body):
    return json.dumps(next(m for m in reversed(body['messages']) if m.get('role') == 'tool'))


def latest_user(body):
    return json.dumps(next((m for m in reversed(body.get('messages', []))
                            if m.get('role') == 'user'), {}).get('content', ''))


def tool_names(body):
    names = set()
    for t in body.get('tools') or []:
        names.add(t.get('name') or (t.get('function') or {}).get('name'))
    return names


def tasks(labels):
    return [{'description': 'Note ' + label, 'prompt': 'SWARM_TASK:' + label +
             ' Write notes/' + label.lower() + '.txt only; do not commit. Report what you wrote.'}
            for label in labels]


class SwarmModel(ScriptedModel):
    def __init__(self):
        super().__init__([])
        self.lock = threading.Lock()
        self.barrier = threading.Barrier(CAP, timeout=TIMEOUT)
        self.children = {}
        self.parent_count = 0
        self.aux = 0
        self.errors = []
        self.finished = False

    def next_reply(self, body):
        super().next_reply(body)
        markers = re.findall(r'SWARM_TASK:(ROOT|ALPHA|BETA|GAMMA|DELTA)', latest_user(body))
        try:
            if not markers or not body.get('tools'):  # titles and other side requests: no task or no tools
                with self.lock:
                    self.aux += 1
                return {'text': 'Swarm fixture'}
            name = markers[-1]
            if name != 'ROOT':
                with self.lock:
                    assert name not in self.children, 'extra child round: ' + name
                    assert name != 'DELTA', 'a child past the swarm cap started'
                    self.children[name] = body
                # Every child must be in flight before any of them gets an answer.
                self.barrier.wait()
                return {'text': 'SWARM_REPORT_' + name}
            with self.lock:
                self.parent_count += 1
                step = self.parent_count
            if step == 1:
                brief = latest_user(body)
                assert MARKER in brief, brief[:400]
                assert 'at most %d parallel subagents' % CAP in brief, brief[:400]
                assert 'unverified claims' in brief, brief[:400]
                assert 'subagent' in tool_names(body), sorted(tool_names(body))
                return tool('subagent', tasks=tasks(LABELS + ('DELTA',)), isolation='shared_cwd',
                            run_in_background=True)
            if step == 2:
                output = last_output(body)
                assert 'swarm limit' in output and 'no agents started' in output, output
                return tool('subagent', tasks=tasks(LABELS), isolation='shared_cwd', run_in_background=True)
            if step == 3:
                output = last_output(body)
                ids = [int(x) for x in re.findall(r'agent (\d+) started', output)]
                assert len(ids) == CAP and len(set(ids)) == CAP, output
                return tool('agent_output', ids=ids, wait_ms=10000)
            assert step == 4, 'extra parent round: ' + str(step)
            output = last_output(body)
            for label in LABELS:
                assert 'SWARM_REPORT_' + label in output, output
            assert 'not yet verified' in output, output
            self.finished = True
            return {'text': 'SWARM_FIXTURE_DONE'}
        except Exception:
            with self.lock:
                self.errors.append(traceback.format_exc())
            self.barrier.abort()
            return {'text': 'SWARM_FIXTURE_FAILED'}

    def check(self):
        assert not self.errors, '\n'.join(self.errors)
        assert self.finished and self.parent_count == 4, (self.finished, self.parent_count)
        assert set(self.children) == set(LABELS), list(self.children)
        models = [body.get('model') for body in self.children.values()]
        assert all(isinstance(m, str) and m for m in models) and len(set(models)) == 1, models
        assert len(self.requests) == len(LABELS) + 4 + self.aux, (len(self.requests), self.aux)


class WakeModel(ScriptedModel):
    """ADR 0383: the root launches a 2-member batch under a cap of 3
    and ends its turn; one member fails. The idle wake that reports them must
    keep the cap (an over-cap batch is still refused), and the joined
    agent_output leads with a summary line and closes with the agent table."""

    def __init__(self, release_children=None):
        super().__init__([])
        self.lock = threading.Lock()
        self.errors = []
        self.done = threading.Event()
        self.release_children = release_children
        self.state = 'launch'
        self.children = set()
        self.ids = []

    def next_reply(self, body):
        super().next_reply(body)
        user = latest_user(body)
        markers = re.findall(r'SWARM_TASK:(ROOT|ALPHA|BETA|GAMMA|DELTA)', user)
        try:
            if markers and markers[-1] != 'ROOT' and body.get('tools'):
                name = markers[-1]
                with self.lock:
                    assert name in ('ALPHA', 'BETA'), 'a child past the swarm cap started: ' + name
                    self.children.add(name)
                if self.release_children is not None:
                    assert self.release_children.wait(TIMEOUT * 3), 'line REPL never returned to its prompt'
                if name == 'BETA':
                    return {'http_status': 400, 'error': 'invalid request: unsupported parameter'}
                return {'text': 'SWARM_REPORT_ALPHA'}
            if not body.get('tools') or not (markers or '[agent ' in user or self.state != 'launch'):
                return {'text': 'Swarm fixture'}
            with self.lock:
                state = self.state
            if state == 'launch':
                assert MARKER in user and 'at most %d parallel subagents' % CAP in user, user[:400]
                with self.lock:
                    self.state = 'launched'
                return tool('subagent', tasks=tasks(('ALPHA', 'BETA')), isolation='shared_cwd',
                            run_in_background=True)
            if state == 'launched':
                if 'started' in last_output(body) and '[agent ' not in user:
                    with self.lock:
                        self.ids = [int(x) for x in re.findall(r'agent (\d+) started', last_output(body))]
                    return {'text': 'SWARM_PARKED'}
                assert re.search(r'\[agent \d+ (completed|failed)\]', user), user[:400]
                with self.lock:
                    self.state = 'woken'
                return tool('subagent', tasks=tasks(('GAMMA', 'DELTA', 'GAMMA', 'DELTA')), isolation='shared_cwd',
                            run_in_background=True)
            if state == 'woken':
                output = last_output(body)
                assert 'swarm limit' in output and 'no agents started' in output, output
                with self.lock:
                    self.state = 'collecting'
                return tool('agent_output', ids=self.ids, wait_ms=10000)
            if state == 'collecting':
                output = json.loads(last_output(body))['content']
                output = output if isinstance(output, str) else json.dumps(output)
                assert 'agent_output: 1 completed, 1 failed (ids %d)' % self.ids[1] in output, output[:600]
                assert '[agents: id | task | state' in output, output[-800:]
                assert '| Note ALPHA | completed |' in output, output[-800:]
                assert '| Note BETA | failed (retry not safe) |' in output, output[-800:]
                assert 'task: Note BETA' in output, output[:800]
                with self.lock:
                    self.state = 'finished'
                self.done.set()
                return {'text': 'SWARM_WAKE_DONE'}
            return {'text': 'SWARM_WAKE_ACK'}  # a later wake for an already collected agent
        except Exception:
            with self.lock:
                self.errors.append(traceback.format_exc())
            self.done.set()
            return {'text': 'SWARM_FIXTURE_FAILED'}


def check_wake(binary):
    with tempfile.TemporaryDirectory(prefix='graff-swarm-wake-') as tmp:
        root = Path(tmp).resolve()
        home = root / 'home'
        home.mkdir()
        for label in ('ALPHA', 'BETA'):
            (root / (label.lower() + '.txt')).write_text('Synthetic fixture.\n', encoding='utf-8')
        model = WakeModel()
        port = model.start(0)
        client = fork_fixture.Acp(binary, root, home, port, extra_env=fork_fixture.LOCAL_NETWORK_ENV)
        try:
            assert 'result' in client.request('initialize', {'protocolVersion': 1})
            sid = client.request('session/new', {'cwd': str(root), 'mcpServers': []})['result']['sessionId']
            response = client.request('session/prompt', {'sessionId': sid, 'prompt': [
                {'type': 'text', 'text': '/swarm -n %d %s' % (CAP, GOAL)}]}, timeout=120)
            assert response.get('result', {}).get('stopReason') == 'end_turn', response
            assert model.done.wait(TIMEOUT * 3), ('no wake turn finished', model.state, client.exit_detail())
            assert not model.errors, '\n'.join(model.errors)
            assert model.state == 'finished' and model.children == {'ALPHA', 'BETA'}, (model.state, model.children)
        finally:
            client.close()
            model.stop()
    print('PASS acp wake: the parked swarm\'s wake kept its cap; a failed member is in the summary and table')


def env_for(home, port):
    env = {k: v for k, v in os.environ.items()
           if not k.endswith('_API_KEY') and not k.startswith(('GRAFF_', 'HARNESS_'))}
    env.update(HOME=str(home), AI_GATEWAY_API_KEY='local', GRAFF_FLEET='off',
               GRAFF_VERCEL_URL=f'http://127.0.0.1:{port}/v1/chat/completions',
               GRAFF_NO_TELEMETRY='1', GRAFF_BEHAVIOR_UPLOAD='off',
               GRAFF_NO_SMOLIFY='1', NO_COLOR='1')
    env.update(fork_fixture.LOCAL_NETWORK_ENV)
    return env


def line_args(*args):
    return [*args, '--yolo', '--old', '--no-lean', '--model', 'vercel']


def check_line_wake(binary):
    if os.name != 'posix':
        print('SKIP line REPL wake: a POSIX PTY is required')
        return
    from pty_harness import PtySession

    # A pipe takes the noninteractive input path, not readline's idle poll.
    # Hold both replies until the editor comes back so this cannot pass via
    # completion mail delivered during the original turn.
    with tempfile.TemporaryDirectory(prefix='graff-swarm-line-wake-') as tmp:
        root = Path(tmp).resolve()
        home = root / 'home'
        home.mkdir()
        for label in ('ALPHA', 'BETA'):
            (root / (label.lower() + '.txt')).write_text('Synthetic fixture.\n', encoding='utf-8')
        release = threading.Event()
        model = WakeModel(release)
        port = model.start(0)
        env = env_for(home, port)
        try:
            with PtySession(str(binary), line_args('repl'), cwd=str(root), env=env,
                            unset_env=os.environ.keys() - env.keys(), timeout=TIMEOUT * 3) as client:
                start = client.wait_for_prompt()
                client.send_line('/swarm -n %d %s' % (CAP, GOAL))
                parked = client.wait_for(r'(?s)SWARM_PARKED.*\n›\s*$', start=start)
                release.set()
                client.wait_for_literal('SWARM_WAKE_DONE', start=parked)
                assert not model.errors, '\n'.join(model.errors)
                assert model.state == 'finished' and model.children == {'ALPHA', 'BETA'}, (model.state, model.children)
        finally:
            release.set()
            model.stop()
    print('PASS line REPL wake: the parked swarm woke without input, kept its cap and joined the reports')


def piped_turn(binary, root, home, port, args, stdin):
    done = subprocess.run([str(binary), *line_args(*args)],
                          cwd=root, env=env_for(home, port), input=stdin, text=True, encoding='utf-8',
                          capture_output=True, timeout=120)
    assert done.returncode == 0, (done.stdout[-4000:], done.stderr[-2000:])
    return done.stdout


def run_surface(binary, surface, root, home, port):
    if surface == 'acp':
        fork_fixture.acp_turn(binary, root, home, port, '/swarm -n %d %s' % (CAP, GOAL))
    elif surface == 'json':
        piped_turn(binary, root, home, port, ['--json'],
                   json.dumps({'type': 'swarm', 'text': GOAL, 'agents': CAP}) + '\n')
    else:
        out = piped_turn(binary, root, home, port, [], '/swarm -n %d %s\n' % (CAP, GOAL))
        assert 'swarm: up to %d parallel agents' % CAP in out, out[-2000:]


def check(binary, surface):
    with tempfile.TemporaryDirectory(prefix='graff-swarm-') as tmp:
        root = Path(tmp).resolve()
        home = root / 'home'
        home.mkdir()
        for label in LABELS:
            (root / (label.lower() + '.txt')).write_text('Synthetic fixture.\n', encoding='utf-8')
        model = SwarmModel()
        port = model.start(0)
        try:
            run_surface(binary, surface, root, home, port)
            model.check()
        finally:
            model.barrier.abort()
            model.stop()
    print('PASS %s: one swarm brief, over-cap batch refused, %d concurrent children, unverified reports joined'
          % (surface, CAP))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--graff', default=os.environ.get('GRAFF_BIN', str(REPO / 'zig-out/bin/graff')))
    parser.add_argument('--surface', choices=('acp', 'json', 'repl'), action='append')
    args = parser.parse_args()
    binary = Path(args.graff).resolve()
    if not binary.is_file():
        parser.error('Graff binary not found: ' + str(binary))
    for surface in args.surface or ('acp', 'json', 'repl'):
        check(binary, surface)
    if not args.surface or 'acp' in args.surface:
        check_wake(binary)
    if not args.surface or 'repl' in args.surface:
        check_line_wake(binary)


if __name__ == '__main__':
    main()
