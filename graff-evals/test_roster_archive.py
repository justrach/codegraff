import copy
import json
import unittest

from roster_archive import summarize


def row(**changes):
    value = dict(source='live', harness='graff', version='abc', tier='fast',
                 arm='roster', split='train', case='related', seed=1,
                 valid_route=True, correct=True, intact=True, error=None,
                 continuation='reuse', duplicate_reads=0, follow_s=8,
                 wall_s=10, calls=1, tokens=100)
    value.update(changes)
    return value


def experiment():
    result = []
    for split, seeds in [('train', (1, 2)), ('holdout', (3, 4))]:
        for case in ('related', 'unrelated'):
            for seed in seeds:
                for arm in ('solo', 'retained', 'roster'):
                    result.append(row(split=split, case=case, seed=seed, arm=arm,
                                      continuation=('reuse' if case == 'related' and arm == 'roster' else 'fresh'),
                                      duplicate_reads=0 if arm == 'roster' else 1,
                                      follow_s=8 if arm == 'roster' else 10))
    return result


class ArchiveTests(unittest.TestCase):
    def test_bins_replacement_and_ties_are_deterministic(self):
        rows = [row(seed=1, follow_s=10), row(seed=2, follow_s=5),
                row(seed=3, follow_s=5, tokens=None),
                row(seed=4, duplicate_reads=1), row(seed=5, duplicate_reads=20),
                row(seed=6, continuation='fresh')]
        result = summarize(rows)
        self.assertEqual(result, summarize(list(reversed(rows))))
        self.assertEqual(result['coverage'][0]['occupied'], 3)
        self.assertEqual(result['coverage'][0]['total'], 6)
        chosen = next(c for c in result['cells'] if c['continuation'] == 'reuse' and c['duplicate_reads_bin'] == '0')
        self.assertEqual(chosen['elite']['seed'], 2)
        self.assertEqual(chosen['attempts'], 3)
        json.dumps(result, allow_nan=False)

    def test_strata_and_holdout_never_mix(self):
        rows = [row(), row(split='holdout', follow_s=0), row(version='other'),
                row(tier='default'), row(source='scripted'), row(case='unrelated'),
                row(harness='fx', arm='native')]
        result = summarize(rows)
        self.assertEqual(len(result['cells']), 6)
        self.assertTrue(all(c['elite']['split'] == 'train' for c in result['cells']))
        self.assertTrue(all(c['occupied'] == 1 for c in result['coverage']))
        only_holdout = summarize([row(split='holdout')])
        self.assertEqual(only_holdout['coverage'][0]['occupied'], 0)

    def test_bad_and_missing_measurements_excluded(self):
        rows = [row(valid_route=False), row(correct=False), row(intact=False),
                row(error='failure'), row(continuation='unknown'),
                row(duplicate_reads=-1), row(duplicate_reads=None), row(follow_s=None)]
        result = summarize(rows)
        self.assertFalse(result['cells'])
        self.assertEqual(result['failures']['failed_attempt'], 4)
        self.assertEqual(result['failures']['missing_descriptor_or_latency'], 4)

    def test_full_live_experiment_can_promote(self):
        result = summarize(experiment())
        self.assertTrue(result['decisions'][0]['promote'])
        self.assertEqual(result['decisions'][0]['attempts'], 24)

    def test_gate_rejects_fake_partial_repeats_failures_and_wrong_route(self):
        data = experiment()
        variants = [data[:3], [dict(r, source='scripted') for r in data],
                    data + [copy.copy(data[0])],
                    [dict(r, valid_route=False) if i == 0 else r for i, r in enumerate(data)],
                    [dict(r, continuation='reuse') if r['case'] == 'unrelated' and r['arm'] == 'roster' else r for r in data],
                    [dict(r, seed=r['seed'] - 2) if r['split'] == 'holdout' else r for r in data],
                    [r for r in data if r['seed'] != 4],
                    [dict(r, follow_s=20) if r['arm'] == 'roster' else r for r in data]]
        for variant in variants:
            with self.subTest(size=len(variant)):
                self.assertFalse(any(d['promote'] for d in summarize(variant)['decisions']))

    def test_gate_requires_improvement_in_each_split(self):
        rows = [dict(r, duplicate_reads=1, follow_s=10) for r in experiment()]
        decision = summarize(rows)['decisions'][0]
        self.assertFalse(decision['promote'])
        self.assertIn('no_related_improvement:holdout', decision['reasons'])


if __name__ == '__main__':
    unittest.main()
