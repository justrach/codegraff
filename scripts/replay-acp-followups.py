#!/usr/bin/env python3
"""Offline ACP follow-up state replay. Pass one or more graff binaries.

The fixture owns its sessions, server and HOME. A successful ACP response is
not evidence of delivery: inspect the next provider input or live steer frame.
"""
import importlib.util
import json
import os
from pathlib import Path
import sys
import tempfile
import threading
import time

spec = importlib.util.spec_from_file_location('gate', Path(__file__).with_name('test-acp-compaction-failure-resend.py'))
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)
CASES = ('headers', 'quiet-body', 'active-body', 'terminal', 'burst', 'tool',
         'ws-active', 'ws-quiet', 'cancel-reload', 'cancel-same', 'queue')
FIRST = 'switch to fixture priority ALPHA-704'
SECOND = 'then check fixture BETA-817'
STALE = 'ORIGINAL_ANSWER'
UPDATED = 'UPDATED_ANSWER'


def created(name):
    return {'type': 'response.created', 'response': {'id': name}}


def delta(text='working ', name='live'):
    return {'type': 'response.output_text.delta', 'item_id': 'msg_' + name, 'output_index': 0,
            'content_index': 0, 'delta': text}


def result(name, text, tool=False):
    item = {'type': 'message', 'id': 'msg_' + name, 'status': 'completed', 'role': 'assistant',
            'content': [{'type': 'output_text', 'text': text, 'annotations': []}]}
    if tool:
        item = {'type': 'function_call', 'id': 'fc_unit', 'call_id': 'call_unit', 'status': 'completed',
                'name': 'shell', 'arguments': json.dumps({'command': 'echo started >> fixture.runs; read value < fixture.pipe; echo TOOL_FINISHED'})}
    response = {'id': name, 'output': [item], 'usage': {'input_tokens': 2000, 'output_tokens': 10, 'total_tokens': 2010}}
    return [{'type': 'response.output_item.done', 'output_index': 0, 'item': item},
            {'type': 'response.completed', 'response': response}]


def update(msg):
    return (msg.get('params') or {}).get('update') or {}


def occurrences(data):
    text = json.dumps(data)
    return (text.count(FIRST), text.count(SECOND))


