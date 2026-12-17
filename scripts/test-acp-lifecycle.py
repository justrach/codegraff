#!/usr/bin/env python3
"""Offline ACP v1 lifecycle regression against a real graff process.

    python3 scripts/test-acp-lifecycle.py [zig-out/bin/graff]
    python3 scripts/test-acp-lifecycle.py --stage compaction --action restart

Each cell gets a new HOME, session, worker and loopback Responses server.
Completing gates the last SSE event after output_item.done; disconnect closes
client stdin during the turn (stdout stays open for observation). Restart
batches a follow-up and Stop, then loads the checkpoint in a fresh process.
Only a new, explicit prompt may continue that interrupted conversation.
"""
import argparse
from contextlib import ExitStack
import importlib.util
from itertools import groupby
import json
import os
from pathlib import Path
import queue
import select
import socket
import subprocess
import tempfile
import threading

spec = importlib.util.spec_from_file_location('replay', Path(__file__).with_name('replay-acp-followups.py'))
replay = importlib.util.module_from_spec(spec)
spec.loader.exec_module(replay)
gate = replay.gate

STAGES = {'headers': 'requesting', 'streaming': 'streaming', 'compaction': 'compacting',
          'tool': 'tool', 'approval': 'approval', 'retrying': 'retrying', 'completing': 'streaming'}
ACTIONS = ('follow-up', 'cancel', 'disconnect', 'restart', 'duplicate')
TERMINAL = {'completed', 'cancelled', 'recoverable', 'failed', 'yielded'}
ROOT, FOLLOW = 'fixture-root-1', 'fixture-update-1'
REJECTED = 'must not see rejected fixture RED-552'
RESUME = 'explicit continuation GREEN-941'
PARTIAL = 'fixture in progress '
TIMEOUT = 8


class Provider:
    """Hold the actual transport boundary, not a sleep after sending a prompt."""
    def __init__(self, stage):
        self.stage = stage
        self.compact = gate.Script()
        self.before = None
        self.blocked = threading.Event()
        self.second = threading.Event()
        self.release = threading.Event()
        self.expired = threading.Event()
        self.mock = gate.CodexMock(events_for_request=self.events, raw_for_request=self.raw,
                                   delay_for_request=lambda q: .005 if self.slow(q) else 0)
        self.port = self.mock.start()

    def close(self):
        self.release.set()
        # Unblock accept before CodexMock.stop joins its listener on Linux.
        try:
            self.mock._sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        self.mock.stop()

    def warm(self, client):
        if self.stage == 'compaction':
            _, window = client.prompt(client.sid, 'start fixture conversation')[-1]
            self.compact.input_tokens = window * 95 // 100 - 100
            client.prompt(client.sid, 'second fixture turn')
            client.prompt(client.sid, 'third fixture turn')
            assert not any(gate.forced(q) for q in self.mock.recorded_requests()), 'premature preflight'
            self.compact.mode, self.compact.input_tokens = 'recovery', 10_000
        self.before = len(self.mock.recorded_requests())

    def calls(self):
        return self.mock.recorded_requests()[self.before:]

    def hold(self, reached):
        reached.set()
        if not self.release.wait(2 * TIMEOUT):
            self.expired.set()

    def raw(self, req):
        if self.before is None:
            return None
        if req.ordinal > self.before + 1:
            # Keep the live turn addressable even if steering already cut the
            # first stream before the client could send a duplicate.
            self.hold(self.second)
        elif self.stage == 'retrying':
            return b''  # drop the first connection; synchronize on graff/turn
        elif self.stage in ('headers', 'compaction'):
            self.hold(self.blocked)
        return None

    def slow(self, req):
        return (self.before is not None and req.ordinal == self.before + 1
                and self.stage in ('streaming', 'completing'))

    def body(self):
        yield replay.created('live')
        if self.stage == 'completing':
            final = replay.result('live', replay.STALE)
            yield replay.delta(replay.STALE)
            yield final[0]
            self.hold(self.blocked)
            yield final[1]
        else:
            yield replay.delta(PARTIAL)
            self.hold(self.blocked)
            yield replay.delta(replay.STALE)
            yield from replay.result('live', PARTIAL + replay.STALE)

    def events(self, req):
        if self.before is None or gate.forced(req):
            return self.compact(req)
        if self.slow(req):
            return self.body()
        if req.ordinal == self.before + 1 and self.stage in ('tool', 'approval'):
            events = replay.result('live', '', tool=True)
            # A readiness FIFO proves execution, not just tool announcement.
            command = 'echo started >> fixture.runs; '
            if self.stage == 'tool':
                command += 'echo ready > fixture.ready; read value < fixture.pipe; '
            command += 'echo TOOL_FINISHED'
            events[0]['item']['arguments'] = json.dumps({'command': command})
            return events
        name = f'answer_{req.ordinal}'
        text = replay.UPDATED if replay.FIRST in json.dumps(req.body['input']) else replay.STALE
        return [replay.created(name), replay.delta(text, name)] + replay.result(name, text)


