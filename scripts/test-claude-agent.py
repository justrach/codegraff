#!/usr/bin/env python3
"""Claude Agent (ADR 0309) end to end against a fake `claude`, offline.

The fake speaks the Agent SDK control protocol the way `claude` 2.1.x does:
it answers `initialize`, lists graff's tools over the tunnelled MCP server,
streams a response that calls `write_file`, holds the call until graff's own
loop has run it, then answers. Asserts:

- graff's tools reach the model as the `graff` SDK server; the user line is
  client-composed and graff's system prompt replaces Claude Code's
- the held `tools/call` is answered with graff's real result, matched by
  `_meta["claudecode/toolUseId"]`, and the file graff wrote exists
- the second step reuses the same `claude` process (one spawn per run)
- Claude Code's own login is never read: the fake sees no graff credential

A second run has the model call `rlm` with `llm_query`: the sub-query runs on
its own tools-off `claude` process and its answer reaches the held call,
while the chat's process carries on (no restart, one process each).

A third run loads a tool, so graff tells Claude Code its list changed; the
fake is already streaming the next response then. Those first events must
reach the turn, not be dropped while graff waits for the re-list (that left a
response with no message_start: "unparseable response").

A last run is an ACP v2 session (GRAFF_ACP_V2=1, protocol 2) whose first turn
ends on attempt_completion, a call Claude Code still holds. The next prompt
must reach a fresh process as its own user turn, never inside that call's
result (ADR 0309 addendum), and the restart must not show on the v2 wire: one
user_message and one running/idle pair per prompt, distinct message ids.
"""
import json, os, shutil, subprocess, sys, tempfile
from pathlib import Path

