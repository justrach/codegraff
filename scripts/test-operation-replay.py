#!/usr/bin/env python3
"""Offline engine integration. No provider accounts, user files or replayed effects."""
import argparse
import json
import math
import os
from pathlib import Path
import queue
import signal
import subprocess
import sys
import tempfile
import threading
import time

sys.path.insert(0, str(Path(__file__).resolve().parent / 'eval'))
from mock_model import ScriptedModel


class HeldModel(ScriptedModel):
    def __init__(self, script):
        super().__init__(script)
        self.waiting = threading.Event()
        self.release = threading.Event()

    def next_reply(self, body):
        reply = super().next_reply(body)
        if len(self.requests) == 1:
            self.waiting.set()
            assert self.release.wait(timeout=12)
        return reply


class Client:
    def __init__(self, binary, directory, model, version):
        self.pending = {}
        self.idle = threading.Event()
        self.replies = queue.Queue()
        self.next_id = 0
        self.sid = None
        self.directory = directory
        self.path = directory / 'events.jsonl'
        self.binary = binary
        port = model.start(0)
        config = directory / '.graff'
        config.mkdir()
        (config / '.config.router').write_text(json.dumps({
            'id': 'fixture', 'base_url': f'http://127.0.0.1:{port}/v1',
            'env_key': 'FIXTURE_API_KEY', 'default_model': 'local',
        }))
        (directory / 'mcp.json').write_text('{"mcpServers":{}}')
        env = dict(HOME=str(directory), PATH=os.environ['PATH'], FIXTURE_API_KEY='local',
                   GRAFF_FLEET='off', GRAFF_NO_TELEMETRY='1', GRAFF_NO_SMOLIFY='1',
                   GRAFF_MCP_CONFIG=str(directory / 'mcp.json'), GRAFF_ACP_V2='1',
                   GRAFF_JOURNAL=str(self.path), GRAFF_NO_CODEDB_GUARD='1')
        self.proc = subprocess.Popen([binary, 'acp', '--model', 'fixture/local', '--yolo'],
                                     cwd=directory, env=env, stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, text=True, start_new_session=True)
        self.reader = threading.Thread(target=self.read, daemon=True)
        self.reader.start()
        self.version = version

    def read(self):
        for line in self.proc.stdout:
            msg = json.loads(line)
            # ACP v2 also emits idle for each child session. Only the root
            # signals that its dependencies have finished and results are saved.
            params = msg.get('params', {})
            if params.get('sessionId') == self.sid and params.get('update', {}).get('state') == 'idle':
                self.idle.set()
            if 'id' in msg:
                self.replies.put(msg)
        self.replies.put(None)

    def send(self, method, **params):
        self.next_id += 1
        if self.sid:
            params.setdefault('sessionId', self.sid)
        payload = dict(jsonrpc='2.0', method=method, params=params, id=self.next_id)
        self.proc.stdin.write(json.dumps(payload) + '\n')
        self.proc.stdin.flush()
        return self.next_id

    def wait(self, number):
        while number not in self.pending:
            value = self.replies.get(timeout=12)
            assert value is not None, 'worker exited'
            self.pending[value['id']] = value
        return self.pending.pop(number)

    def rpc(self, method, **params):
        value = self.wait(self.send(method, **params))
        assert 'result' in value, value
        return value['result']

    def prompt(self):
        assert self.rpc('initialize', protocolVersion=self.version)['protocolVersion'] == self.version
        self.sid = self.rpc('session/new', cwd=str(self.directory))['sessionId']
        self.idle.clear()
        return self.send('session/prompt', prompt=[dict(type='text', text='Implement PRIVATE_SAMPLE now.')])

    def kill(self):
        if self.proc.poll() is None:
            os.killpg(self.proc.pid, signal.SIGKILL)
        self.proc.wait(timeout=5)
        self.reader.join(timeout=2)
        self.proc.stdin.close()
        self.proc.stdout.close()

    def replay(self, *flags, command='replay'):
        raw = subprocess.check_output([self.binary, command, self.path, *flags], cwd=self.directory, timeout=5)
        assert b'PRIVATE_SAMPLE' not in raw and b'"expected"' not in raw
        return raw


def until(probe):
    deadline = time.monotonic() + 8
    while not probe():
        if time.monotonic() > deadline:
            raise AssertionError('boundary not reached')
        time.sleep(.01)


