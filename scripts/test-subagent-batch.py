#!/usr/bin/env python3
"""Offline real-binary batch regression. Run: python3 scripts/test-subagent-batch.py --graff PATH."""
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

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / 'scripts/eval'))
from mock_model import ScriptedModel

spec = importlib.util.spec_from_file_location('fork_fixture', REPO / 'scripts/test-subagent-fork.py')
fork_fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fork_fixture)

LABELS = ('ALPHA', 'BETA', 'GAMMA')
TIMEOUT = 30


def tool(name, **args):
    return {'tool': name, 'arguments': args}


def last_output(body):
    return json.dumps(next(m for m in reversed(body['messages']) if m.get('role') == 'tool'))


def batch_output(body):
    """The tool results of the latest assistant turn (one call, or a forced-wake batch)."""
    messages = body['messages']
    last_assistant = max((i for i, m in enumerate(messages) if m.get('role') == 'assistant'), default=-1)
    return json.dumps([m for m in messages[last_assistant + 1:] if m.get('role') == 'tool'])


def plain(content):
    if isinstance(content, str):
        return content
    return ''.join(part.get('text', '') for part in content or [] if isinstance(part, dict))


# A headless root (--json, -p) gets each finished background child's report as a
# user-role wake at its next step boundary when nothing has read it yet
# (run_idle.deliver): "[agent N: completed ...] ... Continue the task from this
# result." Whether that lands before the root's agent_output call depends on
# which finishes first, so the fixture must accept it as the root continuing.
REPORT_WAKE = re.compile(r'^\[agent \d+: .*Continue the task from this result\.$', re.S)


def report_wake(message):
    return message.get('role') == 'user' and bool(REPORT_WAKE.match(plain(message.get('content')).strip()))


# Holds the parent's spawn batch until every child has answered, so the children
# are finished before the parent's next step boundary (the deterministic race).
WAIT_FOR_CHILDREN = """import pathlib, sys, time
here = pathlib.Path(__file__).parent
deadline = time.monotonic() + 30
while not all((here / (label + '.done')).exists() for label in %r):
    if time.monotonic() > deadline:
        print('CHILDREN_NOT_SEEN')
        sys.exit(1)
    time.sleep(0.05)
time.sleep(1.5)  # each worker records its finished report after the reply
print('CHILDREN_SETTLED')
""" % (LABELS,)


class BatchModel(ScriptedModel):
    def __init__(self, wait_dir=None):
        super().__init__([])
        self.wait_dir = wait_dir  # set: force the children to finish before the parent's next request
        self.wake_requests = 0
        self.lock = threading.Lock()
        self.barrier = threading.Barrier(len(LABELS), timeout=TIMEOUT)
        self.children = {}
        self.parent_count = 0
        self.errors = []
        self.finished = False
        self.ids = []

    def next_reply(self, body):
        super().next_reply(body)
        latest = next((m for m in reversed(body.get('messages', []))
                       if m.get('role') == 'user'), {})
        markers = re.findall(r'BATCH_TASK:(ROOT|ALPHA|BETA|GAMMA)', json.dumps(latest.get('content', '')))
        try:
            if markers:
                name = markers[-1]
            else:
                # Only the root continuing from a child's report may lack a marker.
                assert report_wake(latest), 'request missing task marker'
                with self.lock:
                    self.wake_requests += 1
                name = 'ROOT'
            if name != 'ROOT':
                with self.lock:
                    assert name not in self.children, 'extra child round: ' + name
                    self.children[name] = body
                # No child can receive a response until all distinct children have
                # reached the server. Broken/serial dispatch fails boundedly.
                self.barrier.wait()
                if self.wait_dir is not None:
                    (self.wait_dir / (name + '.done')).write_text('answered\n', encoding='utf-8')
                return {'text': 'BATCH_REPORT_' + name}
            with self.lock:
                self.parent_count += 1
                step = self.parent_count
            if step == 1:
                spawn = tool('subagent', tasks=[{'description': 'Batch ' + label,
                    'prompt': 'BATCH_TASK:' + label + ' Return your report.'} for label in LABELS],
                    isolation='shared_cwd', run_in_background=True)
                if self.wait_dir is None:
                    return spawn
                # The children finish before the parent's next request, so that
                # request carries their report wakes as its latest user messages.
                return {'tools': [spawn, tool('bash', command='python3 fixture_wait/wait.py')]}
            if step == 2:
                output = batch_output(body)
                if self.wait_dir is not None:
                    assert 'CHILDREN_SETTLED' in output, output
                ids = [int(x) for x in re.findall(r'agent (\d+) started', output)]
                assert len(ids) == len(LABELS) and len(set(ids)) == len(LABELS), output
                self.ids = ids
                return tool('agent_output', ids=ids, wait_ms=10000)
            assert step == 3, 'extra parent round: ' + str(step)
            output = last_output(body)
            for label in LABELS:
                assert 'BATCH_REPORT_' + label in output, output
            self.finished = True
            return {'text': 'BATCH_FIXTURE_DONE'}
        except Exception:
            with self.lock:
                self.errors.append(traceback.format_exc())
            self.barrier.abort()
            return {'text': 'BATCH_FIXTURE_FAILED'}

    def check(self):
        assert not self.errors, '\n'.join(self.errors)
        assert self.finished and self.parent_count == 3, (self.finished, self.parent_count)
        assert set(self.children) == set(LABELS), list(self.children)
        models = [body.get('model') for body in self.children.values()]
        assert all(isinstance(m, str) and m for m in models) and len(set(models)) == 1, models
        assert len(self.requests) == len(LABELS) + 3, len(self.requests)


