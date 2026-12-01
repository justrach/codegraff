#!/usr/bin/env python3
"""Offline retained-worker pre-read regression on JSON and ACP."""
import importlib.util
import json
from pathlib import Path
import re
import tempfile
import threading
import traceback

REPO = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('fork_fixture', REPO / 'scripts/test-subagent-fork.py')
fork = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fork)


class ReadModel(fork.ScriptedModel):
    def __init__(self, root, mode):
        super().__init__([])
        self.root, self.mode = root, mode
        self.lock = threading.Lock()
        self.children = []
        self.errors = []
        self.finished = False
        self.parent = self.sequence()
        self.started = False
        self.worker = None

    def next_reply(self, body):
        super().next_reply(body)
        with self.lock:
            try:
                first = next((m for m in body['messages'] if m.get('role') == 'user'), {})
                if 'READ_WORKER_FIXTURE' in json.dumps(first):
                    self.children.append(body)
                    assert len(self.children) <= 2, 'extra worker inference'
                    if len(self.children) == 1:
                        if self.mode == 'both':
                            assert any(m.get('role') == 'tool' and 'OLD_SYNTHETIC_TOKEN' in m.get('content', '') for m in body['messages'])
                        return {'text': 'WARM_COMPLETE'}
                    sent = json.dumps(body['messages'])
                    assert 'FOLLOWUP_READ_REQUEST' in sent and 'WARM_COMPLETE' in sent
                    assert 'FORBIDDEN_SYNTHETIC_BYTES' not in sent
                    if self.mode in ('read', 'both'):
                        latest = next(m for m in reversed(body['messages']) if m.get('role') == 'tool')
                        assert 'UPDATED_SYNTHETIC_TOKEN' in latest['content'] and 'OLD_SYNTHETIC_TOKEN' not in latest['content']
                    else:
                        assert 'UPDATED_SYNTHETIC_TOKEN' not in sent, sent
                    return {'text': 'READ_WORKER_COMPLETE'}
                if not self.started:
                    self.started = True
                    return next(self.parent)
                return self.parent.send(body)
            except Exception:
                self.errors.append(traceback.format_exc())
                return {'text': 'READ_FIXTURE_FAILED'}

    def sequence(self):
        start = {'read_files': ['source.txt'], 'run_in_background': True} if self.mode == 'both' else {'run_in_background': False}
        body = yield fork.tool('subagent', description='Read fixture',
            prompt='READ_WORKER_FIXTURE Warm up and wait.', isolation='shared_cwd', retained=True, **start)
        self.worker = fork.worker_id(body)
        if self.mode == 'both':
            body = yield fork.wait_reply(body)
        assert len(self.children) == 1
        (self.root / 'source.txt').write_text('UPDATED_SYNTHETIC_TOKEN\n')
        args = {'task_id': self.worker, 'message': 'FOLLOWUP_READ_REQUEST'}
        if self.mode in ('read', 'both'):
            args['read_files'] = ['source.txt']
        elif self.mode == 'escape':
            args['read_files'] = ['../secret.txt']
        elif self.mode == 'symlink':
            args['read_files'] = ['linked.txt']
        body = yield fork.tool('subagent_resume', **args)
        if self.mode == 'escape':
            assert 'read_files requires' in fork.last_output(body) and len(self.children) == 1
            self.finished = True
            yield {'text': 'READ_FIXTURE_DONE'}
            return
        body = yield fork.wait_reply(body)
        assert 'READ_WORKER_COMPLETE' in fork.last_output(body), fork.last_output(body)
        assert len(self.children) == 2
        _, data = fork.checkpoint(self.root, self.worker, 'READ_WORKER_COMPLETE')
        record = json.loads(data)
        if self.mode == 'read':
            # Native tool invocation must belong to this retained worker, not the parent.
            history = record['messages']
            calls = [c for m in history for c in m.get('tool_calls', []) if c.get('function', {}).get('name') == 'read_file']
            assert len(calls) == 1
            assert any(m.get('tool_call_id') == calls[0]['id'] and 'UPDATED_SYNTHETIC_TOKEN' in m.get('content', '') for m in history)
        if self.mode == 'symlink':
            assert any(m.get('role') == 'tool' and '[error]' in m.get('content', '').lower() for m in record['messages'])
        self.finished = True
        yield {'text': 'READ_FIXTURE_DONE'}


def check(binary, surface, mode):
    with tempfile.TemporaryDirectory(prefix='graff-resume-reads-') as tmp:
        base = Path(tmp).resolve()
        root = base / 'workspace'
        root.mkdir()
        home = base / 'home'
        home.mkdir()
        (base / 'secret.txt').write_text('FORBIDDEN_SYNTHETIC_BYTES\n')
        (root / 'source.txt').write_text('OLD_SYNTHETIC_TOKEN\n')
        if mode == 'symlink':
            (root / 'linked.txt').symlink_to(base / 'secret.txt')
        model = ReadModel(root, mode)
        port = model.start(0)
        try:
            runner = fork.acp_turn if surface == 'acp' else fork.legacy_turn
            runner(binary, root, home, port, 'READ_ROOT_FIXTURE Run the retained worker fixture.')
            assert not model.errors, '\n'.join(model.errors)
            assert model.finished, 'parent did not finish'
        finally:
            model.stop()
    print('PASS', surface, mode, 'retained worker pre-read')


def run(binary):
    for surface in ('json', 'acp'):
        for mode in ('both', 'read', 'escape', 'symlink', 'absent'):
            check(binary, surface, mode)


if __name__ == '__main__':
    import sys
    run(Path(sys.argv[1] if len(sys.argv) > 1 else REPO / 'zig-out/bin/graff').resolve())
