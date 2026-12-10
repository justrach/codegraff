#!/usr/bin/env python3
"""Offline ACP regression (#2031): attempt_completion defers on pending finite shell jobs."""
import importlib.util
import json
import os
import shlex
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('acp_load', REPO / 'scripts/test-acp-session-load.py')
load = importlib.util.module_from_spec(spec)
spec.loader.exec_module(load)


def py_cmd(*args):
    argv = [sys.executable, *(str(a) for a in args)]
    if os.name == 'nt':
        return subprocess.list2cmdline(argv)
    return 'exec ' + shlex.join(argv)


def agent_chunks(client):
    chunks = []
    for e in client.events:
        if e.get('method') != 'session/update':
            continue
        upd = e.get('params', {}).get('update', {})
        if upd.get('sessionUpdate') == 'agent_message_chunk':
            c = upd.get('content', {})
            if isinstance(c, dict) and isinstance(c.get('text'), str):
                chunks.append(c['text'])
    return ''.join(chunks)


def all_user_text(body):
    out = []
    for m in body.get('messages', []):
        if m.get('role') != 'user':
            continue
        c = m.get('content', '')
        if isinstance(c, str):
            out.append(c)
        elif isinstance(c, list):
            for p in c:
                if isinstance(p, dict) and isinstance(p.get('text'), str):
                    out.append(p['text'])
    return '\n'.join(out)


class HeldFiniteModel(load.ScriptedModel):
    def __init__(self, cmd):
        super().__init__([], exhausted_text='unexpected extra model turn')
        self.cmd = cmd
        self.calls = 0
        self.attempt_called = threading.Event()
        self.third_call = threading.Event()
        self.third_body = None

    def next_reply(self, body):
        with self._lock:
            self.requests.append(body)
            tools = body.get('tools') or []
            if not tools:
                return {'text': 'Held finite test'}
            self.calls += 1
            n = self.calls
        if n == 1:
            return {'tool': 'shell', 'arguments': {'command': self.cmd, 'run_in_background': True}}
        if n == 2:
            self.attempt_called.set()
            return {'tool': 'attempt_completion', 'arguments': {'result': '(stopped)'}}
        if n == 3:
            self.third_body = body
            self.third_call.set()
            return {'tool': 'attempt_completion', 'arguments': {'result': 'Verified: FINITE_RESULT_2031'}}
        return {'text': 'unexpected extra model turn'}


class PersistentServerModel(load.ScriptedModel):
    def __init__(self, cmd):
        super().__init__([], exhausted_text='unexpected extra model turn')
        self.cmd = cmd
        self.calls = 0

    def next_reply(self, body):
        with self._lock:
            self.requests.append(body)
            tools = body.get('tools') or []
            if not tools:
                return {'text': 'Server test'}
            self.calls += 1
            n = self.calls
        if n == 1:
            return {'tool': 'shell', 'arguments': {'command': self.cmd, 'run_in_background': True}}
        if n == 2:
            return {'tool': 'attempt_completion', 'arguments': {'result': 'Server started'}}
        return {'text': 'unexpected extra model turn'}