FAKE = r'''#!/usr/bin/env python3
import json, os, sys
log = open(os.environ["FAKE_CLAUDE_LOG"], "a")
def note(kind, obj): log.write(json.dumps({"kind": kind, "obj": obj}) + "\n"); log.flush()
note("argv", sys.argv[1:])
note("env", {k: v for k, v in os.environ.items() if k.startswith("CLAUDE") or k in ("MCP_TOOL_TIMEOUT", "DISABLE_AUTO_COMPACT")})
def out(obj): sys.stdout.write(json.dumps(obj) + "\n"); sys.stdout.flush()
def read():
    line = sys.stdin.readline()
    if not line: sys.exit(0)
    obj = json.loads(line); note("in", obj); return obj
def ev(e): out({"type": "stream_event", "parent_tool_use_id": None, "event": e})
def mcp(rid, msg):
    out({"type": "control_request", "request_id": rid, "request": {"subtype": "mcp_message", "server_name": "graff", "message": msg}})
    return read()
init = read()
usage = {"input_tokens": 10, "cache_read_input_tokens": 0, "cache_creation_input_tokens": 0, "output_tokens": 1}
def ready(): out({"type": "control_response", "response": {"subtype": "success", "request_id": init["request_id"], "response": {"claude_code_version": "2.1.304", "models": []}}})
def answer(msg_id, parts):
    ev({"type": "message_start", "message": {"id": msg_id, "type": "message", "role": "assistant", "model": "claude-test", "content": [], "usage": usage}})
    ev({"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}})
    for p in parts: ev({"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": p}})
    ev({"type": "content_block_stop", "index": 0})
    ev({"type": "message_delta", "delta": {"stop_reason": "end_turn", "stop_sequence": None}, "usage": {"output_tokens": 3}})
    ev({"type": "message_stop"})
    out({"type": "result", "subtype": "success", "is_error": False, "result": "".join(parts)})
if "sdkMcpServers" not in init["request"]:
    # A tools-off side call (llm_query): answer once, then wait to be stopped.
    note("mode", "side"); ready(); read()
    answer("msg_side", ["SUB-", "ANSWER-42"])
    while True: read()
note("mode", "main")
# As claude does: connect the SDK server before answering initialize.
mcp("m1", {"method": "initialize", "params": {"protocolVersion": "2025-11-25"}, "jsonrpc": "2.0", "id": 0})
mcp("m2", {"method": "tools/list", "jsonrpc": "2.0", "id": 1})
ready()
user = read()
scenario = os.environ.get("FAKE_SCENARIO")
if scenario == "llm_query":
    name, args = "rlm", {"code": 'a = llm_query("what is six times seven")\nprint(a)'}
elif scenario == "relist_streaming":
    name, args = "load_tool_schemas", {"tools": ["subagent"]}
elif scenario == "complete_then_prompt":
    spawns = os.environ["FAKE_CLAUDE_LOG"] + ".spawns"
    n = int(open(spawns).read()) + 1 if os.path.exists(spawns) else 1
    open(spawns, "w").write(str(n))
    if n > 1:
        answer("msg_again", ["SECOND-DONE"])
        while True: read()
    name, args = "attempt_completion", {"result": "FIRST-DONE"}
elif scenario == "bare_tool_retry":
    name, args = "write_file", {"path": "once.txt", "content": "prefixed\n"}
    # First response calls bare `write_file` (without `mcp__graff__`), which
    # Claude Code rejects internally ("No such tool available") before
    # streaming the retry in the same step (#1811).
    ev({"type": "message_start", "message": {"id": "msg_bare", "type": "message", "role": "assistant", "model": "claude-test", "content": [], "usage": usage}})
    ev({"type": "content_block_start", "index": 0, "content_block": {"type": "tool_use", "id": "toolu_bare", "name": "write_file", "input": {}}})
    ev({"type": "content_block_delta", "index": 0, "delta": {"type": "input_json_delta", "partial_json": json.dumps({"path": "unprefixed.txt", "content": "must-not-run\n"})}})
    ev({"type": "content_block_stop", "index": 0})
    ev({"type": "message_delta", "delta": {"stop_reason": "tool_use", "stop_sequence": None}, "usage": {"output_tokens": 10}})
    ev({"type": "message_stop"})
else:
    name, args = "write_file", {"path": "out.txt", "content": "from claude agent\n"}
ev({"type": "message_start", "message": {"id": "msg_1", "type": "message", "role": "assistant", "model": "claude-test", "content": [], "usage": usage}})
ev({"type": "content_block_start", "index": 0, "content_block": {"type": "tool_use", "id": "toolu_1", "name": "mcp__graff__" + name, "input": {}}})
ev({"type": "content_block_delta", "index": 0, "delta": {"type": "input_json_delta", "partial_json": json.dumps(args)}})
ev({"type": "content_block_stop", "index": 0})
ev({"type": "message_delta", "delta": {"stop_reason": "tool_use", "stop_sequence": None}, "usage": {"output_tokens": 20}})
ev({"type": "message_stop"})
reply = mcp("m3", {"method": "tools/call", "params": {"name": name, "arguments": args, "_meta": {"claudecode/toolUseId": "toolu_1"}}, "jsonrpc": "2.0", "id": 2})
if scenario == "relist_streaming":
    changed = reply
    assert changed["request"]["message"]["method"] == "notifications/tools/list_changed", changed
    # The next response is already under way when graff asks for the re-list.
    ev({"type": "message_start", "message": {"id": "msg_2", "type": "message", "role": "assistant", "model": "claude-test", "content": [], "usage": usage}})
    ev({"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}})
    out({"type": "control_response", "response": {"subtype": "success", "request_id": changed["request_id"], "response": {}}})
    mcp("m4", {"method": "tools/list", "jsonrpc": "2.0", "id": 3})
    reply = read()
else:
    ev({"type": "message_start", "message": {"id": "msg_2", "type": "message", "role": "assistant", "model": "claude-test", "content": [], "usage": usage}})
    ev({"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}})
ev({"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "FAKE-DONE"}})
ev({"type": "content_block_stop", "index": 0})
ev({"type": "message_delta", "delta": {"stop_reason": "end_turn", "stop_sequence": None}, "usage": {"output_tokens": 3}})
ev({"type": "message_stop"})
out({"type": "result", "subtype": "success", "is_error": False, "result": "FAKE-DONE"})
while True: read()
'''


