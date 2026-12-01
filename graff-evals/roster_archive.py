"""Deterministic, local MAP-Elites summary for roster experiments.

Rows are individual attempts, not aggregates. Cells are keyed by source,
harness, version, tier, case, continuation and duplicate-read bin; only train
rows compete. Coverage includes all observed strata, even those without elites.
The separate, deliberately conservative gate compares *all* live Graff attempts
for each version/tier; repeated arm/seed attempts invalidate that comparison.
No unseen trials are generated or persisted by this module.
"""
import json
import math
from collections import defaultdict

ARMS = ('solo', 'retained', 'roster')
CASES = ('related', 'unrelated')
SPLITS = ('train', 'holdout')
CONTINUATIONS = ('solo', 'reuse', 'fresh')
STRATUM = ('source', 'harness', 'version', 'tier', 'case')


def _number(value):
    return (isinstance(value, (int, float)) and not isinstance(value, bool)
            and math.isfinite(value) and value >= 0)


def _valid(row):
    return (row.get('valid_route') is True and row.get('correct') is True
            and row.get('intact') is True and row.get('error') is None)


def _descriptor(row):
    reads = row.get('duplicate_reads')
    if (row.get('continuation') not in CONTINUATIONS or isinstance(reads, bool)
            or not isinstance(reads, int) or reads < 0):
        return None
    return (row['continuation'], '0' if reads == 0 else '1+')


def _cost(value):
    # Missing optional costs sort after measured costs, never as free work.
    return (0, value) if _number(value) else (1, 0)


def _rank(row):
    # In the local demo, one fixture read or dispatch is one work unit. Don't
    # let filesystem jitter select the parents for a seeded scripted search.
    if row.get('source') == 'scripted' and type(row.get('genome')) is int:
        return (0, _cost(row.get('work_units')), row['genome'])
    return (1, _cost(row.get('follow_s')), _cost(row.get('wall_s')),
            _cost(row.get('calls')), _cost(row.get('tokens')),
            json.dumps(row, sort_keys=True, separators=(',', ':'), allow_nan=False))


def _identity(row):
    return (row.get('source') in ('live', 'scripted')
            and row.get('harness') in ('graff', 'fx')
            and isinstance(row.get('version'), str) and bool(row['version'].strip())
            and row.get('tier') in ('ultrafast', 'fast', 'default')
            and row.get('case') in CASES and row.get('split') in SPLITS
            and row.get('arm') in (ARMS if row.get('harness') == 'graff' else ('native',))
            and isinstance(row.get('seed'), int) and not isinstance(row.get('seed'), bool))