def replay(binary, case):
    gate.reload_count.GRAFF = Path(binary).resolve()
    ready, release, delivered = threading.Event(), threading.Event(), threading.Event()
    ws = case.startswith('ws-')
    cancel = case.startswith('cancel-')
    two = cancel or case == 'burst'
    times = []

    def pause():
        ready.set()
        if not release.wait(10):
            raise TimeoutError('test did not release provider')

    def raw(req):
        if req.ordinal == 1 and case == 'headers':
            pause()
        return None

    def events(req):
        if req.ordinal != 1:
            times.append(time.monotonic())
            delivered.set()
            return [created('updated'), delta(UPDATED, 'updated')] + result('updated', UPDATED)
        if ws:
            return [created('live')] + [delta() for _ in range(24 if case == 'ws-active' else 2)] + result('live', STALE)
        if case == 'tool':
            return result('live', '', tool=True)
        if case == 'headers':
            return [created('live')] + result('live', STALE)

        def body():
            yield created('live')
            if case == 'active-body':
                yield delta()
            if case == 'terminal':
                yield delta(STALE)
                yield result('live', STALE)[0]
            pause()
            if case == 'terminal':
                # No intervening delta or item event: the next line is final.
                yield result('live', STALE)[-1]
            else:
                yield delta(STALE)
                yield from result('live', STALE)
        return body()

    def on_steer(req, event, remaining):
        times.append(time.monotonic())
        delivered.set()
        return ([{'type': 'response.steer.accepted', 'steer': {'id': 'st1'}},
                 {'type': 'response.incomplete', 'response': {'id': 'live', 'incomplete_details': {'reason': 'steered'}}},
                 created('continued'), delta(UPDATED, 'continued')] + result('continued', UPDATED), [])

    def delay(req):
        if req.ordinal != 1:
            return 0
        if case == 'ws-quiet':
            return 2.0
        return .06 if ws else .01

    mock = gate.CodexMock(events_for_request=events, raw_for_request=raw,
                         delay_for_request=delay, on_steer=on_steer if ws else None)
    port = mock.start()
    try:
        with tempfile.TemporaryDirectory(prefix='graff-followup-') as tmp:
            cwd, env, unset = gate.fixture(Path(tmp), port)
            env = {**{k: v for k, v in os.environ.items() if k not in unset}, **env}
            if ws:
                env['GRAFF_CODEX_WS'] = '1'
            if case == 'queue':
                (cwd / '.harness').mkdir(exist_ok=True)
                (cwd / '.harness/settings.json').write_text('{"followups":"queue"}')
            new = {'cwd': str(cwd), 'mcpServers': []}
            pipe = None
            if case == 'tool':
                os.mkfifo(cwd / 'fixture.pipe')
                pipe = os.open(cwd / 'fixture.pipe', os.O_RDWR | os.O_NONBLOCK)
            acp = gate.Acp(cwd, env, gate.MODEL)

            def send(method, text=None, flush=True):
                frame = {'jsonrpc': '2.0', 'method': method, 'params': {'sessionId': sid}}
                if text is not None:
                    acp.next_id += 1
                    frame['id'] = acp.next_id
                    frame['params']['prompt'] = [{'type': 'text', 'text': text}]
                acp.proc.stdin.write((json.dumps(frame) + '\n').encode())
                if flush:
                    acp.proc.stdin.flush()
                return frame.get('id')

            def wait_for(ident, field='stopReason'):
                reply = next((e for e in acp.events if e.get('id') == ident and 'method' not in e), None)
                if reply is None:
                    reply = acp.until(lambda e: e.get('id') == ident and 'method' not in e, 'reply', timeout=8)
                return reply.get('result', {}).get(field, 'error')

            try:
                acp.request('initialize', {'protocolVersion': 1})
                sid = acp.request('session/new', new)['result']['sessionId']
                root = send('session/prompt', 'Start the synthetic fixture task.')
                if case == 'tool' or ws:
                    expected = 'tool_call' if case == 'tool' else 'agent_message_chunk'
                    acp.until(lambda e: update(e).get('sessionUpdate') == expected, expected, timeout=9)
                else:
                    assert ready.wait(6), 'did not reach blocked state'
                start = time.monotonic()
                # Write bursts and immediate cancellation as one batch. Otherwise
                # a round trip per ACK can let a new request start before cancel.
                follow = send('session/prompt', FIRST, flush=not two)
                if two:
                    second = send('_session/steering', SECOND, flush=not cancel)
                if cancel:
                    send('session/cancel')
                if case != 'queue':
                    assert wait_for(follow) == 'end_turn', 'follow-up not acknowledged'
                if two:
                    assert wait_for(second, 'outcome') == 'injected', 'second input not accepted'
                if case == 'tool':
                    os.write(pipe, b'continue\n')
                elif case in ('headers', 'quiet-body', 'ws-quiet'):
                    delivered.wait(1.5)
                if not cancel:
                    release.set()
                stop = wait_for(root)
                assert stop == ('cancelled' if cancel else 'end_turn'), stop
                release.set()
                if case == 'queue':
                    assert wait_for(follow) == 'end_turn'
                if cancel:
                    assert len(mock.recorded_requests()) == 1, 'unexpected action during cancel'
                    if case == 'cancel-reload':
                        acp.close()
                        acp = gate.Acp(cwd, env, gate.MODEL)
                        acp.request('initialize', {'protocolVersion': 1})
                        acp.request('session/new', new)
                        acp.request('session/load', {'sessionId': sid, **new})
                    acp.prompt(sid, 'Continue the synthetic fixture.')
                acp.close()
                requests = mock.recorded_requests()
                assert requests[0].transport == ('ws' if ws else 'sse'), 'wrong transport'
                inputs = [q.body.get('input') for q in requests[1:]]
                frames = [s.get('input') for s in mock.steers]
                counts = [occurrences(x) for x in inputs + frames]
                expect = (1, int(two))
                ms = round((times[0] - start) * 1000) if times else None
                texts = ''.join(update(e).get('content', {}).get('text', '') for e in acp.events
                                if update(e).get('sessionUpdate') == 'agent_message_chunk')
                if ws:
                    assert len(requests) == len(frames) == 1, 'expected one live steer, not a new request'
                if case == 'tool':
                    assert (cwd / 'fixture.runs').read_text().splitlines() == ['started'], 'tool replayed'
                    assert any(x.get('type') == 'function_call_output' and 'TOOL_FINISHED' in str(x.get('output'))
                               for batch in inputs for x in batch), 'missing tool result'
                if not counts or counts[-1] != expect:
                    status = 'NOT DELIVERED'
                elif case == 'queue' and (STALE not in texts or STALE not in json.dumps(inputs[-1])):
                    status = 'QUEUE INTERRUPTED'
                elif two and json.dumps(inputs[-1]).index(FIRST) > json.dumps(inputs[-1]).index(SECOND):
                    status = 'REORDERED'
                elif case in ('headers', 'quiet-body', 'ws-quiet') and ms >= 1500:
                    status = 'WAITS FOR EVENT'
                elif UPDATED not in texts:
                    status = 'NO UPDATED ANSWER'
                else:
                    status = 'OK'
                session = cwd / '.graff/sessions' / f'{sid}.session.json'
                saved = occurrences(json.loads(session.read_text())['messages']) if session.exists() else None
                if status == 'OK' and saved != expect:
                    status = 'HISTORY MISMATCH'
                return f'{case:14} {status:19} provider_ms={str(ms):5} calls={len(requests)} frames={len(frames)} inputs={counts} saved={saved}'
            finally:
                release.set()
                if pipe is not None:
                    os.close(pipe)
                if acp.proc.poll() is None:
                    acp.close()
    finally:
        mock.stop()


if __name__ == '__main__':
    selected = os.environ.get('REPLAY_CASES', ','.join(CASES)).split(',')
    failed = False
    for path in sys.argv[1:] or ['zig-out/bin/graff']:
        print(path, flush=True)
        for stage in selected:
            assert stage in CASES, stage
            try:
                row = replay(path, stage)
            except Exception as exc:
                row = f'{stage:14} FIXTURE ERROR: {type(exc).__name__} {str(exc)[:160]}'
            print(row, flush=True)
            failed |= ' OK ' not in row
    sys.exit(int(failed))