class Client(gate.Acp):
    """Use the replay reader and request helpers, but allow non-yolo approval."""
    def __init__(self, binary, cwd, env, approval):
        args = [str(binary), 'acp', '--model', gate.MODEL] + ([] if approval else ['--yolo'])
        self.err = (cwd / 'worker.stderr').open('w')
        self.proc = subprocess.Popen(args, cwd=cwd, env=env, start_new_session=True,
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.err)
        self.chunks, self.pending, self.next_id, self.events = queue.SimpleQueue(), b'', 0, []
        threading.Thread(target=self._read, daemon=True).start()
        self.new = {'cwd': str(cwd), 'mcpServers': []}

    def close(self):
        try:
            super().close()
        finally:
            self.proc.stdout.close()

    def request(self, method, params, timeout=TIMEOUT):
        return super().request(method, params, timeout)

    def start(self, load=None):
        result = self.request('initialize', {'protocolVersion': 1, 'clientCapabilities': {'session': {'compaction': {}}}})
        assert result['result']['protocolVersion'] == 1
        self.sid = self.request('session/new', self.new)['result']['sessionId']
        if load:
            assert 'result' in self.request('session/load', {'sessionId': load, **self.new})
            self.sid = load

    def status(self):
        return self.request('graff/status', {'sessionId': self.sid})['result']

    def send(self, **fields):
        self.proc.stdin.write((json.dumps({'jsonrpc': '2.0', **fields}) + '\n').encode())
        self.proc.stdin.flush()

    def post(self, mid, text, target=None, batch_cancel=False):
        params = {'sessionId': self.sid, 'clientUserMessageId': mid, 'prompt': [{'type': 'text', 'text': text}]}
        if target is None:
            params['_meta'] = {'graff/lifecycle': True}
        else:
            params['expectedTurnId'] = target
        self.next_id += 1
        frame = {'jsonrpc': '2.0', 'id': self.next_id, 'method': 'session/prompt', 'params': params}
        self.proc.stdin.write((json.dumps(frame) + '\n').encode())
        if batch_cancel:
            self.cancel()  # one flush, no round trip allowing an answer first
        else:
            self.proc.stdin.flush()
        return self.next_id

    def cancel(self):
        self.send(method='session/cancel', params={'sessionId': self.sid})

    def wait(self, predicate, label):
        for frame in self.events:
            if predicate(frame):
                return frame
        return self.until(predicate, label, timeout=TIMEOUT)

    def reply(self, ident):
        return self.wait(lambda e: e.get('id') == ident and 'method' not in e, f'reply {ident}')

    def ack(self, ident):
        assert self.reply(ident)['result']['stopReason'] == 'end_turn', 'bad v1 steer acknowledgement'

    def turn(self, phases):
        return self.wait(lambda e: e.get('method') == 'graff/turn' and e['params']['phase'] in phases,
                         'phase ' + '/'.join(sorted(phases)))['params']

    def notifications(self, method):
        return [e['params'] for e in self.events if e.get('method') == method]

    def finish(self):
        self.proc.stdin.close()
        assert self.proc.wait(timeout=TIMEOUT) == 0, 'worker did not exit cleanly'
        # Include late notifications and detect duplicate replies even at EOF.
        while (chunk := self.chunks.get(timeout=TIMEOUT)) is not None:
            self.pending += chunk
        self.events.extend(json.loads(line) for line in self.pending.splitlines())
        replies = [e['id'] for e in self.events if 'id' in e and 'method' not in e]
        assert sorted(replies) == list(range(1, self.next_id + 1)), 'missing or duplicate RPC reply'


