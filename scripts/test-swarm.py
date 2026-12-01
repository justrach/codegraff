#!/usr/bin/env python3
"""Offline real-binary /swarm regression (ADR 0380).

`/swarm -n 3 <goal>` must reach the root model as one swarm brief with the
launch tool loaded; a batch wider than the cap is refused whole; the allowed
batch runs its children concurrently on one seat; and the root's final turn
sees every report framed as unverified. Surfaces: ACP slash command, --json
`{"type":"swarm"}`, and the piped line REPL.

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


def env_for(home, port):
    env = {k: v for k, v in os.environ.items()
           if not k.endswith('_API_KEY') and not k.startswith(('GRAFF_', 'HARNESS_'))}
    env.update(HOME=str(home), AI_GATEWAY_API_KEY='local', GRAFF_FLEET='off',
               GRAFF_VERCEL_URL=f'http://127.0.0.1:{port}/v1/chat/completions',
               GRAFF_NO_TELEMETRY='1', GRAFF_BEHAVIOR_UPLOAD='off',
               GRAFF_NO_SMOLIFY='1', NO_COLOR='1')
    env.update(fork_fixture.LOCAL_NETWORK_ENV)
    return env


def piped_turn(binary, root, home, port, args, stdin):
    done = subprocess.run([str(binary), *args, '--yolo', '--old', '--no-lean', '--model', 'vercel'],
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


if __name__ == '__main__':
    main()
