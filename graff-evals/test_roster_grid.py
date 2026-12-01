import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from roster_graff import _duplicate_reads
from roster_grid import demo, fixture, prompts, score_answers, unchanged


class WorkerGridTests(unittest.TestCase):
    def test_cli_offline_replay_and_live_flags(self):
        script = Path(__file__).with_name('roster_grid.py')
        def run(*args):
            return subprocess.run([sys.executable, '-B', str(script), *args],
                                  text=True, capture_output=True)
        offline = run('--format', 'json')
        self.assertEqual(offline.returncode, 0, offline.stderr)
        self.assertEqual(json.loads(offline.stdout)['mode'], 'scripted')
        missing = run('--live')
        self.assertNotEqual(missing.returncode, 0)
        self.assertIn('--live requires', missing.stderr)
        with tempfile.TemporaryDirectory() as tmp:
            attempts = Path(tmp) / 'attempts.jsonl'
            attempts.write_text('')
            replay = run('--replay', str(attempts), '--format', 'json')
            self.assertEqual(replay.returncode, 0, replay.stderr)
            self.assertEqual(json.loads(replay.stdout)['attempts'], 0)

    def test_generated_cases_are_distinct_and_followups_are_not_primed(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            names, blobs, _, keys = fixture(work, 'train', 11)
            related = prompts('graff', 'roster', names, keys, 'related')[1]
            self.assertEqual(related, prompts('graff', 'retained', names, keys, 'related')[1])
            self.assertNotIn('reader', related)
            self.assertNotEqual(related, prompts('graff', 'roster', names, keys, 'unrelated')[1])
            work.joinpath(names[0]).write_text('changed')
            self.assertFalse(unchanged(work, blobs))
            self.assertNotEqual(keys, fixture(work, 'holdout', 71)[-1])

    def test_correct_parent_cannot_cover_a_wrong_worker(self):
        truth = ['edition:0123456789ab', 'fedcba987654']
        row = dict(arm='roster', continuation='reuse', answers=truth, warm_worker_answer='0123456789ab',
                   follow_worker_answer='fedcba987654 or 000000000000')
        score_answers(row, truth)
        self.assertTrue(row['root_correct'] and row['warm_worker_correct'])
        self.assertFalse(row['follow_worker_correct'] or row['correct'])
        self.assertNotIn('warm_worker_answer', row)

    def test_checkpoint_and_stream_deduplicate_native_reads_or_stay_unknown(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            (work / 'parser.txt').touch()
            calls = [{'type': 'tool_call', 'name': 'read_file', 'id': 'r', 'input': {'path': 'parser.txt'}}]
            traces = [{'ev': 'tool', 'name': 'read_file', 'is_error': False}] * 2
            self.assertEqual(_duplicate_reads(work, [], calls, traces, {'w': 'parser.txt'}, {'w': 'parser.txt'}), 1)
            self.assertIsNone(_duplicate_reads(work, [], calls, traces))
            self.assertIsNone(_duplicate_reads(work, [], calls, traces + [{'ev':'tool', 'name':'shell'}], {}, {}))

    def test_scripted_elites_never_promote_and_match_across_runs(self):
        def result():
            r = demo()
            self.assertFalse(r['decisions'])
            self.assertEqual(r['attempts'], 16)
            self.assertEqual([x['occupied'] for x in r['coverage']], [5, 6])
            return [(c['case'], c['continuation'], c['duplicate_reads_bin'], c['elite']['genome']) for c in r['cells']]
        self.assertEqual(result(), result())


if __name__ == '__main__':
    unittest.main()