def snapshot(status, tid, ids, phase=None):
    assert status['turnId'] == tid, 'status lost the turn'
    if phase:
        assert status['phase'] == phase, (status['phase'], phase)
    else:
        assert status['phase'] not in TERMINAL, 'terminal status while the provider is gated'
    rows = status['receipts']
    states = {r['messageId']: r['state'] for r in rows}
    assert len(states) == len(rows) and states.keys() == ids, ('unexpected status receipts', states)
    return states


def reach(client, provider, ready, runs):
    stage = provider.stage
    active = client.turn({STAGES[stage]})
    permission = None
    if stage == 'approval':
        request = client.wait(lambda e: e.get('method') == 'session/request_permission', 'approval')
        assert request['params']['sessionId'] == client.sid
        permission = request['id']
    elif stage == 'tool':
        assert select.select([ready], [], [], TIMEOUT)[0], 'tool never reached FIFO'
        assert os.read(ready, 64) == b'ready\n'
    elif stage == 'retrying':
        assert isinstance(active['reason'], str) and active['reason']
        assert active['willRetry'] is True and active['delayMs'] > 0
        assert active['attempt'] == 1 and active['limit'] > active['attempt'], 'wrong retry ladder'
    else:
        assert provider.blocked.wait(TIMEOUT), f'provider never reached {stage}'
        if stage in ('streaming', 'completing'):
            text = PARTIAL.strip() if stage == 'streaming' else replay.STALE
            client.wait(lambda e: replay.update(e).get('sessionUpdate') == 'agent_message_chunk'
                        and text in replay.update(e)['content']['text'], 'fixture text delta')
    tid = active['turnId']
    assert isinstance(tid, str) and tid
    status = client.status()
    assert status['phase'] == client.notifications('graff/turn')[-1]['phase'], 'stale live status'
    progress = status['progress']
    assert progress['elapsedMs'] >= progress['phaseMs'] and not status['canResume']
    assert progress['windowTokens'] > 0 and progress['idleMs'] <= progress['elapsedMs']
    if stage == 'approval':
        assert progress['state'] == 'awaiting_input' and not progress['canSteer'], progress
    if stage == 'retrying':
        assert progress['attemptsLeft'] == active['limit'] - 1
        assert 0 < progress['retryRemainingMs'] <= active['delayMs']
    if stage in ('approval', 'tool'):
        assert status['checkpoint']['unconfirmed'] == status['checkpoint']['possibleEffects'] == 1, status
    states = snapshot(status, tid, {ROOT})
    assert states[ROOT] in ('queued', 'submitted'), states
    calls = provider.calls()
    assert len(calls) == 1 and calls[0].transport == 'sse', 'missed live transport gate'
    assert gate.forced(calls[0]) == (stage == 'compaction'), 'wrong preflight boundary'
    if stage == 'compaction':
        assert gate.has_blob(calls[0], gate.BLOB), 'missing original context'
    if stage == 'approval':
        assert not runs.exists(), 'tool executed before approval'
    return tid, permission