def _gate(rows):
    """Return a fail-closed decision and machine-readable reasons.

    All arms must have identical seed sets, >=2 per case/split, with holdout
    seeds disjoint from training seeds. Every attempt must succeed and have
    descriptors and follow latency. Related roster must reuse on every attempt;
    unrelated roster must never reuse. Per pair roster latency is capped at
    125% of retained, and related mean rereads must fall or mean latency must
    be at most 80% of retained. Solo is a validity/control arm, not a speed bar.
    """
    reasons = []
    groups = defaultdict(list)
    for row in rows:
        if not _identity(row):
            reasons.append('invalid_identity')
            continue
        groups[(row['split'], row['case'], row['arm'], row['seed'])].append(row)
    if any(len(group) != 1 for group in groups.values()):
        reasons.append('repeated_attempt')
    seeds = {}
    for split in SPLITS:
        for case in CASES:
            sets = [{key[3] for key in groups if key[:3] == (split, case, arm)}
                    for arm in ARMS]
            if len(sets[0]) < 2 or any(s != sets[0] for s in sets[1:]):
                reasons.append('insufficient_or_unmatched:' + split + ':' + case)
            seeds[(split, case)] = sets[0]
    train = set().union(*(seeds[('train', c)] for c in CASES))
    holdout = set().union(*(seeds[('holdout', c)] for c in CASES))
    if train & holdout:
        reasons.append('holdout_seed_overlap')
    for group in groups.values():
        for row in group:
            if not _valid(row) or _descriptor(row) is None or not _number(row.get('follow_s')):
                reasons.append('failed_or_missing_measurement')
            if row['arm'] == 'roster':
                if row['case'] == 'related' and row.get('continuation') != 'reuse':
                    reasons.append('related_not_reused')
                if row['case'] == 'unrelated' and row.get('continuation') not in ('solo', 'fresh'):
                    reasons.append('unrelated_reused_or_unknown')
    for split in SPLITS:
        for case in CASES:
            pairs = []
            for seed in sorted(seeds[(split, case)]):
                a = groups.get((split, case, 'retained', seed), [])
                b = groups.get((split, case, 'roster', seed), [])
                if len(a) != 1 or len(b) != 1:
                    continue
                a, b = a[0], b[0]
                if not (_valid(a) and _valid(b) and _descriptor(a) and _descriptor(b)
                        and _number(a.get('follow_s')) and _number(b.get('follow_s'))):
                    continue
                pairs.append((a, b))
                if b['follow_s'] > 1.25 * a['follow_s']:
                    reasons.append('latency_bound:' + split + ':' + case)
            if case == 'related' and len(pairs) >= 2:
                old_reads = sum(a['duplicate_reads'] for a, b in pairs)
                new_reads = sum(b['duplicate_reads'] for a, b in pairs)
                old_time = sum(a['follow_s'] for a, b in pairs)
                new_time = sum(b['follow_s'] for a, b in pairs)
                if not (new_reads < old_reads or (old_time > 0 and new_time <= .8 * old_time)):
                    reasons.append('no_related_improvement:' + split)
    return {'promote': not reasons, 'reasons': sorted(set(reasons)),
            'attempts': len(rows)}


def summarize(rows):
    """Summarize attempt dictionaries; returns JSON-serializable archive data.

    ``cells`` contain a winning train row and the number of eligible attempts;
    ``coverage`` counts occupied out of six per source/harness/version/tier/case.
    ``failures`` counts rejected attempts by reason. ``decisions`` are separate
    live-Graff version/tier shipping decisions, never derived from cell winners.
    Inputs must be JSON-compatible dictionaries; malformed identity is rejected.
    """
    winners = {}
    counts = defaultdict(int)
    strata = set()
    failures = defaultdict(int)
    gates = defaultdict(list)
    for row in rows:
        if (row.get('source') == 'live' and row.get('harness') == 'graff'
                and isinstance(row.get('version'), str) and row.get('version', '').strip()
                and row.get('tier') in ('ultrafast', 'fast', 'default')):
            gates[(row['version'], row['tier'])].append(row)
        if not _identity(row):
            failures['invalid_identity'] += 1
            continue
        stratum = tuple(row[k] for k in STRATUM)
        strata.add(stratum)
        if not _valid(row):
            failures['failed_attempt'] += 1
            continue
        descriptor = _descriptor(row)
        if descriptor is None or not _number(row.get('follow_s')):
            failures['missing_descriptor_or_latency'] += 1
            continue
        if row['split'] == 'holdout':
            continue
        key = stratum + descriptor
        counts[key] += 1
        if key not in winners or _rank(row) < _rank(winners[key]):
            winners[key] = row.copy()
    cells = []
    for key in sorted(winners):
        cell = dict(zip(STRATUM + ('continuation', 'duplicate_reads_bin'), key))
        cell.update(elite=winners[key], attempts=counts[key])
        cells.append(cell)
    coverage = []
    for stratum in sorted(strata):
        item = dict(zip(STRATUM, stratum))
        item.update(occupied=sum(key[:len(STRATUM)] == stratum for key in winners), total=6)
        coverage.append(item)
    decisions = []
    for (version, tier), attempts in sorted(gates.items()):
        decision = {'version': version, 'tier': tier}
        decision.update(_gate(attempts))
        decisions.append(decision)
    return {'cells': cells, 'coverage': coverage, 'decisions': decisions,
            'failures': dict(sorted(failures.items()))}