def check(binary, surface, force_wake=False):
    with tempfile.TemporaryDirectory(prefix='graff-subagent-batch-') as tmp:
        root = Path(tmp).resolve()
        home = root / 'home'
        home.mkdir()
        for name in ('alpha.txt', 'beta.txt', 'gamma.txt'):
            (root / name).write_text('Synthetic fixture.\n', encoding='utf-8')
        wait_dir = None
        if force_wake:
            wait_dir = root / 'fixture_wait'
            wait_dir.mkdir()
            (wait_dir / 'wait.py').write_text(WAIT_FOR_CHILDREN, encoding='utf-8')
        model = BatchModel(wait_dir)
        port = model.start(0)
        try:
            runner = fork_fixture.acp_turn if surface == 'acp' else fork_fixture.legacy_turn
            runner(binary, root, home, port, 'BATCH_TASK:ROOT Execute the batch fixture.')
            model.check()
            if force_wake:
                assert model.wake_requests >= 1, 'the forced child reports never reached the parent as a wake'
        finally:
            model.barrier.abort()
            model.stop()
    print('PASS ' + surface + ': single batch, concurrent same-model children and joined reports'
          + (f', root continued from background report wakes ({model.wake_requests} requests)' if force_wake else ''))


def fixture_check():
    """Exercise the gate and scripted parent without starting a binary or server."""
    model = BatchModel()
    def body(content, model_name='pinned'):
        return {'model': model_name, 'messages': [{'role': 'user', 'content': content}]}
    first = model.next_reply(body('BATCH_TASK:ROOT'))
    assert first['tool'] == 'subagent' and len(first['arguments']['tasks']) == len(LABELS)
    replies = {}
    threads = [threading.Thread(target=lambda label=label: replies.update(
        {label: model.next_reply(body('BATCH_TASK:' + label))})) for label in LABELS]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join(TIMEOUT + 1)
        assert not thread.is_alive()
    assert all(replies[label]['text'] == 'BATCH_REPORT_' + label for label in LABELS)
    receipt = body('BATCH_TASK:ROOT')
    receipt['messages'].append({'role': 'tool', 'content': ' '.join(
        '[agent %d started: Batch %s]' % (i + 1, label) for i, label in enumerate(LABELS))})
    wait = model.next_reply(receipt)
    assert wait['tool'] == 'agent_output' and wait['arguments']['ids'] == [1, 2, 3]
    receipt['messages'][-1]['content'] = ' '.join('BATCH_REPORT_' + label for label in LABELS)
    assert model.next_reply(receipt)['text'] == 'BATCH_FIXTURE_DONE'
    model.check()
    # A request whose latest user message is a child's report wake is the root
    # continuing; any other request without a marker is still an error.
    woken = BatchModel()
    woken.parent_count = 1
    wake = body('BATCH_TASK:ROOT')
    wake['messages'] += [
        {'role': 'assistant', 'content': None},
        {'role': 'tool', 'content': ' '.join(
            '[agent %d started: Batch %s]' % (i + 1, label) for i, label in enumerate(LABELS))},
        {'role': 'user', 'content': '[agent 1: completed · Batch ALPHA]\nBATCH_REPORT_ALPHA\nContinue the task from this result.'},
    ]
    assert woken.next_reply(wake)['tool'] == 'agent_output' and woken.wake_requests == 1, woken.errors
    stray = BatchModel()
    stray.next_reply(body('no marker and no report'))
    assert stray.errors and 'request missing task marker' in stray.errors[0], stray.errors
    print('PASS fixture: barrier, parent state machine and report-wake routing')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--graff', default=os.environ.get('GRAFF_BIN', str(REPO / 'zig-out/bin/graff')))
    parser.add_argument('--fixture-check', action='store_true', help='test fixture only; do not run Graff')
    args = parser.parse_args()
    if args.fixture_check:
        fixture_check()
        return
    binary = Path(args.graff).resolve()
    if not binary.is_file():
        parser.error('Graff binary not found: ' + str(binary))
    for surface in ('json', 'acp'):
        check(binary, surface)
    # The report wake only exists on headless roots, so the forced race runs on
    # --json. Its helper is started through the shell tool as `python3 ...`,
    # which the Windows shell does not guarantee, so it stays off Windows.
    if sys.platform == 'win32':
        print('SKIP json forced report wake: fixture helper runs through a POSIX shell')
    else:
        check(binary, 'json', force_wake=True)


if __name__ == '__main__':
    main()