def check_wire(client, tid, phase, ids):
    turns = client.notifications('graff/turn')
    receipts = client.notifications('graff/receipt')
    assert all(e['turnId'] == tid and e['sessionId'] == client.sid for e in turns + receipts), 'wrong scope'
    seq = [e['seq'] for e in turns]
    assert all(type(n) is int for n in seq) and seq == sorted(set(seq)), 'turn sequence regressed'
    phases = [e['phase'] for e in turns]
    assert phases[0] == 'preparing' and phases[-1] == phase, phases
    assert [p for p in phases if p in TERMINAL] == [phase], phases
    assert {r['messageId'] for r in receipts} == ids, 'missing or spurious receipt'
    if phase == 'completed':
        assert 'settling' in phases, phases
    if phase == 'completed' and FOLLOW in ids:
        assert 'steering' in phases and phases.index('steering') < phases.index('settling'), phases
        chunks = ''.join(replay.update(e)['content']['text'] for e in client.events
                         if replay.update(e).get('sessionUpdate') == 'agent_message_chunk')
        assert replay.UPDATED in chunks, 'updated answer never reached the client'
    latest = {}
    for mid in ids:
        # An idempotent acknowledgement may reiterate the same state. It
        # must not rewind progress or add another provider/history entry.
        states = (r['state'] for r in receipts if r['messageId'] == mid)
        path = [state for state, _ in groupby(states)]
        latest[mid] = path[-1]
        if phase == 'completed':
            assert path in (['queued', 'submitted', 'answered'], ['submitted', 'answered']), (mid, path)
        else:
            assert path[-1] in ('interrupted', 'uncertain'), (mid, path)
            assert path[:-1] in (['queued'], ['queued', 'submitted'], ['submitted']), (mid, path)
    return latest


def check_effects(provider, cwd, sid, action, phase):
    calls = provider.calls()
    inputs = [json.dumps(q.body['input']) for q in calls]
    saved = json.dumps(json.loads((cwd / '.graff/sessions' / f'{sid}.session.json').read_text())['messages'])
    assert not provider.expired.is_set(), 'test proceeded only because a gate timed out'
    assert REJECTED not in saved and all(REJECTED not in body for body in inputs), 'rejected text was delivered'
    accepted = action in ('follow-up', 'duplicate', 'restart')
    assert saved.count(replay.FIRST) == int(accepted), 'acknowledged input lost or duplicated in history'
    runs = cwd / 'fixture.runs'
    stage = provider.stage
    if stage in ('approval', 'tool'):
        ran = stage == 'tool' or action in ('follow-up', 'duplicate')
        assert (runs.read_text().splitlines() if runs.exists() else []) == (['started'] if ran else []), 'tool runs'
        if ran and phase == 'completed':
            assert any(i.get('type') == 'function_call_output' and 'TOOL_FINISHED' in str(i.get('output'))
                       for i in calls[-1].body['input']), 'missing tool output'
    if phase == 'cancelled':
        assert len(calls) == 1, 'unexpected provider action during Stop'
    elif accepted:
        assert len(calls) == 2, 'unexpected provider replay (including stale retry body)'
        assert [b.count(replay.FIRST) for b in inputs] == [0] * (len(calls) - 1) + [1], 'provider delivery count'
        assert not gate.forced(calls[-1]) and replay.UPDATED in saved, 'missing updated answer'
        if stage == 'compaction':
            assert gate.has_blob(calls[-1], gate.BLOB), 'steering lost opaque history'
            assert gate.threshold(calls[-1].body), 'steering dropped the in-stream compaction directive'
    else:
        assert len(calls) == (2 if stage in ('retrying', 'tool', 'approval', 'compaction') else 1), 'EOF replay'


def interact(client, provider, pipe, runs, tid, permission, action):
    ids = {ROOT}
    if action == 'cancel':
        client.cancel()
    elif action == 'disconnect':
        client.proc.stdin.close()
    else:
        ids.add(FOLLOW)
        if action == 'duplicate':
            stale = client.post('wrong-target', REJECTED, 'stale-' + tid)
            assert client.reply(stale)['error']['code'] == -32602, 'accepted stale target'
        client.ack(client.post(FOLLOW, replay.FIRST, tid, batch_cancel=action == 'restart'))
        if action == 'duplicate':
            client.ack(client.post(FOLLOW, replay.FIRST, tid))
            collision = client.post(FOLLOW, REJECTED, tid)
            assert client.reply(collision)['error']['code'] == -32602, 'accepted ID collision'
        if action != 'restart':
            live = snapshot(client.status(), tid, ids)
            assert live[FOLLOW] in ('queued', 'submitted'), 'prematurely settled follow-up'
            if provider.stage in ('headers', 'streaming', 'compaction', 'completing'):
                assert provider.second.wait(TIMEOUT), 'steer waited for the blocked provider'
            if permission is not None:
                assert not runs.exists(), 'steering bypassed permission'
                client.send(id=permission, result={'outcome': {'outcome': 'selected', 'optionId': 'allow_once'}})
    if action not in ('cancel', 'restart'):
        if pipe is not None:
            os.write(pipe, b'continue\n')
        provider.release.set()
    return ids


