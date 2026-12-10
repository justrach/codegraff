#!/usr/bin/env python3
"""Aggregate a live run (live.py's JSONL) into the comparison table (LIVE.md).

Pass rates carry Wilson 95% intervals. Arms are compared on the runs they share
(the same task and repetition, run back to back): exact McNemar on pass/fail,
a paired bootstrap interval for the pass-rate difference, and exact sign tests
for calls, tokens, bytes and time. Harness errors are left out of pass rates
and counted on their own. Prints Markdown; aggregate numbers only.
"""
import argparse
from collections import Counter
import json
from math import comb, sqrt
from pathlib import Path
import random
import statistics

ARMS = ('default', 'compact')
LABEL = {'default': 'lines (default)', 'compact': 'compact'}


def wilson(k, n, z=1.959964):
    """Wilson score interval for k successes in n trials."""
    if n == 0:
        return (0.0, 1.0)
    p = k / n
    d = 1 + z * z / n
    c = (p + z * z / (2 * n)) / d
    h = z * sqrt(p * (1 - p) / n + z * z / (4 * n * n)) / d
    return (max(0.0, c - h), min(1.0, c + h))


def binom_two_sided(k, n):
    """Exact two-sided binomial test of k of n at p = 0.5."""
    if n == 0:
        return 1.0
    tail = sum(comb(n, i) for i in range(0, min(k, n - k) + 1)) / 2 ** n
    return min(1.0, 2 * tail)


def mcnemar(pairs):
    """(b, c, p): b = default passed and compact failed; c = the reverse."""
    b = sum(1 for d, c in pairs if d and not c)
    c = sum(1 for d, c in pairs if c and not d)
    return b, c, binom_two_sided(min(b, c), b + c)


def bootstrap_diff(pairs, iters=10000, seed=384):
    """95% interval for pass rate (compact - default) over resampled pairs."""
    if not pairs:
        return (0.0, 0.0)
    rng = random.Random(seed)
    diffs = []
    for _ in range(iters):
        sample = [pairs[rng.randrange(len(pairs))] for _ in pairs]
        diffs.append(sum(c - d for d, c in sample) / len(sample))
    diffs.sort()
    return (diffs[int(0.025 * iters)], diffs[int(0.975 * iters) - 1])


def sign_test(pairs):
    """(lower, higher, ties, p) for compact vs default on a paired metric."""
    lower = sum(1 for d, c in pairs if c < d)
    higher = sum(1 for d, c in pairs if c > d)
    return lower, higher, len(pairs) - lower - higher, binom_two_sided(min(lower, higher), lower + higher)


def med_range(values):
    v = [x for x in values if x is not None]
    if not v:
        return '–'
    m = statistics.median(v)
    fmt = (lambda x: f'{x:,.0f}') if max(abs(x) for x in v) >= 100 else (lambda x: f'{x:.1f}' if x != int(x) else f'{x:.0f}')
    return f'{fmt(m)} ({fmt(min(v))}–{fmt(max(v))})'


def pct(x):
    return f'{100 * x:.0f}%'


def load(path, label=''):
    """A run's rows, tagged with `label`. A run retried after a harness error
    keeps its last non-harness attempt."""
    rows = [json.loads(line) for line in Path(path).read_text().splitlines() if line.strip()]
    kept = {}
    for r in rows:
        r['run'] = label
        key = (r['rep'], r['task'], r['arm'])
        if key not in kept or kept[key]['status'] == 'harness_error' or r['status'] != 'harness_error':
            kept[key] = r
    attempts = len(rows)
    out = list(kept.values())
    for r in out:
        r['_attempts'] = attempts
    return out


def paired(rows):
    """{(run, rep, task): {arm: row}} for pairs where neither arm was a harness error."""
    by = {}
    for r in rows:
        by.setdefault((r.get('run', ''), r['rep'], r['task']), {})[r['arm']] = r
    return {k: v for k, v in by.items() if all(a in v and v[a]['status'] != 'harness_error' for a in ARMS)}


def per_read_ms(rows):
    return [ms for r in rows for ms in r.get('capture_ms_per_read', [])]


