#!/usr/bin/env python3
"""Offline: /compact over ACP reports compaction_update only to clients that
advertise clientCapabilities.session.compaction (ACP v1), and always on an
ACP v2 connection (GRAFF_ACP_V2=1, protocolVersion 2), inside the turn."""
import json, os, queue, shutil, signal, subprocess, sys, tempfile, threading, time
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent / 'eval'))
from mock_model import ScriptedModel


def run(binary, opted, v2=False):
    handoff = 'Summary: the user asked about hash maps; answered.'
    script = [{'text': 'A hash map stores key/value pairs.'},
              {'text': 'Private note: the explanation is complete.'},
              {'text': handoff}]
    model = ScriptedModel(script)
    # Windows keeps a killed process's files open briefly; do not fail on cleanup.
    temp = tempfile.mkdtemp(prefix='acp-compaction-')
    try:
        env = {k: v for k, v in os.environ.items() if not k.endswith('_API_KEY')}
        config = Path(temp) / 'mcp.json'
        config.write_text('{"mcpServers":{}}')
        env.update(HOME=temp, AI_GATEWAY_API_KEY='local', GRAFF_MCP_CONFIG=str(config), GRAFF_NO_TELEMETRY='1', GRAFF_FLEET='off', GRAFF_NO_SMOLIFY='1', GRAFF_NO_CODEDB_GUARD='1')
        if v2:
            env['GRAFF_ACP_V2'] = '1'
        port = model.start(0)
        env['GRAFF_VERCEL_URL'] = f'http://127.0.0.1:{port}/v1/chat/completions'
        proc = subprocess.Popen([binary, 'acp', '--model', 'vercel', '--old', '--no-lean', '--yolo'], cwd=temp, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, start_new_session=os.name == 'posix')
        messages = queue.Queue()
        threading.Thread(target=lambda: [messages.put(l) for l in proc.stdout] and messages.put(None), daemon=True).start()

        def call(id, method, params):
            proc.stdin.write(json.dumps({'jsonrpc': '2.0', 'id': id, 'method': method, 'params': params}) + '\n')
            proc.stdin.flush()
            updates, deadline = [], time.monotonic() + 30
            while True:
                line = messages.get(timeout=max(.01, deadline - time.monotonic()))
                assert line is not None, 'ACP worker exited'
                try:
                    m = json.loads(line)
                except ValueError:
                    continue
                u = m.get('params', {}).get('update', {})
                if u.get('sessionUpdate', '').startswith('compaction'):
                    updates.append(u)
                if m.get('id') == id and 'method' not in m:
                    if not (v2 and method == 'session/prompt'):
                        return m, updates
                    continue  # v2: answered on insertion; the turn ends with state_update idle
                if v2 and method == 'session/prompt' and u.get('sessionUpdate') == 'state_update' and u.get('state') == 'idle':
                    return {'result': {'stopReason': u.get('stopReason')}}, updates
        try:
            caps = {'session': {'compaction': {}}} if opted else {}
            init, _ = call(1, 'initialize', {'protocolVersion': 2} if v2 else {'protocolVersion': 1, 'clientCapabilities': caps})
            assert init['result']['protocolVersion'] == (2 if v2 else 1), init
            result, _ = call(2, 'session/new', {'cwd': temp, 'mcpServers': []})
            sid = result['result']['sessionId']
            call(3, 'session/prompt', {'sessionId': sid, 'prompt': [{'type': 'text', 'text': 'What is a hash map?'}]})
            reply, updates = call(4, 'session/prompt', {'sessionId': sid, 'prompt': [{'type': 'text', 'text': '/compact'}]})
            assert reply.get('result', {}).get('stopReason') == 'end_turn', reply
            # Stop without another prompt: a later user message would mask a
            # skipped save when the summary replaces the entire conversation.
            proc.stdin.close()
            assert proc.wait(timeout=10) == 0
            saved = json.loads((Path(temp) / '.graff/sessions' / f'{sid}.session.json').read_text())
            assert handoff in json.dumps(saved['messages']), 'successful compaction not persisted'
            if not opted:
                assert updates == [], updates
                print('PASS ACP compaction: no updates for a client without the capability', flush=True)
                return
            assert [u['status'] for u in updates] == ['in_progress', 'completed'], updates
            assert updates[0]['compactionId'] == updates[1]['compactionId'], updates
            summary = updates[1]['summary'][0]
            assert summary['type'] == 'text' and summary['text'].strip() == handoff, updates
            print(f"PASS ACP compaction{' (v2, no v1 capability)' if v2 else ''}: in_progress then completed with the summary, before the turn ended", flush=True)
        finally:
            if proc.poll() is None:
                if os.name == 'posix':
                    os.killpg(proc.pid, signal.SIGKILL)
                else:
                    proc.kill()
            proc.wait(timeout=10)
            model.stop()
    finally:
        shutil.rmtree(temp, ignore_errors=True)


if __name__ == '__main__':
    binary = str(Path(sys.argv[1] if len(sys.argv) > 1 else 'zig-out/bin/graff').resolve())
    run(binary, True)
    run(binary, False)
    run(binary, True, v2=True)
