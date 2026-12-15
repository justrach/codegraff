#!/usr/bin/env python3
"""Offline regression: a foreground dependency chain must unblock its own slow sibling."""
import argparse
import json
from pathlib import Path
import runpy
import tempfile
import threading

fixture = runpy.run_path(str(Path(__file__).with_name('test-operation-replay.py')))
Client = fixture['Client']


def assignment(label, path, **kwargs):
    return dict(tool='subagent', arguments=dict(
        description=label, prompt=f'Implement fixture-{label}.', isolation='shared_cwd',
        write_set=[path], run_in_background=False, **kwargs))


class Workers(fixture['ScriptedModel']):
    def __init__(self):
        super().__init__([])
        self.joined = threading.Barrier(2, timeout=6)
        self.release = threading.Event()
        self.timed_out = False
        self.order = []

    def next_reply(self, body):
        with self._lock:
            self.requests.append(body)
            if len(self.requests) == 1:
                return dict(tools=[assignment('held', 'docs'), assignment('fast', 'src/a'),
                                   assignment('dependent', 'src/b', depends_on=['fast']),
                                   assignment('overlap', 'src/b/tests')])
            prompt = json.dumps(body['messages'][-1])
            if body['messages'][-1]['role'] == 'tool':
                return dict(text='done')
            label = next(name for name in ('held', 'fast', 'dependent', 'overlap')
                         if f'fixture-{name}.' in prompt)
            self.order.append(label)
        if label in ('held', 'fast'):
            self.joined.wait()
        if label == 'held':
            # Timeout only prevents a hung fixture. A whole-wave barrier or a
            # join in source order cannot reach the last worker without it.
            self.timed_out = not self.release.wait(timeout=6)
        if label == 'overlap':
            self.release.set()
        return dict(text=f'finished {label}')


def scenario(binary, directory, version):
    model = Workers()
    client = Client(binary, directory, model, version)
    try:
        result = client.wait(client.prompt())
        assert 'result' in result, result
        if version == 2:
            assert client.idle.wait(timeout=12)
        assert not model.timed_out, 'unrelated worker blocked its own release'
        assert not model.joined.broken and model.order[2:] == ['dependent', 'overlap'], model.order
        assert len(model.requests) == 6
        data = json.loads(client.replay('--json'))
        plans = [e['schedule'] for e in data['milestones'] if e['phase'] == 'schedule']
        assert [p['reason'] for p in plans] == ['independent', 'independent', 'dependency', 'overlap']
        assert data['summary']['peak'] == 2
        assert len(data['operations']) == 4 and all(op['next'] == 'complete' for op in data['operations'])
    finally:
        model.release.set()
        client.kill()
        model.stop()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--binary', type=Path, default=Path('zig-out/bin/graff'))
    args = parser.parse_args()
    for version in (1, 2):
        with tempfile.TemporaryDirectory() as tmp:
            scenario(str(args.binary.resolve()), Path(tmp), version)
        print(f'PASS ACP {version}: ready dependencies and overlapping writes bypass unrelated work')


if __name__ == '__main__':
    main()
