#!/usr/bin/env python3
"""Offline handoff integration on JSON and ACP: python3 scripts/test-worker-handoff.py --graff PATH."""
import argparse
import importlib.util
import json
import sys
from pathlib import Path
import re
import subprocess
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('events_fixture', ROOT / 'scripts/test-worker-events.py')
events = importlib.util.module_from_spec(spec)
spec.loader.exec_module(events)

TIMEOUT = 20


class Handoff(events.Model):
    def __init__(self, scenario):
        super().__init__()
        self.scenario = scenario
        self.held_started = threading.Event()
        self.ids = []
        self.consumer = None
        self.joined = None

    def reply(self, name, step, body):
        if name == 'BETA':
            assert step == 1
            self.held_started.set()
            assert self.release.wait(TIMEOUT), 'held producer was never released'
            return {'text': '{"ticket":"OTHER_TICKET","report":"OTHER_REPORT"}'}
        if name == 'ALPHA':
            assert step == 1 and self.held_started.wait(TIMEOUT), 'other producer never started'
            if self.scenario == 'timeout':
                assert self.release.wait(TIMEOUT), 'lead did not return from a timed wait'
                return {'text': '{"ticket":"R7"}'}
            return {'text': {'success': '{"ticket":"R7","private_note":"OMIT_SENTINEL"}',
                             'malformed': 'not JSON', 'missing': '{"other":"R7"}',
                             'denied': '{"ticket":"R7"}'}[self.scenario]}
        if name == 'GAMMA':
            assert step == 1 and not self.release.is_set(), 'consumer started after held producer was released'
            users = [m for m in body['messages'] if m.get('role') == 'user']
            # The first request may include parent context, but the actual task is
            # the last user message; producer data must not become instructions.
            data = json.dumps(users[-1].get('content', ''))
            content = users[-1].get('content', '')
            encoded = content if isinstance(content, str) else json.dumps(content)
            decoder = json.JSONDecoder()
            objects = []
            for index, char in enumerate(encoded):
                if char == '{':
                    try:
                        value, _ = decoder.raw_decode(encoded[index:])
                        objects.append(value)
                    except ValueError:
                        pass
            assert {'ticket': 'R7'} in objects, data
            assert 'OMIT_SENTINEL' not in data and 'OTHER_' not in data, data
            assert not any(x in json.dumps(body['messages']) for x in ('OMIT_SENTINEL', 'OTHER_REPORT', 'OTHER_TICKET'))
            self.consumer = body
            self.release.set()
            return {'text': 'CONSUMER_REPORT'}
        assert name == 'ROOT', name
        if step == 1:
            return events.call('subagent', tasks=[
                {'description': 'Alpha', 'prompt': 'WORKER_EVENT:ALPHA Return the requested JSON.'},
                {'description': 'Beta', 'prompt': 'WORKER_EVENT:BETA Return the requested JSON.'}],
                isolation='shared_cwd', run_in_background=True)
        if step == 2:
            text = str(events.last_output(body))
            pairs = re.findall(r'agent (\d+) started: (Alpha|Beta)', text)
            ids = {label: int(ident) for ident, label in pairs}
            assert set(ids) == {'Alpha', 'Beta'} and ids['Alpha'] != ids['Beta'], text
            self.ids = [ids['Alpha'], ids['Beta']]
            return events.call('subagent', after_first={'ids': self.ids, 'field': 'ticket', 'wait_ms': 5 if self.scenario == 'timeout' else 5000},
                               description='Consumer', prompt='WORKER_EVENT:GAMMA Use the data.',
                               run_in_background=True, isolation='shared_cwd')
        if step == 3:
            output = str(events.last_output(body))
            if self.scenario != 'success':
                assert output.startswith('[error] '), output
                if self.scenario == 'denied':
                    assert "denied tool.use resource 'agent_output'" in output, output
                assert self.counts.get('GAMMA', 0) == 0, self.counts
                self.release.set()
                if self.scenario == 'timeout':
                    return events.call('agent_output', ids=self.ids, wait_ms=18000)
                self.finished = True
                return {'text': 'HANDOFF_REJECTED'}
            match = re.search(r'agent (\d+) started', output)
            assert match, output
            self.ids.append(int(match[1]))
            return events.call('agent_output', ids=self.ids, wait_ms=18000)
        if self.scenario != 'success':
            # A held producer may complete after the rejection and wake the lead.
            if self.scenario == 'timeout' and not self.finished:
                reports = str(events.last_output(body))
                assert 'R7' in reports and 'OTHER_REPORT' in reports, reports
                self.finished = True
            assert self.consumer is None and self.finished
            return {'text': 'HANDOFF_REJECTED'}
        if step == 4:
            assert self.consumer is not None, 'consumer never reached model'
            self.joined = str(events.last_output(body))
            for report in ('R7', 'OMIT_SENTINEL', 'OTHER_REPORT', 'CONSUMER_REPORT'):
                assert report in self.joined, self.joined
            return events.call('agent_output', ids=self.ids, wait_ms=18000)
        assert step == 5 and str(events.last_output(body)) == self.joined, events.last_output(body)
        self.finished = True
        return {'text': 'HANDOFF_OK'}


