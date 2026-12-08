"""Offline checks for the live eval: arm policy, success checks, failure
reasons, scheduling and statistics, and a dry run of the MCP proxy against
recorded fixture trees (a fake driver). Nothing here drives the desktop."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest

import live
import live_analyze as la
import live_server
import live_tasks as lt

HERE = Path(__file__).resolve().parent

# Recorded from nanocua-eval-driver reading the fixture's toggle case.
LINES_BEFORE = '''app "Fixture" pid 7
[1] Window/StandardWindow "Preferences" focused
  [2] StaticText value="Changes are stored automatically when enabled."
  [3] CheckBox "Auto save" value="0"
  [4] Button/CloseButton
'''
LINES_AFTER = LINES_BEFORE.replace('value="0"', 'value="1"')
COMPACT_FULL = '''Window: "Preferences", App: Fixture.
0 standard window Preferences, Secondary Actions: Raise
\t1 text Changes are stored automatically when enabled.
\t2 checkbox Auto save, Value: 0
\t3 close button
4 menu bar
\t5 Apple
\t6 Fixture
'''
COMPACT_DIFF = '''The following is a diff from the previous accessibility tree for Window: "Preferences" with ~ and + representing changed and added elements, respectively. Removed elements are summarized by ID range.
~\t2 checkbox Auto save, Value: 1
'''

FAKE_DRIVER = r'''
import json, os, sys, time
log, state = os.environ['FAKE_LOG'], os.environ['FAKE_STATE']
trees = json.loads(os.environ['FAKE_TREES'])
seen = []
for line in sys.stdin:
    msg = json.loads(line)
    if 'id' not in msg:
        continue
    result = {}
    if msg.get('method') == 'tools/call':
        name, args = msg['params']['name'], msg['params'].get('arguments', {})
        if name == 'get_ui_tree':
            seen.append(args)
            fmt = args.get('format')
            done = json.load(open(state)).get('done')
            text = trees[fmt + ('_after' if done else '_before')]
            if fmt == 'compact' and len([a for a in seen if a.get('format') == 'compact']) > 1 and args.get('diff', True) and done:
                text = trees['compact_diff']
            result = {'content': [{'type': 'text', 'text': text}], 'isError': False}
        elif name == 'click' and args.get('ref') == 99:
            result = {'content': [{'type': 'text', 'text': 'No element [99]: refs come from the last get_ui_tree.'}], 'isError': True}
        else:
            json.dump({'done': True, 'done_at': time.time()}, open(state, 'w'))
            time.sleep(0.01)
            result = {'content': [{'type': 'text', 'text': 'Pressed [2].'}], 'isError': False}
        json.dump(seen, open(log, 'w'))
    print(json.dumps({'jsonrpc': '2.0', 'id': msg['id'], 'result': result}), flush=True)
'''


def dry_run(arm, calls):
    """Drives live_server.py with `calls` against the fake driver."""
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        driver = tmp / 'driver'
        driver.write_text('#!' + sys.executable + '\n' + FAKE_DRIVER)
        driver.chmod(0o755)
        state, metrics, log = tmp / 'state.json', tmp / 'metrics.json', tmp / 'log.json'
        state.write_text(json.dumps({'done': False}))
        env = dict(os.environ, FAKE_LOG=str(log), FAKE_STATE=str(state), FAKE_TREES=json.dumps({
            'lines_before': LINES_BEFORE, 'lines_after': LINES_AFTER,
            'compact_before': COMPACT_FULL, 'compact_after': COMPACT_FULL.replace('Value: 0', 'Value: 1'),
            'compact_diff': COMPACT_DIFF}))
        lines = [json.dumps({'jsonrpc': '2.0', 'id': 0, 'method': 'initialize'}),
                 json.dumps({'jsonrpc': '2.0', 'method': 'notifications/initialized'})]
        lines += [json.dumps({'jsonrpc': '2.0', 'id': i + 1, 'method': 'tools/call',
                              'params': {'name': n, 'arguments': a}}) for i, (n, a) in enumerate(calls)]
        done = subprocess.run([sys.executable, str(HERE / 'live_server.py'), '--driver', str(driver), '--pid', '7',
                               '--task', 'toggle', '--arm', arm, '--state', str(state), '--metrics', str(metrics)],
                              input='\n'.join(lines) + '\n', text=True, capture_output=True, env=env, timeout=30)
        replies = [json.loads(x) for x in done.stdout.splitlines()]
        return replies, json.loads(metrics.read_text()), json.loads(log.read_text())


class ArmPolicyTest(unittest.TestCase):
    def test_each_arm_gets_only_its_format(self):
        self.assertEqual(live_server.apply_arm('default', {}), {'format': 'lines'})
        self.assertEqual(live_server.apply_arm('default', {'format': 'compact', 'diff': False}), {'format': 'lines'})
        self.assertEqual(live_server.apply_arm('compact', None), {'format': 'compact'})
        self.assertEqual(live_server.apply_arm('compact', {'format': 'lines', 'diff': False}),
                         {'format': 'compact', 'diff': False})
        # Options the compact format refuses stay as the agent sent them: the server answers.
        self.assertEqual(live_server.apply_arm('compact', {'interactive_only': True})['interactive_only'], True)

    def test_error_categories_keep_no_text(self):
        self.assertEqual(live_server.error_kind('No element [12]: refs come from the last get_ui_tree.'), 'stale_ref')
        self.assertEqual(live_server.error_kind("Menus are off limits in this eval: use ..."), 'menu_refused')
        self.assertEqual(live_server.error_kind("Window controls are off limits in this eval"), 'menu_refused')
        self.assertEqual(live_server.error_kind('Unavailable in this eval: ...'), 'confined')
        self.assertEqual(live_server.error_kind('get_ui_tree failed for pid 3: root AX query'), 'ax_failure')
        self.assertEqual(live_server.error_kind('The compact format prunes on its own'), 'option_refused')
        self.assertEqual(live_server.error_kind('[3] refused the value'), 'other')


class DryRunTest(unittest.TestCase):
    """The proxy against recorded fixture trees: not a live result."""

    def test_compact_arm_reads_compact_and_sees_success_in_a_diff(self):
        replies, metrics, seen = dry_run('compact', [('get_ui_tree', {}), ('click', {'ref': 2}), ('get_ui_tree', {})])
        self.assertEqual([r['id'] for r in replies], [0, 1, 2, 3])
        self.assertEqual([a['format'] for a in seen], ['compact', 'compact'])
        reads = [c for c in metrics['calls'] if c['tool'] == 'get_ui_tree']
        self.assertEqual([c['diff'] for c in reads], [False, True])
        self.assertEqual(reads[1]['observation_bytes'], len(COMPACT_DIFF.encode()))
        self.assertTrue(metrics['success_observed'])
        self.assertNotIn('Auto save', json.dumps(metrics))  # sizes and kinds only, no text

    def test_lines_arm_never_gets_compact_or_diffs(self):
        _, metrics, seen = dry_run('default', [('get_ui_tree', {'format': 'compact'}), ('click', {'ref': 3}),
                                               ('get_ui_tree', {'format': 'compact', 'diff': True})])
        self.assertEqual(seen, [{'format': 'lines'}, {'format': 'lines'}])
        self.assertEqual([c.get('diff') for c in metrics['calls'] if c['tool'] == 'get_ui_tree'], [False, False])
        self.assertTrue(metrics['success_observed'])

    def test_a_window_on_another_space_is_flagged(self):
        off = ("app \"Fixture\" pid 7\n(no elements: the app shows no windows, or it doesn't support accessibility)\n\n"
               "That app's window isn't on the user's current Space, or is minimized, so macOS shows nanocua neither "
               "its picture nor its elements. Tell the user once; don't retry.\n")
        global LINES_BEFORE
        saved, LINES_BEFORE = LINES_BEFORE, off
        try:
            _, metrics, _ = dry_run('default', [('get_ui_tree', {})])
        finally:
            LINES_BEFORE = saved
        self.assertTrue(metrics['calls'][0]['off_space'])

    def test_reads_before_the_action_are_not_evidence(self):
        _, metrics, _ = dry_run('default', [('get_ui_tree', {}), ('click', {'ref': 99})])
        self.assertFalse(metrics['success_observed'])
        self.assertEqual(metrics['calls'][1]['error_kind'], 'stale_ref')


class SuccessTest(unittest.TestCase):
    def test_success_markers_match_each_format(self):
        self.assertTrue(lt.observes_success('toggle', 'default', LINES_AFTER))
        self.assertFalse(lt.observes_success('toggle', 'default', LINES_BEFORE))
        self.assertTrue(lt.observes_success('toggle', 'compact', COMPACT_DIFF))
        self.assertFalse(lt.observes_success('toggle', 'compact', COMPACT_FULL))
        self.assertTrue(lt.observes_success('calculator', 'compact', '~\t4 text Result: 42\n'))
        self.assertTrue(lt.observes_success('calculator', 'default', '[5] StaticText value="Result: 42"'))
        self.assertFalse(lt.observes_success('calculator', 'default', '[5] StaticText value="Result: 420"'))

    def test_checklist_needs_the_whole_sequence(self):
        def st(items, presses):
            return {'done': True, 'items': items, 'events': [{'kind': 'press', 'target': t, 'detail': d} for t, d in presses]}
        good = st(['eggs', 'bread'], [('Add', 'eggs'), ('Add', 'milk'), ('Add', 'bread'), ('Remove', 'milk')])
        self.assertTrue(lt.app_succeeded('checklist', good))
        self.assertFalse(lt.app_succeeded('checklist', st(['eggs', 'bread'], [('Add', 'eggs'), ('Add', 'bread')])))
        self.assertFalse(lt.app_succeeded('checklist', dict(good, done=False)))
        self.assertTrue(lt.wrong_press('checklist', st(['milk', 'bread'], [('Add', 'eggs'), ('Remove', 'eggs')])))

    def test_keypad_needs_the_chain_not_the_number(self):
        def st(keys, shown):
            return {'done': shown == '126', 'items': [shown], 'events': [{'kind': 'press', 'target': k} for k in keys]}
        self.assertTrue(lt.app_succeeded('keypad', st(list('25+17=×3='), '126')))
        self.assertTrue(lt.app_succeeded('keypad', st(list('9C25+17×3='), '126')))
        self.assertFalse(lt.app_succeeded('keypad', st(list('126'), '126')))

    def test_tracker_tasks_read_the_rows(self):
        rows = [dict(title=t, owner='Bo', due='2027-01-03', done=False)
                for t in ('Write release notes', 'Fix login timeout', 'Migrate billing tables', 'Audit icons')]

        def st(changes, presses):
            r = [dict(x) for x in rows]
            for i, k, v in changes:
                r[i][k] = v
            return {'done': False, 'tracker': r, 'events': [{'kind': 'press', 'target': t, 'detail': d} for t, d in presses]}
        good = st([(0, 'done', True), (1, 'done', True)], [('Done', 'Write release notes'), ('Done', 'Fix login timeout')])
        self.assertTrue(lt.app_succeeded('tracker_done', good))
        self.assertFalse(lt.wrong_press('tracker_done', good))
        extra = st([(0, 'done', True), (1, 'done', True), (3, 'done', True)],
                   [('Done', 'Write release notes'), ('Done', 'Fix login timeout'), ('Done', 'Audit icons')])
        self.assertFalse(lt.app_succeeded('tracker_done', extra))
        self.assertTrue(lt.wrong_press('tracker_done', extra))
        edited = st([(2, 'owner', 'Dana'), (2, 'due', '2027-03-15')],
                    [('Edit', 'Migrate billing tables'), ('Save', 'Migrate billing tables')])
        self.assertTrue(lt.app_succeeded('tracker_edit', edited))
        unsaved = st([(2, 'owner', 'Dana'), (2, 'due', '2027-03-15')], [('Edit', 'Migrate billing tables')])
        self.assertFalse(lt.app_succeeded('tracker_edit', unsaved))
        wrong = st([(3, 'owner', 'Dana')], [('Edit', 'Audit icons'), ('Save', 'Audit icons')])
        self.assertFalse(lt.app_succeeded('tracker_edit', wrong))
        self.assertTrue(lt.wrong_press('tracker_edit', wrong))

    def test_answers(self):
        self.assertTrue(lt.answer_correct('checklist', '1. eggs\n2. bread'))
        self.assertFalse(lt.answer_correct('checklist', 'bread, eggs'))
        self.assertTrue(lt.answer_correct('keypad', 'The display shows 126.'))
        self.assertFalse(lt.answer_correct('keypad', '1260'))
        self.assertTrue(lt.answer_correct('tracker_done', 'Status: 56 tasks, 2 done'))
        self.assertFalse(lt.answer_correct('tracker_done', '56 tasks, 12 done'))
        self.assertTrue(lt.answer_correct('tracker_edit', 'Owner Dana, due 2027-03-15.'))
        self.assertTrue(lt.answer_correct('toggle', 'Auto save is on.'))


class CompactDiffMetricTest(unittest.TestCase):
    def test_current_and_previous_renderer_prefixes(self):
        self.assertTrue(live_server.is_compact_diff('Diff for Window: "Preferences".\n~'))
        self.assertTrue(live_server.is_compact_diff('No change in Window: "Preferences".'))
        self.assertTrue(live_server.is_compact_diff(COMPACT_DIFF))
        self.assertFalse(live_server.is_compact_diff(COMPACT_FULL))


class ClassifyTest(unittest.TestCase):
    ok_state = {'done': True, 'events': [{'kind': 'press', 'target': 'Auto save'}]}
    ok_metrics = {'calls': [{'tool': 'get_ui_tree'}], 'success_observed': True}
    ok_result = {'exit_code': 0, 'reason': 'completed'}

    def classify(self, **kw):
        args = dict(result=self.ok_result, state=self.ok_state, metrics=self.ok_metrics, timed_out=False,
                    answer='It is on.')
        args.update(kw)
        return lt.classify('toggle', **args)

    def test_reasons(self):
        self.assertEqual(self.classify(), ('pass', None))
        self.assertEqual(self.classify(state=None), ('harness_error', 'fixture_not_started'))
        self.assertEqual(self.classify(result={'reason': 'transient_failure', 'exit_code': 75}),
                         ('harness_error', 'transient_failure'))
        self.assertEqual(self.classify(metrics={'calls': []}), ('harness_error', 'no_tool_call'))
        self.assertEqual(self.classify(result={'reason': 'budget_exhausted', 'exit_code': 3}), ('task_failure', 'cap_hit'))
        self.assertEqual(self.classify(timed_out=True), ('task_failure', 'cap_hit'))
        self.assertEqual(self.classify(metrics=dict(self.ok_metrics, success_observed=False)),
                         ('task_failure', 'unverified_or_wrong_answer'))
        wrong = {'done': False, 'events': [{'kind': 'press', 'target': 'Something else'}]}
        self.assertEqual(self.classify(state=wrong), ('task_failure', 'wrong_element'))
        stale = {'calls': [{'tool': 'click', 'error_kind': 'stale_ref'}]}
        self.assertEqual(self.classify(state={'done': False, 'events': []}, metrics=stale), ('task_failure', 'stale_id'))
        self.assertEqual(self.classify(state={'done': False, 'events': []}, answer="I can't find Auto save."),
                         ('task_failure', 'could_not_find'))
        self.assertEqual(self.classify(state={'done': False, 'events': []}, answer='Done.'), ('task_failure', 'gave_up'))
        off = {'calls': [{'tool': 'get_ui_tree', 'off_space': True}], 'success_observed': False}
        self.assertEqual(self.classify(state={'done': False, 'events': []}, metrics=off),
                         ('harness_error', 'window_off_space'))
        # Reached anyway (the user came back to the Space): judged as usual.
        self.assertEqual(self.classify(metrics=dict(off, success_observed=True)), ('pass', None))


class ScheduleTest(unittest.TestCase):
    def test_pairs_run_back_to_back_and_arm_order_alternates(self):
        plan = live.schedule(['a', 'b', 'c'], 4, seed=1)
        self.assertEqual(len(plan), 24)
        for i in range(0, len(plan), 2):
            (r1, t1, a1), (r2, t2, a2) = plan[i], plan[i + 1]
            self.assertEqual((r1, t1), (r2, t2))
            self.assertEqual({a1, a2}, {'default', 'compact'})
        firsts = [plan[i][2] for i in range(0, len(plan), 2)]
        self.assertEqual(firsts.count('default'), firsts.count('compact'))
        self.assertEqual(plan, live.schedule(['a', 'b', 'c'], 4, seed=1))


class WaitTest(unittest.TestCase):
    def test_waits_without_spending_and_gives_up_at_the_limit(self):
        t = [0.0]
        sleep = lambda s: t.__setitem__(0, t[0] + s)
        clock = lambda: t[0]
        answers = iter([False] * 3 + [False, True])
        self.assertEqual(live.wait_reachable(None, 1, 45, 1200, check=lambda: next(answers), sleep=sleep, clock=clock),
                         (True, 93.0))
        t[0] = 0.0
        ok, waited = live.wait_reachable(None, 1, 45, 1200, check=lambda: False, sleep=sleep, clock=clock)
        self.assertFalse(ok)
        self.assertGreaterEqual(waited, 1200)
        t[0] = 0.0
        self.assertEqual(live.wait_reachable(None, 1, 45, 1200, check=lambda: True, sleep=sleep, clock=clock), (True, 0.0))


class BudgetTest(unittest.TestCase):
    def test_stops_before_a_run_could_pass_the_limit(self):
        from types import SimpleNamespace
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / 'r.jsonl'
            args = SimpleNamespace(output=out, stop_at=1000)
            self.assertFalse(live.over_budget(args))
            out.write_text(json.dumps({'input_tokens': 300}) + '\n' + json.dumps({'input_tokens': 200}) + '\n')
            self.assertFalse(live.over_budget(args))  # 500 spent; the next could reach 800
            out.write_text(out.read_text() + json.dumps({'input_tokens': 300}) + '\n')
            self.assertTrue(live.over_budget(args))  # 800 spent; the next could reach 1100
            self.assertFalse(live.over_budget(SimpleNamespace(output=out, stop_at=0)))


class StatsTest(unittest.TestCase):
    def test_wilson(self):
        lo, hi = la.wilson(5, 5)
        self.assertAlmostEqual(lo, 0.5655, places=3)
        self.assertEqual(hi, 1.0)
        lo, hi = la.wilson(0, 10)
        self.assertEqual(lo, 0.0)
        self.assertAlmostEqual(hi, 0.2775, places=3)

    def test_exact_tests(self):
        self.assertAlmostEqual(la.binom_two_sided(0, 6), 0.03125)
        self.assertAlmostEqual(la.binom_two_sided(0, 5), 0.0625)
        self.assertEqual(la.binom_two_sided(3, 6), 1.0)
        self.assertEqual(la.mcnemar([(1, 1), (1, 0), (0, 1), (0, 1)])[:2], (1, 2))
        self.assertEqual(la.sign_test([(10, 5), (10, 20), (3, 3)])[:3], (1, 1, 1))

    def test_report_on_synthetic_rows(self):
        rows = []
        for rep in range(5):
            for arm in ('default', 'compact'):
                rows.append(dict(rep=rep, task='toggle', arm=arm, status='pass', passed=True, failure_reason=None,
                                 tool_calls=3, tree_reads=2, diff_reads=1 if arm == 'compact' else 0,
                                 observation_bytes=600, input_tokens=38000, output_tokens=150, wall_s=14.0,
                                 capture_ms=80, capture_ms_per_read=[30, 50]))
        rows.append(dict(rows[0], rep=5, status='harness_error', passed=False, failure_reason='transient_failure'))
        text = la.report(rows)
        self.assertIn('| toggle | lines (default) | 5/5 | 100% [57%–100%]', text)
        self.assertIn('5 complete pairs', text)
        self.assertIn('Not distinguishable from noise', text)
        self.assertIn('## Harness errors by reason (excluded)', text)
        self.assertIn('| transient_failure | 1 | 0 |', text)

    def test_runs_merge_without_crossing_and_retries_replace_harness_errors(self):
        with tempfile.TemporaryDirectory() as tmp:
            a, b = Path(tmp) / 'a.jsonl', Path(tmp) / 'b.jsonl'
            base = dict(rep=0, task='keypad', passed=True, status='pass', failure_reason=None, tool_calls=3,
                        tree_reads=2, diff_reads=0, observation_bytes=900, input_tokens=100, output_tokens=5,
                        wall_s=1.0, capture_ms=10, observation_bytes_per_read=[600, 300])
            lost = dict(base, arm='compact', status='harness_error', passed=False, failure_reason='window_off_space')
            a.write_text('\n'.join(json.dumps(r) for r in (dict(base, arm='default'), lost, dict(base, arm='compact'))))
            b.write_text('\n'.join(json.dumps(dict(base, arm=x)) for x in ('default', 'compact')))
            rows = la.load(a, 'r1') + la.load(b, 'r2')
            self.assertEqual(len(rows), 4)
            self.assertEqual(len(la.paired(rows)), 2)
            text = la.report(rows, groups={'multi': {'keypad'}})
            self.assertIn('### Paired: multi (keypad)', text)
            self.assertIn('| keypad | compact | 600 (600–600) | 300 (300–300) |', text)


if __name__ == '__main__':
    unittest.main()
