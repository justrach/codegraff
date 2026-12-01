import copy
from pathlib import Path
import json
import tempfile
import unittest
from unittest.mock import patch

from roster_fx import _duplicate_reads, _worker_answers
from reader_adapters import fx_preflight


def item(*calls):
    return {'kind': 'assistant', 'execution': {'schema_version': 3, 'tool_steps': [{
        'tool_calls': [{'id': str(i), 'name': 'read_file', 'tool_arguments': {'path': p}}
                       for i, p in enumerate(calls)],
        'tool_results': [{'tool_call_id': str(i), 'status': 'success'} for i in range(len(calls))],
    }]}}


def record(ident, history):
    return {'kind': 'session_detail', 'id': ident, 'history': history}


class ReadEvidence(unittest.TestCase):
    def test_unproven_fx_capabilities_fail_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(fx_preflight('unused', Path(tmp), 'default', 'provider', 'lead', 'worker'),
                             (False, None))

    def test_preflight_requires_subscription_models_and_no_external_tools(self):
        state = {'auth': 'native subscription', 'model': 'lead'}
        with tempfile.TemporaryDirectory() as tmp:
            for servers, auth, expected in (([], 'native subscription', True), (['other'], 'native subscription', False), ([], 'key', False)):
                replies = [dict(state, auth=auth), {'servers': servers}, [{'id':'lead'}, {'id':'reader'}]]
                with patch('reader_adapters.subprocess.check_output', side_effect=[json.dumps(v) for v in replies]):
                    self.assertIs(fx_preflight('native', Path(tmp), 'fast', 'native', 'lead', 'reader')[0], expected)

    def test_child_reuse_and_zero(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            (work / 'a.txt').touch()
            (work / 'b.txt').touch()
            warm, follow = item('a.txt'), item('b.txt')
            root0, root1 = item(), item()
            roots = [record('root', [root0]), record('root', [root0, root1])]
            turns = [({'tool_calls': []}, {}), ({'tool_calls': []}, {})]
            children = [[{'id': 'child', 'record': record('child', [warm])}],
                        [{'id': 'child', 'record': record('child', [warm, follow])}]]
            self.assertEqual(_duplicate_reads(work, turns, roots, children), 0)
            children[1][0]['record']['history'][1] = item('a.txt', 'a.txt')
            self.assertEqual(_duplicate_reads(work, turns, roots, children), 2)
            children[1][0]['record']['history'][0] = item('b.txt')
            self.assertIsNone(_duplicate_reads(work, turns, roots, children))
            children[1] = [{'id': 'fresh', 'record': record('fresh', [item('a.txt')])}]
            self.assertEqual(_duplicate_reads(work, turns, roots, children), 1)

    def test_worker_reports_require_growth(self):
        warm, follow = item(), item()
        warm['assistant'], follow['assistant'] = 'first', 'second'
        a = {'id': 'worker', 'route_ok': True, 'record': record('worker', [warm])}
        b = {'id': 'worker', 'route_ok': True, 'record': record('worker', [warm, follow])}
        self.assertEqual(_worker_answers([[a], [b]]), ['first', 'second'])
        self.assertEqual(_worker_answers([[a], []]), ['first', None])
        b['record']['history'] = [follow]
        self.assertEqual(_worker_answers([[a], [b]]), ['first', None])

    def test_root_and_ambiguity(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / 'a.txt').touch()
            warm, follow = item('a.txt'), item('a.txt')
            roots = [record('root', [warm]), record('root', [warm, follow])]
            turns = [({'tool_calls': [{'name': 'read_file', 'status': 'success'}]}, {}) for _ in range(2)]
            self.assertEqual(_duplicate_reads(tmp, turns, roots, [[], []]), 1)
            broken = copy.deepcopy(roots)
            del broken[1]['history'][1]['execution']['tool_steps'][0]['tool_calls'][0]['tool_arguments']
            self.assertIsNone(_duplicate_reads(tmp, turns, broken, [[], []]))
            broken = copy.deepcopy(roots)
            broken[1]['history'][1]['execution']['tool_steps'][0]['tool_results'][0]['status'] = 'failed'
            self.assertIsNone(_duplicate_reads(tmp, turns, broken, [[], []]))
            broken = copy.deepcopy(roots)
            broken[1]['history'][1]['execution']['tool_steps'][0]['tool_calls'][0]['name'] = 'shell'
            self.assertIsNone(_duplicate_reads(tmp, turns, broken, [[], []]))
            self.assertIsNone(_duplicate_reads(tmp, turns, roots, [[], None]))
            self.assertIsNone(_duplicate_reads(tmp, [turns[0], ({'tool_calls': []}, {})], roots, [[], []]))


if __name__ == '__main__':
    unittest.main()
