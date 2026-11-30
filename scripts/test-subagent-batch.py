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


class BatchModel(ScriptedModel):
    def __init__(self):
        super().__init__([])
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
            assert markers, 'request missing task marker'
            name = markers[-1]
            if name != 'ROOT':
                with self.lock:
                    assert name not in self.children, 'extra child round: ' + name
                    self.children[name] = body
                # No child can receive a response until all distinct children have
                # reached the server. Broken/serial dispatch fails boundedly.
                self.barrier.wait()
                return {'text': 'BATCH_REPORT_' + name}
            with self.lock:
                self.parent_count += 1
                step = self.parent_count
            if step == 1:
                return tool('subagent', tasks=[{'description': 'Batch ' + label,
                    'prompt': 'BATCH_TASK:' + label + ' Return your report.'} for label in LABELS],
                    isolation='shared_cwd', run_in_background=True)
            if step == 2:
                output = last_output(body)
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


def check(binary, surface):
    with tempfile.TemporaryDirectory(prefix='graff-subagent-batch-') as tmp:
        root = Path(tmp).resolve()
        home = root / 'home'
        home.mkdir()
        for name in ('alpha.txt', 'beta.txt', 'gamma.txt'):
            (root / name).write_text('Synthetic fixture.\n', encoding='utf-8')
        model = BatchModel()
        port = model.start(0)
        try:
            runner = fork_fixture.acp_turn if surface == 'acp' else fork_fixture.legacy_turn
            runner(binary, root, home, port, 'BATCH_TASK:ROOT Execute the batch fixture.')
            model.check()
        finally:
            model.barrier.abort()
            model.stop()
    print('PASS ' + surface + ': single batch, concurrent same-model children and joined reports')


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
    print('PASS fixture: barrier and parent state machine')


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


if __name__ == '__main__':
    main()