def run_finite_defer(binary):
    with tempfile.TemporaryDirectory(prefix='graff-acp-2031-finite-') as tmp:
        work = Path(tmp)
        home = work / 'home'
        home.mkdir()
        flag = work / 'release.flag'
        started = work / 'started.flag'
        script = work / 'held_test.py'
        script.write_text(
            'import pathlib, sys, time\n'
            'pathlib.Path(sys.argv[1]).write_text("go")\n'
            'flag = pathlib.Path(sys.argv[2])\n'
            'deadline = time.monotonic() + 30\n'
            'while not flag.exists() and time.monotonic() < deadline:\n'
            '    time.sleep(0.05)\n'
            'print("FINITE_RESULT_2031", flush=True)\n'
        )
        cmd = py_cmd(script, started, flag)
        model = HeldFiniteModel(cmd)
        port = model.start(0)
        client = load.Acp(
            binary, work, home, port,
            extra_env={'GRAFF_NO_NATIVE_FOLD': '1'},
            extra_args=('--max-model-calls', '6', '--max-run-tool-calls', '8'),
        )
        prompt_result = {}
        try:
            client.request('initialize', {'protocolVersion': 1})
            sid = client.request('session/new', {'cwd': str(work), 'mcpServers': []})['result']['sessionId']

            def prompt():
                try:
                    prompt_result['response'] = client.request(
                        'session/prompt',
                        {'sessionId': sid, 'prompt': [{'type': 'text', 'text': 'Run the test and report its result.'}]},
                        timeout=15,
                    )
                except BaseException as exc:
                    prompt_result['error'] = exc

            t = threading.Thread(target=prompt, daemon=True)
            t.start()
            assert model.attempt_called.wait(5), 'backend did not reach attempt_completion'
            deadline = time.monotonic() + 5
            while not started.exists() and time.monotonic() < deadline:
                time.sleep(0.02)
            assert started.exists(), 'finite shell job did not start'
            # Hold open: turn must NOT end and '(stopped)' must NOT appear yet.
            time.sleep(0.4)
            assert t.is_alive(), f'ACP turn ended prematurely before release flag: {prompt_result}'
            assert '(stopped)' not in agent_chunks(client), f'premature completion text published: {agent_chunks(client)!r}'
            assert not model.third_call.is_set(), 'third model call happened before finite job finished'

            flag.write_text('release')
            t.join(timeout=10)
            assert not t.is_alive(), 'ACP turn did not finish after release flag'
            assert 'error' not in prompt_result, prompt_result
            done = prompt_result['response']
            assert done['result']['stopReason'] == 'end_turn', done
            assert model.third_call.is_set(), 'backend did not resume after finite job exited'
            # The resumed model request must see the deferred refusal and the job output.
            assert 'FINITE_RESULT_2031' in all_user_text(model.third_body), f'missing job result in resumed turn: {all_user_text(model.third_body)!r}'
            out = agent_chunks(client)
            assert '(stopped)' not in out, f'deferred text leaked into final output: {out!r}'
            assert 'Verified: FINITE_RESULT_2031' in out, f'missing final answer: {out!r}'
        finally:
            flag.write_text('release')
            client.close()
            model.stop()


def run_cancel(binary):
    with tempfile.TemporaryDirectory(prefix='graff-acp-2031-cancel-') as tmp:
        work = Path(tmp)
        home = work / 'home'
        home.mkdir()
        flag = work / 'release.flag'
        script = work / 'held_cancel.py'
        script.write_text(
            'import pathlib, sys, time\n'
            'flag = pathlib.Path(sys.argv[1])\n'
            'deadline = time.monotonic() + 30\n'
            'while not flag.exists() and time.monotonic() < deadline:\n'
            '    time.sleep(0.05)\n'
        )
        cmd = py_cmd(script, flag)
        model = HeldFiniteModel(cmd)
        port = model.start(0)
        client = load.Acp(
            binary, work, home, port,
            extra_env={'GRAFF_NO_NATIVE_FOLD': '1'},
            extra_args=('--max-model-calls', '6', '--max-run-tool-calls', '8'),
        )
        prompt_result = {}
        try:
            client.request('initialize', {'protocolVersion': 1})
            sid = client.request('session/new', {'cwd': str(work), 'mcpServers': []})['result']['sessionId']

            def prompt():
                try:
                    prompt_result['response'] = client.request(
                        'session/prompt',
                        {'sessionId': sid, 'prompt': [{'type': 'text', 'text': 'Run the test.'}]},
                        timeout=10,
                    )
                except BaseException as exc:
                    prompt_result['error'] = exc

            t = threading.Thread(target=prompt, daemon=True)
            t.start()
            assert model.attempt_called.wait(5), 'backend did not reach attempt_completion'
            time.sleep(0.25)
            assert t.is_alive(), f'turn ended before cancel: {prompt_result}'
            client.proc.stdin.write((json.dumps({'jsonrpc': '2.0', 'method': 'session/cancel', 'params': {'sessionId': sid}}) + '\n').encode())
            client.proc.stdin.flush()
            t.join(timeout=5)
            assert not t.is_alive(), 'ACP turn did not honour session/cancel while waiting on finite shell job'
            assert 'error' not in prompt_result, prompt_result
            done = prompt_result['response']
            assert done['result']['stopReason'] == 'cancelled', done
            assert '(stopped)' not in agent_chunks(client), f'deferred text published on cancel: {agent_chunks(client)!r}'
        finally:
            flag.write_text('release')
            time.sleep(0.15)
            client.close()
            model.stop()