def report(rows, title='Live format comparison', groups=None):
    tasks = sorted({r['task'] for r in rows})
    valid = [r for r in rows if r['status'] != 'harness_error']
    out = [f'# {title}', '']
    out.append(f'{len(rows)} runs, {len(rows) - len(valid)} harness errors (excluded from pass rates).')
    out.append(f'Input tokens in these runs {sum(r.get("input_tokens") or 0 for r in rows):,}, '
               f'output tokens {sum(r.get("output_tokens") or 0 for r in rows):,} (as reported by the provider; '
               f'attempts replaced by a retry are not counted here).')
    out.append('')
    out.append('## Pass rate and cost per run')
    out.append('')
    out.append('Pass rate with Wilson 95% interval. Other columns: median (min–max) per run.')
    out.append('')
    out.append('| Task | Arm | Pass | Rate [95% CI] | Tool calls | Tree reads | Diff reads | Observation bytes | Input tokens | Output tokens | Wall s | Capture ms/read |')
    out.append('| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |')
    for task in tasks + ['all']:
        for arm in ARMS:
            g = [r for r in valid if r['arm'] == arm and (task == 'all' or r['task'] == task)]
            k, n = sum(r['passed'] for r in g), len(g)
            lo, hi = wilson(k, n)
            name = '**all**' if task == 'all' else task
            out.append(f'| {name} | {LABEL[arm]} | {k}/{n} | {pct(k / n) if n else "–"} [{pct(lo)}–{pct(hi)}] | '
                       f'{med_range([r["tool_calls"] for r in g])} | {med_range([r["tree_reads"] for r in g])} | '
                       f'{med_range([r["diff_reads"] for r in g])} | {med_range([r["observation_bytes"] for r in g])} | '
                       f'{med_range([r.get("input_tokens") for r in g])} | {med_range([r.get("output_tokens") for r in g])} | '
                       f'{med_range([r["wall_s"] for r in g])} | {med_range(per_read_ms(g))} |')
    out += paired_section(rows, '## Paired comparison (compact vs lines, same task and repetition)')
    for name, members in (groups or {}).items():
        sub = [r for r in rows if r['task'] in members]
        if sub:
            out += paired_section(sub, f'### Paired: {name} ({", ".join(sorted(members))})')
    out += ['', '## Observation size per read', '', 'Median bytes of the first read and of later reads, per run.', '',
            '| Task | Arm | First read | Later reads | Later reads that were diffs |', '| --- | --- | --- | --- | --- |']
    for task in tasks:
        for arm in ARMS:
            g = [r for r in valid if r['arm'] == arm and r['task'] == task and r.get('observation_bytes_per_read')]
            if not g:
                continue
            first = [r['observation_bytes_per_read'][0] for r in g]
            later = [b for r in g for b in r['observation_bytes_per_read'][1:]]
            diffs = sum(r['diff_reads'] for r in g)
            out.append(f'| {task} | {LABEL[arm]} | {med_range(first)} | {med_range(later)} | {diffs}/{len(later)} |')
    for heading, kind in (('Task failures by reason', 'task_failure'), ('Harness errors by reason (excluded)', 'harness_error')):
        out += ['', f'## {heading}', '']
        counts = {a: Counter(r['failure_reason'] for r in rows if r['arm'] == a and r['status'] == kind) for a in ARMS}
        reasons = sorted(set(counts['default']) | set(counts['compact']))
        out.append('| Reason | ' + ' | '.join(LABEL[a] for a in ARMS) + ' |')
        out.append('| --- | ' + ' | '.join('---' for _ in ARMS) + ' |')
        for reason in reasons:
            out.append(f'| {reason} | ' + ' | '.join(str(counts[a][reason]) for a in ARMS) + ' |')
        if not reasons:
            out.append('| (none) | ' + ' | '.join('0' for _ in ARMS) + ' |')
    return '\n'.join(out) + '\n'


METRICS = (('tool_calls', 'Tool calls'), ('tree_reads', 'Tree reads'), ('observation_bytes', 'Observation bytes'),
           ('input_tokens', 'Input tokens'), ('output_tokens', 'Output tokens'), ('wall_s', 'Wall time'),
           ('capture_ms', 'Capture time (all reads)'))


def paired_section(rows, heading):
    out = ['', heading, '']
    pairs = paired(rows)
    outcome = [(int(v['default']['passed']), int(v['compact']['passed'])) for v in pairs.values()]
    b, c, p = mcnemar(outcome)
    lo, hi = bootstrap_diff(outcome)
    diff = sum(cc - d for d, cc in outcome) / len(outcome) if outcome else 0
    out.append(f'{len(pairs)} complete pairs. Pass/fail: lines-only passes {b}, compact-only passes {c}, '
               f'exact McNemar p = {p:.3f}; pass-rate difference (compact − lines) {100 * diff:+.0f} points, '
               f'paired bootstrap 95% CI [{100 * lo:+.0f}, {100 * hi:+.0f}].')
    out.append('')
    out.append('| Metric | Compact lower | Compact higher | Ties | Sign test p | Median compact/lines ratio |')
    out.append('| --- | --- | --- | --- | --- | --- |')
    for key, name in METRICS:
        ps = [(v['default'].get(key), v['compact'].get(key)) for v in pairs.values()]
        ps = [(d, cc) for d, cc in ps if d is not None and cc is not None]
        lower, higher, ties, sp = sign_test(ps)
        ratios = [cc / d for d, cc in ps if d]
        ratio = f'{statistics.median(ratios):.2f}' if ratios else '–'
        out.append(f'| {name} | {lower} | {higher} | {ties} | {sp:.3f} | {ratio} |')
    out += ['', verdict(b, c, p, len(pairs))]
    return out


def verdict(b, c, p, n):
    if n == 0:
        return 'No complete pairs: nothing to compare.'
    need = next((k for k in range(1, 40) if binom_two_sided(0, k) < 0.05), None)
    if p >= 0.05:
        return (f'Not distinguishable from noise at this sample size: {b + c} of {n} pairs disagree '
                f'(exact McNemar p = {p:.2f}). A difference would need at least {need} discordant pairs, '
                f'all favoring one arm, to reach p < 0.05.')
    better = 'compact' if c > b else 'lines'
    return f'{better} passes more often on paired runs (exact McNemar p = {p:.3f}, {b + c} discordant pairs of {n}).'


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('results', type=Path, nargs='+', help='One JSONL per run; pairs never cross runs')
    p.add_argument('--labels', nargs='+', help='A label per results file')
    p.add_argument('--group', action='append', default=[], metavar='NAME=TASK,TASK',
                   help='Also compare these tasks on their own')
    p.add_argument('--output', type=Path)
    p.add_argument('--title', default='Live format comparison')
    args = p.parse_args()
    labels = args.labels or [str(i + 1) for i in range(len(args.results))]
    rows = [r for path, label in zip(args.results, labels) for r in load(path, label)]
    groups = {g.split('=', 1)[0]: set(g.split('=', 1)[1].split(',')) for g in args.group}
    text = report(rows, args.title, groups)
    if args.output:
        args.output.write_text(text)
    print(text)


if __name__ == '__main__':
    main()