def batch_receipts(text):
    pairs = re.findall(r'\bagent (\d+) started: ([^\]\n]+)', text)
    assert len(pairs) == 3, text
    ids = {label.strip(): int(ident) for ident, label in pairs}
    assert set(ids) == {'Alpha', 'Beta', 'Consumer'}, text
    assert all(ident > 0 for ident in ids.values()) and len(set(ids.values())) == 3, text
    return [ids[label] for label in ('Alpha', 'Beta', 'Consumer')]


class BatchHandoff(Handoff):
    """One native call launches two producers and their first-ready consumer."""
    def __init__(self, scenario):
        super().__init__(scenario)
        self.batch_args = {
            'tasks': [
                {'description': 'Alpha', 'prompt': 'WORKER_EVENT:ALPHA Inspect alpha.txt.'},
                {'description': 'Beta', 'prompt': 'WORKER_EVENT:BETA Inspect beta.txt.'}],
            'then_first': {'field': 'ticket' if scenario == 'success' else 'ticket with spaces',
                           'description': 'Consumer', 'prompt': 'WORKER_EVENT:GAMMA Use the data.'},
            'isolation': 'shared_cwd',
        }
        self.receipt = None
        self.alpha_replied = threading.Event()

    def reply(self, name, step, body):
        if name != 'ROOT':
            assert self.scenario == 'success', ('invalid shortcut started a worker', name)
            if name in ('ALPHA', 'BETA'):
                # Neither brief mentions JSON or the field. Check the actual
                # request messages, not the parent's tool arguments or catalog.
                instructions = [str(m.get('content', '')) for m in body['messages']
                                if m.get('role') in ('system', 'developer', 'user')]
                assert any(re.search(r'\bjson\b', text, re.I) and re.search(r'\bticket\b', text)
                           for text in instructions), (name, 'missing JSON guidance for ticket')
            if name == 'GAMMA':
                assert self.alpha_replied.is_set(), 'consumer started before the source replied'
                decoder = json.JSONDecoder()
                objects = []
                for message in body['messages']:
                    if message.get('role') != 'user':
                        continue
                    content = message.get('content', '')
                    encoded = content if isinstance(content, str) else json.dumps(content)
                    for index, char in enumerate(encoded):
                        if char == '{':
                            try:
                                value, _ = decoder.raw_decode(encoded[index:])
                                objects.append(value)
                            except ValueError:
                                pass
                assert objects == [{'ticket': 'R7'}], objects
            result = super().reply(name, step, body)
            if name == 'ALPHA':
                self.alpha_replied.set()
            return result
        if step == 1:
            return events.call('subagent', **self.batch_args)
        if step == 2:
            self.receipt = str(events.last_output(body))
            if self.scenario != 'success':
                assert self.receipt.startswith('[error] '), self.receipt
                assert not re.search(r'\bagent \d+ started', self.receipt), self.receipt
                self.finished = True
                self.release.set()
                return {'text': 'BATCH_HANDOFF_REJECTED'}
            assert not self.receipt.startswith('[error] '), self.receipt
            self.ids = batch_receipts(self.receipt)
            return events.call('agent_output', ids=self.ids, wait_ms=18000)
        if step == 3:
            assert self.consumer is not None, 'consumer never reached model'
            self.joined = str(events.last_output(body))
            for report in ('{"ticket":"R7","private_note":"OMIT_SENTINEL"}',
                           '{"ticket":"OTHER_TICKET","report":"OTHER_REPORT"}', 'CONSUMER_REPORT'):
                assert report in self.joined, self.joined
            return events.call('agent_output', ids=self.ids, wait_ms=18000)
        assert step == 4 and str(events.last_output(body)) == self.joined, events.last_output(body)
        self.finished = True
        return {'text': 'BATCH_HANDOFF_OK'}