def exercise(binary, stage, action):
    with ExitStack() as stack:
        tmp = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix='graff-lifecycle-')))
        provider = Provider(stage)
        stack.callback(provider.close)
        cwd, env, _ = gate.fixture(tmp, provider.port)
        env.update(PATH=os.defpath, TERM='dumb', GRAFF_NO_ADOPT='1', GRAFF_NO_SMOLIFY='1', GRAFF_NO_CODEDB_GUARD='1')
        if stage == 'retrying':
            env['GRAFF_FLAKE_RETRY_MS'] = '15000' if action in ('cancel', 'restart') else '1200'

        def worker(load=None):
            acp = Client(binary, cwd, env, stage == 'approval')
            stack.callback(acp.close)
            acp.start(load)
            return acp

        client = worker()
        provider.warm(client)
        assert not client.notifications('graff/turn') and not client.notifications('graff/receipt'), 'non-opt-in leak'
        ready = pipe = None
        if stage == 'tool':
            def fifo(path):
                os.mkfifo(path)
                fd = os.open(path, os.O_RDWR | os.O_NONBLOCK)
                stack.callback(os.close, fd)
                return fd
            ready, pipe = fifo(cwd / 'fixture.ready'), fifo(cwd / 'fixture.pipe')
            stack.callback(os.write, pipe, b'cleanup\n')
        stack.callback(provider.release.set)
        sid = client.sid
        root = client.post(ROOT, gate.PROMPT if stage == 'compaction' else 'Start the synthetic fixture task.')
        runs = cwd / 'fixture.runs'
        tid, permission = reach(client, provider, ready, runs)
        ids = interact(client, provider, pipe, runs, tid, permission, action)
        stop = client.reply(root)['result']['stopReason']
        if action == 'disconnect':
            assert stop in ('end_turn', 'cancelled'), stop
        else:
            assert stop == ('cancelled' if action in ('cancel', 'restart') else 'end_turn'), stop
        phase = 'cancelled' if stop == 'cancelled' else 'completed'
        assert client.turn(TERMINAL)['phase'] == phase, 'terminal phase disagrees with v1 reply'
        status = None if action == 'disconnect' else client.status()
        client.finish()
        provider.release.set()
        final = check_wire(client, tid, phase, ids)
        report = client.notifications('graff/turn')[-1]['report']
        assert report['elapsedMs'] >= 0 and report['verification'] != 'verified'
        work = report['work']
        if stage == 'retrying':
            assert work['retries'] >= 1
            assert (work['recovery'] == 'resumed') == (phase == 'completed'), work
        if stage == 'tool' and phase == 'completed':
            assert work['commands'] == 1 and work['edits'] == 0, work
        updates = [replay.update(e) for e in client.events if replay.update(e).get('sessionUpdate') == 'usage_update']
        if phase == 'completed':
            assert updates, 'no usage meter'
            meter = updates[-1]
            context = meter['_meta']['codegraff/context']
            assert context['remainingTokens'] == max(0, meter['size'] - meter['used'])
            assert context['headroomTokens'] == max(0, context['compactAt'] - meter['used'])
        if status is not None:
            assert snapshot(status, tid, ids, phase) == final, 'terminal status disagrees with notifications'
        check_effects(provider, cwd, sid, action, phase)
        if action in ('restart', 'disconnect', 'duplicate'):
            count = len(provider.calls())
            prior_runs = runs.read_text() if runs.exists() else ''
            fresh = worker(sid)
            assert snapshot(fresh.status(), tid, ids, phase) == final, 'load changed receipts'
            if action == 'duplicate':
                stale = fresh.post('settled-target', REJECTED, tid)
                assert fresh.reply(stale)['error']['code'] == -32602, 'steered a settled turn'
                fresh.ack(fresh.post(FOLLOW, replay.FIRST))
                assert snapshot(fresh.status(), tid, ids, phase) == final, 'duplicate started a new turn'
            assert len(provider.calls()) == count, 'automatic replay on load'
            if action == 'restart':
                fresh.prompt(sid, RESUME)
            fresh.finish()
            assert prior_runs == (runs.read_text() if runs.exists() else ''), 'tool repeated on reload'
            extra = provider.calls()[count:]
            if action == 'restart':
                assert [gate.forced(q) for q in extra] in ([False], [True, False]), 'unexpected retry sequence'
                body = json.dumps(extra[0].body['input'])
                assert body.count(replay.FIRST) == body.count(RESUME) == 1, 'lost or repeated continuation'
                assert body.index(replay.FIRST) < body.index(RESUME), 'reordered continuation'
            else:
                assert not extra, 'late provider replay on load'