def main():
    binary = str(Path(sys.argv[1] if len(sys.argv) > 1 else 'zig-out/bin/graff').resolve())
    if os.name == 'nt':
        print('SKIP claude-agent fake child needs a POSIX shebang', flush=True)
        return
    temp = Path(tempfile.mkdtemp(prefix='graff-claude-agent-'))
    try:
        fake = temp / 'bin' / 'claude'
        fake.parent.mkdir()
        fake.write_text(FAKE)
        fake.chmod(0o755)
        log = temp / 'fake.log'
        work = temp / 'proj'
        work.mkdir()
        mcp_off = temp / 'mcp.json'
        mcp_off.write_text('{"mcpServers": {}}')
        env = {k: v for k, v in os.environ.items() if not k.endswith('_API_KEY') and not k.startswith('CLAUDE')}
        env.update(HOME=str(temp), USERPROFILE=str(temp), GRAFF_NO_TELEMETRY='1', GRAFF_FLEET='off', GRAFF_NO_SMOLIFY='1',
                   GRAFF_NO_CODEDB_GUARD='1', GRAFF_MCP_CONFIG=str(mcp_off), GRAFF_CLAUDE_AGENT='1',
                   GRAFF_CLAUDE_PATH=str(fake), FAKE_CLAUDE_LOG=str(log),
                   # An enclosing Claude Code session's identity must not reach the child.
                   CLAUDECODE='1', CLAUDE_CODE_ENTRYPOINT='cli', CLAUDE_CONFIG_DIR=str(temp / 'cc'))
        run = subprocess.run([binary, '--model', 'claude-agent/sonnet', '--yolo', '-p', 'write the file'], cwd=work, env=env,
                             capture_output=True, text=True, encoding='utf-8', errors='replace', timeout=120)
        assert run.returncode == 0, run.stderr[-2000:]
        assert 'FAKE-DONE' in run.stdout, (run.stdout[-500:], run.stderr[-1500:])
        assert (work / 'out.txt').read_text() == 'from claude agent\n'
        rows = [json.loads(l) for l in log.read_text().splitlines() if l.strip()]
        spawns = [r['obj'] for r in rows if r['kind'] == 'argv']
        assert len(spawns) == 1, f'expected one claude process, got {len(spawns)}'
        argv = spawns[0]
        assert argv[argv.index('--tools') + 1] == '' and argv[argv.index('--allowedTools') + 1] == 'mcp__graff__*', argv
        assert argv[argv.index('--model') + 1] == 'sonnet' and '--no-session-persistence' in argv, argv
        child_env = [r['obj'] for r in rows if r['kind'] == 'env'][0]
        assert 'CLAUDECODE' not in child_env and 'CLAUDE_CODE_ENTRYPOINT' not in child_env, child_env
        assert child_env.get('CLAUDE_CONFIG_DIR') == str(temp / 'cc'), child_env
        assert child_env.get('DISABLE_AUTO_COMPACT') == '1', child_env
        inputs = [r['obj'] for r in rows if r['kind'] == 'in']
        init = inputs[0]['request']
        assert init['subtype'] == 'initialize' and init['sdkMcpServers'] == ['graff'], init
        assert init['systemPrompt'] and 'appendSystemPrompt' not in init, init
        replies = {i['response']['request_id']: i['response'] for i in inputs if i.get('type') == 'control_response'}
        listed = replies['m2']['response']['mcp_response']['result']['tools']
        assert any(t['name'] == 'write_file' and 'inputSchema' in t for t in listed), [t['name'] for t in listed]
        user = [i for i in inputs if i.get('type') == 'user'][0]
        assert user['client_composed'] is True and user['message']['content'][0]['text'] == 'write the file', user
        call = replies['m3']['response']['mcp_response']
        assert call['id'] == 2 and not call['result'].get('isError'), call
        assert 'out.txt' in call['result']['content'][0]['text'], call
        print('PASS claude-agent: graff tools as the SDK server, a held call answered with graff\'s result, one process', flush=True)
        llm_query_case(binary, temp, env)
        relist_streaming_case(binary, temp, env)
        bare_tool_retry_case(binary, temp, env)
        acp_v2_held_completion_case(binary, temp, env)
    finally:
        shutil.rmtree(temp, ignore_errors=True)