def shortcut_json_turn(binary, root, home, port, prompt, model):
    env = events.isolated_env(home, port)
    env['NO_COLOR'] = '1'
    done = subprocess.run([str(binary), '--json', '--yolo', '--old', '--no-lean', '--model', 'vercel'],
                          cwd=root, env=env, input=json.dumps({'type': 'user', 'text': prompt}) + '\n',
                          text=True, capture_output=True, timeout=120)
    assert done.returncode == 0, (done.returncode, done.stdout[-2000:], done.stderr[-2000:])
    model.check()
    frames = [json.loads(line) for line in done.stdout.splitlines() if line.strip()]
    calls = [row for row in frames if row.get('type') == 'tool_call' and row.get('name') == 'subagent']
    assert len(calls) == 1 and calls[0].get('input') == model.batch_args, calls
    results = [row for row in frames if row.get('type') == 'tool_result' and row.get('id') == calls[0]['id']]
    assert len(results) == 1, results
    if model.scenario == 'success':
        assert not results[0].get('is_error') and batch_receipts(results[0]['text']) == model.ids, results
    else:
        assert results[0].get('is_error') and not re.search(r'\bagent \d+ started', results[0]['text']), results
        assert not any(row.get('type') == 'agent_route' for row in frames), frames


def shortcut_acp_turn(binary, root, home, port, prompt, model):
    client = events.IsolatedAcp(binary, root, home, port)
    try:
        assert 'result' in client.request('initialize', {'protocolVersion': 1})
        sid = client.request('session/new', {'cwd': str(root), 'mcpServers': []})['result']['sessionId']
        response = client.request('session/prompt', {'sessionId': sid,
            'prompt': [{'type': 'text', 'text': prompt}]}, timeout=120)
        assert response.get('result', {}).get('stopReason') == 'end_turn', response
        model.check()
        updates = [frame['params']['update'] for frame in client.events
                   if frame.get('method') == 'session/update' and frame.get('params', {}).get('sessionId') == sid
                   and isinstance(frame['params'].get('update'), dict)]
        calls = [row for row in updates if row.get('sessionUpdate') == 'tool_call'
                 and row.get('_meta', {}).get('graff/toolName') == 'subagent']
        assert len(calls) == 1 and calls[0].get('rawInput') == model.batch_args, calls
        call_id = calls[0]['toolCallId']
        results = [row for row in updates if row.get('sessionUpdate') == 'tool_call_update'
                   and row.get('toolCallId') == call_id and row.get('status') in ('completed', 'failed')]
        assert len(results) == 1, results
        content = results[0].get('content', [])
        text = ''.join(part.get('content', {}).get('text', '') for part in content
                       if part.get('type') == 'content')
        children = [(row, row.get('_meta', {}).get('graff/subagent')) for row in updates
                    if isinstance(row.get('_meta', {}).get('graff/subagent'), dict)]
        if model.scenario == 'success':
            assert results[0]['status'] == 'completed' and batch_receipts(text) == model.ids, results
            joins = [row for row in updates if row.get('sessionUpdate') == 'tool_call'
                     and row.get('_meta', {}).get('graff/toolName') == 'agent_output'
                     and row.get('rawInput') == {'ids': model.ids, 'wait_ms': 18000}]
            assert len(joins) == 2, joins
            child_ids = set()
            for label in ('Alpha', 'Beta', 'Consumer'):
                progress = [(row, meta) for row, meta in children if meta.get('name') == label]
                assert progress and all(row.get('sessionUpdate') == 'tool_call_update'
                                        and row.get('toolCallId') == call_id for row, _ in progress), progress
                assert {'running', 'completed'} <= {meta.get('state') for _, meta in progress}, progress
                ids = {meta.get('sessionId') for _, meta in progress}
                assert len(ids) == 1 and None not in ids, progress
                child_ids.update(ids)
            assert len(child_ids) == 3, children
        else:
            assert results[0]['status'] == 'failed' and not re.search(r'\bagent \d+ started', text), results
            assert not children, children
    finally:
        client.close()