def recovery_cases(binary):
    # Two separate clicks can legitimately carry the same words. Stop the
    # process with both acknowledged, before the provider can answer either.
    for version in (1, 2):
        with ExitStack() as stack:
            tmp = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix='graff-receipts-')))
            provider = Provider('retrying')
            stack.callback(provider.close)
            cwd, env, _ = gate.fixture(tmp, provider.port)
            env.update(PATH=os.defpath, TERM='dumb', GRAFF_FLAKE_RETRY_MS='15000', GRAFF_ACP_V2='1')
            client = Client(binary, cwd, env, False)
            stack.callback(client.close)
            if version == 1:
                client.start()
            else:
                init = client.request('initialize', {'protocolVersion': 2, 'capabilities': {},
                                                    'info': {'name': 'fixture', 'version': '1'}})
                assert init['result']['protocolVersion'] == 2
                client.sid = client.request('session/new', client.new)['result']['sessionId']
            provider.warm(client)
            root = client.post(ROOT, 'Start the synthetic fixture task.')
            if version == 2:
                assert client.reply(root)['result']['messageId'] == ROOT
            tid = client.turn({'retrying'})['turnId']
            assert client.status()['retry']['willRetry'] is True
            for mid in (FOLLOW, FOLLOW, 'intentional-repeat'):
                ack = client.reply(client.post(mid, 'repeat fixture update', tid))['result']
                assert ack == ({'stopReason': 'end_turn'} if version == 1 else {'messageId': mid})
            ids = {ROOT, FOLLOW, 'intentional-repeat'}
            assert snapshot(client.status(), tid, ids)[FOLLOW] == 'queued'
            if version == 2:
                assert [replay.update(e)['messageId'] for e in client.events
                        if replay.update(e).get('sessionUpdate') == 'user_message'] == [ROOT, FOLLOW, 'intentional-repeat']
            client.proc.kill()
            assert client.proc.wait(timeout=TIMEOUT) < 0
            fresh = Client(binary, cwd, env, False)
            stack.callback(fresh.close)
            fresh.start(client.sid)
            status = fresh.request('graff/status', {'sessionId': client.sid, 'includePendingText': True})['result']
            assert snapshot(status, tid, ids, 'recoverable') == {
                ROOT: 'uncertain', FOLLOW: 'interrupted', 'intentional-repeat': 'interrupted'}
            assert [r['pendingText'] for r in status['receipts'][1:]] == ['repeat fixture update', 'repeat fixture update']
            fresh.ack(fresh.post(FOLLOW, 'repeat fixture update'))
            assert snapshot(fresh.status(), tid, ids, 'recoverable')[FOLLOW] == 'interrupted'
            assert all(not r.get('pendingText') for r in fresh.status()['receipts'])
            fresh.finish()
            assert len(provider.calls()) == 1, 'crash recovery automatically replayed a prompt'
            print(f'PASS v{version}/crash: two distinct acknowledgements, one retry, no replay', flush=True)