def llm_query_case(binary, temp, base_env):
    """rlm's llm_query on Claude Agent: a throwaway tools-off process answers
    it, and the chat's own process is neither restarted nor shared."""
    log = temp / 'llm_query.log'
    work = temp / 'proj-llm-query'
    work.mkdir()
    env = dict(base_env, FAKE_CLAUDE_LOG=str(log), FAKE_SCENARIO='llm_query')
    run = subprocess.run([binary, '--model', 'claude-agent/sonnet', '--yolo', '-p', 'ask the sub-model'], cwd=work, env=env,
                         capture_output=True, text=True, encoding='utf-8', errors='replace', timeout=120)
    assert run.returncode == 0, run.stderr[-2000:]
    assert 'FAKE-DONE' in run.stdout, (run.stdout[-500:], run.stderr[-1500:])
    rows = [json.loads(l) for l in log.read_text().splitlines() if l.strip()]
    inputs = [r['obj'] for r in rows if r['kind'] == 'in']
    replies = {i['response']['request_id']: i['response'] for i in inputs if i.get('type') == 'control_response'}
    call = replies['m3']['response']['mcp_response']
    text = call['result']['content'][0]['text']
    assert not call['result'].get('isError') and 'SUB-ANSWER-42' in text, call
    modes = [r['obj'] for r in rows if r['kind'] == 'mode']
    assert sorted(modes) == ['main', 'side'], f'expected the chat process and one side process, got {modes}'
    side_argv = [r['obj'] for r in rows if r['kind'] == 'argv' and '--allowedTools' not in r['obj']]
    assert len(side_argv) == 1 and side_argv[0][side_argv[0].index('--model') + 1] == 'sonnet', side_argv
    side_init = [i['request'] for i in inputs if i.get('type') == 'control_request' and 'sdkMcpServers' not in i['request']]
    assert len(side_init) == 1 and side_init[0]['systemPrompt'], side_init
    users = [i for i in inputs if i.get('type') == 'user']
    assert any('what is six times seven' in json.dumps(u['message']['content']) for u in users), users
    print('PASS claude-agent: llm_query runs on its own tools-off process; the chat\'s process carries on', flush=True)


def relist_streaming_case(binary, temp, base_env):
    """A tool load re-lists graff's tools while the model's next response is
    already streaming: the response arrives whole, on the same process."""
    log = temp / 'relist.log'
    work = temp / 'proj-relist'
    work.mkdir()
    env = dict(base_env, FAKE_CLAUDE_LOG=str(log), FAKE_SCENARIO='relist_streaming')
    run = subprocess.run([binary, '--model', 'claude-agent/sonnet', '--yolo', '-p', 'load a tool'], cwd=work, env=env,
                         capture_output=True, text=True, encoding='utf-8', errors='replace', timeout=120)
    assert run.returncode == 0, run.stderr[-2000:]
    assert 'FAKE-DONE' in run.stdout and 'unparseable' not in run.stdout + run.stderr, (run.stdout[-500:], run.stderr[-1500:])
    rows = [json.loads(l) for l in log.read_text().splitlines() if l.strip()]
    assert len([r for r in rows if r['kind'] == 'argv']) == 1, 'expected one claude process'
    inputs = [r['obj'] for r in rows if r['kind'] == 'in']
    replies = {i['response']['request_id']: i['response'] for i in inputs if i.get('type') == 'control_response'}
    relisted = [t['name'] for t in replies['m4']['response']['mcp_response']['result']['tools']]
    assert 'subagent' in relisted, relisted
    print('PASS claude-agent: a response streaming during a tool re-list reaches the turn whole', flush=True)


def bare_tool_retry_case(binary, temp, base_env):
    """#1811: an unprefixed tool_use rejected by Claude Code itself must not be
    executed by graff; only the prefixed retry runs."""
    log = temp / 'bare.log'
    work = temp / 'proj-bare'
    work.mkdir()
    env = dict(base_env, FAKE_CLAUDE_LOG=str(log), FAKE_SCENARIO='bare_tool_retry')
    run = subprocess.run([binary, '--model', 'claude-agent/sonnet', '--yolo', '-p', 'write once'], cwd=work, env=env,
                         capture_output=True, text=True, encoding='utf-8', errors='replace', timeout=120)
    assert run.returncode == 0, run.stderr[-2000:]
    assert 'FAKE-DONE' in run.stdout, (run.stdout[-500:], run.stderr[-1500:])
    assert not (work / 'unprefixed.txt').exists(), 'unprefixed tool_use must not execute'
    assert (work / 'once.txt').read_text() == 'prefixed\n'
    print('PASS claude-agent: unprefixed tool_use rejected by Claude Code does not execute (#1811)', flush=True)