def shortcut_v2_turn(binary, root, home, port, prompt, model):
    # Same checked provider transcript as the JSON/v1 arms. Assert the actual
    # child-to-child message on both sessions, not just the parent tool result.
    from acp_v2_fixture import Acp, result, session_update, updates
    with Acp(binary, root, root, port) as client:
        client.initialize(2)
        parent = result(client.setup())['sessionId']
        result(client.response(client.prompt(parent, prompt)))
        client.until(lambda row: (session_update(row, parent, 'state_update') or {}).get('stopReason') == 'end_turn', timeout=60)
        model.check()
        children = {u['title']: u['sessionId'] for u in updates(client.seen, parent, 'subagent_update') if 'title' in u}
        if model.scenario != 'success':
            assert not children, children
            return
        assert set(children) == {'Alpha', 'Beta', 'Consumer'} and len(set(children.values())) == 3, children
        source, target = children['Alpha'], children['Consumer']
        views = {}
        for owner in (source, target):
            messages = [u for u in updates(client.seen, owner, 'session_message') if
                        u.get('senderSessionId') == source and u.get('recipientSessionId') == target]
            assert len(messages) == 1, (owner, messages)
            view = views[owner] = messages[0]
            assert view['content'] == [{'type': 'text', 'text': '{"ticket":"R7"}'}], view
        assert views[source]['recipientMessageId'] == views[target]['messageId']
        assert views[target]['senderMessageId'] == views[source]['messageId']
        assert not any(u.get('recipientSessionId') == target for u in updates(client.seen, children['Beta'], 'session_message'))


def check(binary, surface, scenario, shortcut=False):
    with tempfile.TemporaryDirectory(prefix='graff-handoff-') as tmp:
        root = Path(tmp).resolve()
        home = root / 'home'
        home.mkdir()
        (home / '.harness').mkdir()
        (home / '.harness/settings.json').write_text('{"ai_title":false,"skills":{"codedbpro":false}}')
        (home / 'empty-mcp.json').write_text('{"mcpServers":{}}')
        for name in ('alpha.txt', 'beta.txt', 'gamma.txt'):
            (root / name).write_text('Synthetic fixture.\n')
        (root / '.harness').mkdir()
        policies = ([{'action': 'tool.use', 'resource': 'agent_output', 'effect': 'deny'}]
                    if scenario == 'denied' else [])
        (root / '.harness/settings.json').write_text(json.dumps({'ai_title': False, 'policies': policies}))
        model = BatchHandoff(scenario) if shortcut else Handoff(scenario)
        port = model.start(0)
        try:
            prompt = 'WORKER_EVENT:ROOT Execute the handoff fixture.'
            if shortcut:
                runner = {'acp': shortcut_acp_turn, 'acp-v2': shortcut_v2_turn, 'json': shortcut_json_turn}[surface]
                runner(binary, root, home, port, prompt, model)
            else:
                runner = events.acp_turn if surface == 'acp' else events.json_turn
                runner(binary, root, home, port, prompt)
            model.check()
            if shortcut:
                workers = {name: model.counts.get(name, 0) for name in ('ALPHA', 'BETA', 'GAMMA')}
                expected = 1 if scenario == 'success' else 0
                assert all(count == expected for count in workers.values()), workers
            elif scenario != 'success':
                assert model.counts.get('GAMMA', 0) == 0, model.counts
        finally:
            model.release.set()
            model.stop()
    print('PASS', surface, 'shortcut' if shortcut else 'legacy', scenario)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--graff', required=True)
    parser.add_argument('--surface', choices=('json', 'acp', 'acp-v2'), action='append', help='default: JSON, ACP v1, and the ACP v2 shortcut')
    parser.add_argument('--case', choices=('legacy', 'shortcut'), action='append', help='default: both cases')
    args = parser.parse_args()
    binary = Path(args.graff).resolve()
    if not binary.is_file():
        parser.error('Graff binary not found: ' + str(binary))
    for surface in args.surface or ('json', 'acp', 'acp-v2'):
        if surface == 'acp-v2' and sys.platform == 'win32':
            print('SKIP acp-v2 handoff: Windows select cannot watch subprocess pipes')
            continue
        if surface != 'acp-v2' and (not args.case or 'legacy' in args.case):
            for scenario in ('success', 'malformed', 'missing', 'denied', 'timeout'):
                check(binary, surface, scenario)
        if not args.case or 'shortcut' in args.case:
            for scenario in ('success', 'invalid_field'):
                check(binary, surface, scenario, shortcut=True)


if __name__ == '__main__':
    main()