def run_persistent_server(binary):
    with tempfile.TemporaryDirectory(prefix='graff-acp-2031-server-') as tmp:
        work = Path(tmp)
        home = work / 'home'
        home.mkdir()
        flag = work / 'stop.flag'
        script = work / 'watch_server.py'
        script.write_text(
            'import pathlib, sys, time\n'
            'flag = pathlib.Path(sys.argv[-1])\n'
            'deadline = time.monotonic() + 30\n'
            'while not flag.exists() and time.monotonic() < deadline:\n'
            '    time.sleep(0.05)\n'
        )
        # `--watch` classifies as persistent in job_class.looksPersistent while
        # still exiting cleanly on flag so Windows temp cleanup never races.
        cmd = py_cmd(script, '--watch', flag)
        model = PersistentServerModel(cmd)
        port = model.start(0)
        client = load.Acp(
            binary, work, home, port,
            extra_env={'GRAFF_NO_NATIVE_FOLD': '1'},
            extra_args=('--max-model-calls', '4', '--max-run-tool-calls', '6'),
        )
        try:
            client.request('initialize', {'protocolVersion': 1})
            sid = client.request('session/new', {'cwd': str(work), 'mcpServers': []})['result']['sessionId']
            done = client.request(
                'session/prompt',
                {'sessionId': sid, 'prompt': [{'type': 'text', 'text': 'Start a local dev server.'}]},
                timeout=10,
            )
            assert done['result']['stopReason'] == 'end_turn', done
            assert 'Server started' in agent_chunks(client), agent_chunks(client)
            assert model.calls == 2, f'persistent server unexpectedly blocked attempt_completion: calls={model.calls}'
        finally:
            flag.write_text('stop')
            time.sleep(0.15)
            client.close()
            model.stop()


def run_foreground_control(binary):
    with tempfile.TemporaryDirectory(prefix='graff-acp-2031-fg-') as tmp:
        work = Path(tmp)
        home = work / 'home'
        home.mkdir()
        model = load.ScriptedModel([
            {'tool': 'shell', 'arguments': {'command': 'echo FG_OK_2031'}},
            {'tool': 'attempt_completion', 'arguments': {'result': 'Foreground passed: FG_OK_2031'}},
        ], exhausted_text='unexpected extra model turn')
        port = model.start(0)
        client = load.Acp(
            binary, work, home, port,
            extra_env={'GRAFF_NO_NATIVE_FOLD': '1'},
            extra_args=('--max-model-calls', '4', '--max-run-tool-calls', '6'),
        )
        try:
            client.request('initialize', {'protocolVersion': 1})
            sid = client.request('session/new', {'cwd': str(work), 'mcpServers': []})['result']['sessionId']
            done = client.request(
                'session/prompt',
                {'sessionId': sid, 'prompt': [{'type': 'text', 'text': 'Run the fast foreground check.'}]},
                timeout=10,
            )
            assert done['result']['stopReason'] == 'end_turn', done
            assert 'Foreground passed: FG_OK_2031' in agent_chunks(client), agent_chunks(client)
        finally:
            client.close()
            model.stop()


def main():
    binary = (Path(sys.argv[1]) if len(sys.argv) > 1 else REPO / 'zig-out/bin/graff').resolve()
    run_finite_defer(binary)
    run_cancel(binary)
    run_persistent_server(binary)
    run_foreground_control(binary)
    print('PASS ACP #2031: attempt_completion defers for finite shell job, honours cancel, and does not block persistent servers')


if __name__ == '__main__':
    main()