def checkpoint_cases(binary):
    # Stop a real process on either side of the synchronous session save.
    for saved in (False, True):
        with ExitStack() as stack:
            tmp = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix='graff-checkpoint-')))
            provider = Provider('tool')
            stack.callback(provider.close)
            cwd, env, _ = gate.fixture(tmp, provider.port)
            env.update(PATH=os.defpath, TERM='dumb', GRAFF_NO_ADOPT='1', GRAFF_NO_SMOLIFY='1', GRAFF_NO_CODEDB_GUARD='1')
            pipes = []
            for name in ('fixture.ready', 'fixture.pipe'):
                os.mkfifo(cwd / name)
                pipes.append(os.open(cwd / name, os.O_RDWR | os.O_NONBLOCK))
                stack.callback(os.close, pipes[-1])
            client = Client(binary, cwd, env, False)
            stack.callback(client.close)
            stack.callback(os.write, pipes[1], b'cleanup\n')
            client.start()
            provider.warm(client)
            prompt = 'Start the synthetic fixture task.'
            client.post(ROOT, prompt)
            runs = cwd / 'fixture.runs'
            tid, _ = reach(client, provider, pipes[0], runs)
            if saved:
                os.write(pipes[1], b'continue\n')
                assert provider.second.wait(TIMEOUT)
                assert client.status()['checkpoint']['resultsSaved'] == 1
            else:
                beat = client.wait(lambda e: e.get('method') == 'graff/progress', 'tool heartbeat')['params']
                assert beat['phase'] == 'tool' and beat['turnId'] == tid
                assert beat['progress']['elapsedMs'] >= 3000 and beat['progress']['idleMs'] > 0
                assert len(provider.calls()) == 1
            client.proc.kill()
            assert client.proc.wait(timeout=TIMEOUT) < 0
            os.write(pipes[1], b'cleanup\n')
            provider.release.set()
            fresh = Client(binary, cwd, env, False)
            stack.callback(fresh.close)
            fresh.start(client.sid)
            status = fresh.status()
            assert status['phase'] == 'recoverable' and status['canResume'] == saved, status
            assert status['reviewRequired'] != saved and status['canDiscard']
            ck = status['checkpoint']
            assert ck['resultsSaved'] == int(saved) and ck['unconfirmed'] == int(not saved) and ck['ageMs'] >= 0
            assert ck['recent'] == [{'tool': 'shell', 'state': 'result_saved' if saved else 'unconfirmed', 'readOnly': False}], ck
            fresh.ack(fresh.post(ROOT, prompt))
            assert len(provider.calls()) == 1 + int(saved)
            params = {'sessionId': client.sid, 'clientUserMessageId': 'resume', 'prompt': RESUME}
            bad = fresh.request('session/prompt', dict(params, resumeFromTurnId='wrong'))
            assert bad['error']['message'] == 'StaleTurn', bad
            answer = fresh.request('session/prompt', dict(params, resumeFromTurnId=tid))
            if saved:
                assert answer['result']['stopReason'] == 'end_turn', answer
                assert len(provider.calls()) == 3 and 'TOOL_FINISHED' in json.dumps(provider.calls()[-1].body['input'])
                assert fresh.status()['phase'] == 'completed'
            else:
                assert answer['error']['message'] == 'ReviewRequired', answer
                discard = {'sessionId': client.sid, 'expectedTurnId': tid}
                assert fresh.request('graff/discard', discard)['result']['phase'] == 'discarded'
                fresh.ack(fresh.post(ROOT, prompt))
                assert fresh.status()['receipts'][0]['state'] == 'discarded'
                assert len(provider.calls()) == 1
            fresh.finish()
            assert runs.read_text().splitlines() == ['started'], 'command replayed on recovery'
            print('PASS checkpoint:', 'resume saved results' if saved else 'review uncertain effects', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('binary', type=Path, nargs='?', default=Path('zig-out/bin/graff'))
    parser.add_argument('--stage', choices=STAGES, action='append')
    parser.add_argument('--action', choices=ACTIONS, action='append')
    args = parser.parse_args()
    if not __debug__:
        parser.error('run without -O: this regression requires assertions')
    binary = args.binary.resolve(strict=True)
    if not args.stage and not args.action:
        checkpoint_cases(binary)
        recovery_cases(binary)
    for stage in args.stage or STAGES:
        for action in args.action or ACTIONS:
            print(f'ACP lifecycle: {stage}/{action}', flush=True)
            exercise(binary, stage, action)
            print(f'PASS {stage}/{action}', flush=True)


if __name__ == '__main__':
    main()