def scenario(binary, directory, version, mode, times):
    proof = directory / 'PRIVATE_SAMPLE.txt'
    write = dict(tool='write_file', arguments=dict(path=proof.name, content='PRIVATE_SAMPLE'))
    shell = lambda cmd: dict(tool='bash', arguments=dict(command=cmd))
    first = shell('printf x >> PRIVATE_SAMPLE.txt; sleep 30') if mode == 'crash' else write
    model = HeldModel([first, dict(tools=[shell('sleep 0.15'), shell('sleep 0.16')]), dict(text='done')])
    client = Client(binary, directory, model, version)
    try:
        turn = client.prompt()
        assert model.waiting.wait(timeout=10)
        if mode == 'crash':
            model.release.set()
            until(proof.exists)
            client.kill()
            start = time.monotonic()
            data = json.loads(client.replay('--json'))
            times['recovery'].append(time.monotonic() - start)
            assert data['operations'][-1]['next'] == 'reconcile_effect', data
            assert data['summary']['turns_open'] == 1 and proof.read_text() == 'x'
            assert b'uncertain outcome' in client.replay('--issue')
            plan = json.loads(client.replay('--json', command='recover'))
            assert plan['read_only'] and not plan['preserve']
            assert {'open_turn', 'reconcile_effect'} <= {s['action'] for s in plan['reconcile']}
            assert proof.read_text() == 'x'  # inspection never repeats the append
            return
        assert 'error' in client.wait(client.send('graff/pause', sessionId='wrong'))
        start = time.monotonic()
        assert client.rpc('graff/pause')['pauseRequested']
        times['pause_ack'].append(time.monotonic() - start)
        model.release.set()
        until(lambda: client.rpc('graff/checkpoint')['paused'])
        assert not proof.exists()
        if mode == 'cancel':
            start = time.monotonic()
            client.send('session/cancel')
            client.wait(turn)
            if version == 2:
                assert client.idle.wait(timeout=12)
            times['cancel'].append(time.monotonic() - start)
            assert not proof.exists()
            assert not json.loads(client.replay('--json'))['operations']
            return
        assert not client.rpc('graff/resume')['paused']
        result = client.wait(turn)
        assert 'result' in result, result
        if version == 2:
            assert client.idle.wait(timeout=12)
        assert proof.read_text() == 'PRIVATE_SAMPLE'
        raw = client.replay('--json')
        assert raw == client.replay('--json')
        data = json.loads(raw)
        ops = data['operations']
        assert len(ops) == 3 and all(op['next'] == 'complete' for op in ops), data
        assert data['summary']['peak'] == 2 and data['summary']['turns_open'] == 0, data
        assert data['summary']['latest_root_batch']['health']['edits'] == 1, data
        assert b'PRIVATE_SAMPLE' not in client.path.read_bytes()
        assert b'**graff:**' in client.replay('--issue')
        op = str(ops[0]['op'])
        plan = json.loads(client.replay('--json', '--check-write', op, proof.name, command='recover'))
        assert len(plan['preserve']) == 3 and plan['comparison']['content_matches']
        cut = json.loads(client.replay('--json', '--until', str(int(op) + 1), '--check-write', op, proof.name))
        assert cut['content_matches'] and cut['operations'][0]['next'] == 'inspect_file'
        proof.write_text('newer changes')
        assert not json.loads(client.replay('--json', '--check-write', op, proof.name))['content_matches']
        assert proof.read_text() == 'newer changes'
    finally:
        model.release.set()
        client.kill()
        model.stop()


def workers(binary, directory):
    def assignment(label, prompt, path, **kwargs):
        return dict(tool='subagent', arguments=dict(description=label, prompt=prompt,
                    isolation='shared_cwd', write_set=[path], run_in_background=False, **kwargs))

    calls = [assignment('Parser', 'Fix the parser.', 'src/parser'),
             assignment('Duplicate', 'Fix the parser.', 'src/parser'),
             assignment('Docs', 'Edit documentation.', 'docs'),
             assignment('Tests', 'Add tests.', 'src/parser/tests', depends_on=['Parser'])]
    # Hold both independent children until both arrive. A serial fallback times out.
    class Workers(HeldModel):
        barrier = threading.Barrier(2, timeout=6)

        def next_reply(self, body):
            with self._lock:
                self.requests.append(body)
                n = len(self.requests)
            if n == 1:
                return dict(tools=calls)
            if n in (2, 3):
                self.barrier.wait()
            return dict(text='finished')

    model = Workers([])
    client = Client(binary, directory, model, 1)
    try:
        result = client.wait(client.prompt())
        assert 'result' in result, result
        data = json.loads(client.replay('--json'))
        plans = [e['schedule'] for e in data['milestones'] if e['phase'] == 'schedule']
        assert [p['reason'] for p in plans] == ['independent', 'duplicate_assignment', 'independent', 'dependency'], data
        assert data['summary']['scheduling_refusals'] == 1
        assert len(model.requests) == 5 and data['summary']['peak'] == 2, data
        assert not model.barrier.broken
        assert len([e for e in data['milestones'] if e['phase'] == 'turn_begin' and e['worker']]) == 3
        assert 'duplicate writable' in json.dumps(model.requests[-1])
        print('PASS disjoint workers overlap, duplicate blocked, dependent waits')
    finally:
        client.kill()
        model.stop()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--binary', type=Path, default=Path('zig-out/bin/graff'))
    parser.add_argument('--rounds', type=int, default=1)
    parser.add_argument('--enforce-targets', action='store_true')
    args = parser.parse_args()
    targets = dict(pause_ack=100, cancel=200, recovery=1000)
    times = {k: [] for k in targets}
    with tempfile.TemporaryDirectory() as tmp:
        workers(str(args.binary.resolve()), Path(tmp))
    for _ in range(args.rounds):
        for version in (1, 2):
            for mode in ('resume', 'cancel', 'crash'):
                with tempfile.TemporaryDirectory() as tmp:
                    scenario(str(args.binary.resolve()), Path(tmp), version, mode, times)
                print(f'PASS ACP {version} {mode}', flush=True)
    for metric, samples in times.items():
        p95 = sorted(samples)[math.ceil(.95 * len(samples)) - 1] * 1000
        print(f'{metric} n={len(samples)} p95={p95:.2f}ms target=<{targets[metric]}ms')
        if args.enforce_targets:
            assert p95 < targets[metric], metric


if __name__ == '__main__':
    main()