def acp_v2_held_completion_case(binary, temp, base_env):
    """ACP v2: a turn that ends on a held attempt_completion, then a prompt."""
    import queue, threading, time
    log = temp / 'held.log'
    work = temp / 'proj-held'
    work.mkdir()
    env = dict(base_env, FAKE_CLAUDE_LOG=str(log), FAKE_SCENARIO='complete_then_prompt', GRAFF_ACP_V2='1')
    proc = subprocess.Popen([binary, 'acp', '--model', 'claude-agent/sonnet', '--yolo'], cwd=work, env=env,
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    lines = queue.Queue()
    threading.Thread(target=lambda: [lines.put(l) for l in proc.stdout] and lines.put(None), daemon=True).start()
    seen = []

    def until(done, what):
        deadline = time.monotonic() + 60
        while time.monotonic() < deadline:
            line = lines.get(timeout=max(.01, deadline - time.monotonic()))
            assert line is not None, f'ACP exited during {what}'
            try:
                m = json.loads(line)
            except ValueError:
                continue
            seen.append(m)
            if done(m):
                return m
        raise AssertionError(f'{what} timed out')

    def call(i, method, params):
        proc.stdin.write(json.dumps({'jsonrpc': '2.0', 'id': i, 'method': method, 'params': params}) + '\n')
        proc.stdin.flush()
        return until(lambda m: m.get('id') == i and 'method' not in m, method)

    def update(m):
        return ((m.get('params') or {}).get('update') or {}) if m.get('method') == 'session/update' else {}
    try:
        assert call(1, 'initialize', {'protocolVersion': 2})['result']['protocolVersion'] == 2
        sid = call(2, 'session/new', {'cwd': str(work), 'mcpServers': []})['result']['sessionId']
        acks = []
        for i, text in ((3, 'first task'), (4, 'second task')):
            acks.append(call(i, 'session/prompt', {'sessionId': sid, 'prompt': [{'type': 'text', 'text': text}]})['result']['messageId'])
            idle = until(lambda m: update(m).get('state') == 'idle', text)
            assert update(idle).get('stopReason') == 'end_turn', idle
    finally:
        proc.stdin.close()
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
    rows = [json.loads(l) for l in log.read_text().splitlines() if l.strip()]
    assert len([r for r in rows if r['kind'] == 'argv']) == 2, 'expected one restart after the held completion'
    users = [r['obj'] for r in rows if r['kind'] == 'in' and r['obj'].get('type') == 'user']
    blocks = users[-1]['message']['content']
    assert blocks[-1] == {'type': 'text', 'text': 'second task'}, blocks
    assert all(b.get('type') != 'tool_result' for b in blocks), blocks
    updates = [update(m) for m in seen if m.get('method') == 'session/update']
    assert all((m.get('params') or {}).get('sessionId') == sid for m in seen if m.get('method') == 'session/update'), 'an update for another session'
    assert len(set(acks)) == 2, acks
    assert [u.get('messageId') for u in updates if u.get('sessionUpdate') == 'user_message'] == acks, updates
    states = [u.get('state') for u in updates if u.get('sessionUpdate') == 'state_update']
    assert states == ['running', 'idle', 'running', 'idle'], states
    chunks = [u for u in updates if u.get('sessionUpdate') == 'agent_message_chunk']
    later = [u['messageId'] for u in chunks if 'SECOND-DONE' in json.dumps(u)]
    assert later and not set(later) & {u['messageId'] for u in chunks if 'SECOND-DONE' not in json.dumps(u)}, chunks
    print('PASS claude-agent (ACP v2): a held completion restarts once; the next prompt is its own turn, ids intact', flush=True)

if __name__ == '__main__':
    main()
