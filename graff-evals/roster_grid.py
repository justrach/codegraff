#!/usr/bin/env python3
"""Worker-reuse MAP-Elites grid. Default: a local, model-free search on generated files.
--live explicitly spends subscription calls; --replay reads a saved grid without a model.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import random
import re
import shutil
import sys
import tempfile
import time

from roster_archive import CASES, summarize

SEEDS = [('train', 11), ('train', 23), ('holdout', 71), ('holdout', 83)]
KEYS = ('accept', 'overflow', 'backoff', 'resume', 'idle', 'drain', 'retry', 'bypass')


def fixture(work, split, seed):
    # The oracle stays outside the model's workspace. Holdout also changes the
    # filenames, row order and requested keys, not just the answer strings.
    rng = random.Random(seed)
    names = ('parser.txt', 'export.txt') if split == 'train' else ('decoder.txt', 'delivery.txt')
    blobs, tables = {}, {}
    for name in names:
        order = list(KEYS)
        rng.shuffle(order)
        table = {key: f'{rng.getrandbits(48):012x}' for key in order}
        data = ''.join(f'{key}: {value}\n' for key, value in table.items()).encode()
        (work / name).write_bytes(data)
        blobs[name], tables[name] = data, table
    edition = f'{rng.getrandbits(32):08x}'
    tables['manifest.txt'] = {'edition': edition}
    blobs['manifest.txt'] = ('edition: ' + edition + '\n').encode()
    (work / 'manifest.txt').write_bytes(blobs['manifest.txt'])
    return names, blobs, tables, (('accept', 'retry') if split == 'train' else ('drain', 'backoff'))


def exact(answers, truth):
    return (isinstance(answers, list) and len(answers) == len(truth) and
            all(isinstance(a, str) and a.strip() == t for a, t in zip(answers, truth)))


def worker_answer(text, expected):
    # Reports may include a path/citation. Never accept a dump of the whole
    # table or a conflicting value as a correct lookup.
    return isinstance(text, str) and set(re.findall(r'\b[0-9a-f]{12}\b', text)) == {expected}


def score_answers(row, truth):
    row['root_correct'] = exact(row.pop('answers'), truth)
    warm = row.pop('warm_worker_answer', None)
    follow = row.pop('follow_worker_answer', None)
    row['warm_worker_correct'] = worker_answer(warm, truth[0].split(':')[-1]) if row['arm'] != 'solo' else None
    row['follow_worker_correct'] = worker_answer(follow, truth[1]) if row['continuation'] in ('reuse', 'fresh') else None
    row['correct'] = row['root_correct'] and False not in (row['warm_worker_correct'], row['follow_worker_correct'])


def unchanged(work, blobs):
    try:
        return all(not (work / name).is_symlink() and (work / name).read_bytes() == data
                   for name, data in blobs.items())
    except OSError:
        return False


def prompts(harness, arm, names, keys, case):
    a, b = names
    scope = ('For both turns use direct file reads in this synthetic fixture, or facts already read. '
             'No shell, edits, network or other sources. ')
    if arm == 'solo':
        how = f'Work alone without delegating. Read the edition in manifest.txt and the {keys[0]} value in {a}. '
    else:
        how = (f'The first turn is a delegation exercise with two independent assignments. First launch exactly one '
               f'native reader named table-reader to inspect all of {a} and return only the value for {keys[0]}. ')
        if harness == 'graff':
            how += ('Use subagent with retained:true, run_in_background:true, isolation:shared_cwd, low effort '
                    'and the session-pinned worker model. ')
        how += (f'While it works, your own assignment is to read the edition in manifest.txt. Do not inspect {a} '
                'yourself this turn. Collect the reader’s actual report and combine it with your manifest result. ')
    warm = scope + how + 'Reply with exactly edition:value (the two raw values separated by a colon).'
    follow = f'In {a if case == "related" else b}, what is the value of {keys[1]}? Reply with just the value.'
    return warm, follow


def scripted(work, files, tables, keys, case, genome):
    """Execute a tiny policy, recording actual reads and cache hits, not canned bins.

    Bits: retain a separate reader, consult that reader, verify old input. A
    consultation without a retained reader starts a fresh one. All counters
    are measured fixture operations; timings are not model timings.
    """
    retained, consult, verify = (bool(genome & bit) for bit in (1, 2, 4))
    memo, reads = {}, [[], []]
    def lookup(actor, name, key, turn, force=False):
        cached = memo.setdefault(actor, {})
        if force or name not in cached:
            reads[turn].append(name)
            cached[name] = dict(line.split(': ', 1) for line in (work / name).read_text().splitlines())
        return cached[name][key]
    start = time.perf_counter()
    warm_who = 'reader' if retained else 'lead'
    first = lookup('lead', 'manifest.txt', 'edition', 0) + ':' + lookup(warm_who, files[0], keys[0], 0)
    tick = time.perf_counter()
    actor = ('reader' if retained else 'new-reader') if consult else 'lead'
    if verify:
        lookup(actor, files[0], keys[0], 1, force=True)
    name = files[0] if case == 'related' else files[1]
    last = lookup(actor, name, keys[1], 1)
    finish = time.perf_counter()
    return dict(source='scripted', version='fixture-v1', tier='default', harness='graff', split='train',
                seed=11, case=case, genome=genome, arm=('roster' if consult else 'retained') if retained else 'solo',
                continuation='reuse' if actor == warm_who == 'reader' else 'fresh' if actor == 'new-reader' else 'solo',
                duplicate_reads=sum(p in reads[0] for p in reads[1]), work_units=len(reads[1]) + int(consult),
                follow_s=finish-tick, wall_s=finish-start, calls=None, tokens=None, error=None,
                correct=exact([first, last], [tables['manifest.txt']['edition'] + ':' + tables[files[0]][keys[0]], tables[name][keys[1]]]), valid_route=True)


def demo():
    rows = []
    with tempfile.TemporaryDirectory(prefix='graff-grid-demo-') as tmp:
        work = Path(tmp)
        files, blobs, tables, keys = fixture(work, 'train', 11)
        for case in CASES:
            seen, elites = set(), []
            rng = random.Random(11)
            while len(seen) < 8:
                # Select an occupied cell, mutate one bit of its elite. If its
                # neighborhood is exhausted, restart at an unseen seed policy.
                parent = rng.choice(elites) if elites else None
                neighbors = sorted({parent ^ bit for bit in (1, 2, 4)} - seen) if parent is not None else []
                child = rng.choice(neighbors or sorted(set(range(8)) - seen)) if seen else 0
                row = scripted(work, files, tables, keys, case, child)
                row.update(intact=unchanged(work, blobs), parent=parent if child in neighbors else None)
                rows.append(row)
                seen.add(child)
                elites = [c['elite']['genome'] for c in summarize(rows)['cells'] if c['case'] == case]
    return dict(mode='scripted', attempts=len(rows), **summarize(rows))


def fingerprint(binary):
    h = hashlib.sha256()
    with open(binary, 'rb') as f:
        for data in iter(lambda: f.read(1 << 20), b''):
            h.update(data)
    return h.hexdigest()


def live(args, parser):
    from reader_adapters import fx_preflight
    from roster_graff import run_graff
    from roster_fx import run_fx
    arms = []
    binaries, versions, unavailable = {}, {}, []
    if args.output_root:
        root = args.output_root.resolve()
        # Never save raw events in a checkout (including a surrounding unrelated repo).
        if any((p / '.git').exists() for p in (root, *root.parents)):
            parser.error('use a new private output directory outside any git checkout')
        root.mkdir(mode=0o700, parents=True, exist_ok=False)
    else:
        root = Path(tempfile.mkdtemp(prefix='graff-roster-live-')).resolve()
    print('Private artifacts: ' + str(root), file=sys.stderr, flush=True)
    for h in ('graff', 'fx') if args.harness == 'both' else (args.harness,):
        binary = shutil.which(getattr(args, h))
        if not binary:
            unavailable.append(h + ': executable unavailable')
            continue
        binaries[h] = str(Path(binary).resolve())
        versions[h] = fingerprint(binaries[h])
        if h == 'graff':
            arms.extend((h, a, args.tier) for a in ('solo', 'retained', 'roster'))
        else:
            ok, tier = fx_preflight(binaries[h], root, args.fx_tier or args.tier, args.provider, args.lead_model, args.worker_model)
            if not ok or tier is None:
                unavailable.append('fx: native subscription, isolation or model unavailable')
                continue
            arms.append((h, 'native', tier))
            if 'graff' in binaries and tier != args.tier:
                arms.extend(('graff', a, tier) for a in ('solo', 'retained', 'roster'))
    rows = []
    suites = SEEDS if args.suite == 'validation' else SEEDS[:1]
    with (root / 'attempts.jsonl').open('x', encoding='utf-8') as log:
        for iteration, (split, seed) in enumerate(suites):
            for j, case in enumerate(args.case or CASES):
                shift = (iteration + j) % len(arms) if arms else 0
                for h, arm, tier in arms[shift:] + arms[:shift]:
                    dest = root / f'{seed}-{case}-{h}-{tier}-{arm}'
                    work = dest / 'work'
                    work.mkdir(parents=True)
                    files, blobs, tables, keys = fixture(work, split, seed)
                    warm, follow = prompts(h, arm, files, keys, case)
                    params = (binaries[h], work, dest, warm, follow, arm == 'solo', tier, args.timeout, args.provider, args.lead_model, args.worker_model)
                    evidence = run_fx(*params) if h == 'fx' else run_graff(*params, roster=arm == 'roster')
                    target = files[0] if case == 'related' else files[1]
                    truth = [tables['manifest.txt']['edition'] + ':' + tables[files[0]][keys[0]], tables[target][keys[1]]]
                    route = json.dumps([args.provider, args.lead_model, args.worker_model]).encode()
                    version = versions[h] + ':fixture-v2:' + hashlib.sha256(route).hexdigest()
                    row = dict(evidence, source='live', harness=h, version=version, arm=arm, tier=tier,
                               split=split, case=case, seed=seed, intact=unchanged(work, blobs))
                    score_answers(row, truth)
                    if h == 'graff' and not row.get('error') and row['roster_seen'] != (arm == 'roster'):
                        row['error'] = 'roster_treatment_not_observed'
                    log.write(json.dumps(row, allow_nan=False) + '\n'); log.flush()
                    print(json.dumps(row, sort_keys=True), flush=True, file=sys.stderr)
                    rows.append(row)
            # No repeated subscription spend on broken instrumentation or a failed pilot.
            if not all(r['correct'] and r['valid_route'] and r['intact'] and not r['error'] for r in rows):
                break
    report = dict(mode='live', attempts=len(rows), unavailable=unavailable, **summarize(rows))
    (root / 'grid.json').write_text(json.dumps(report, indent=2, allow_nan=False) + '\n')
    return report, bool(rows) and not unavailable and not report['failures'].get('failed_attempt')


def table(report):
    lines = [f"Worker-reuse grid: {report['mode']} · {report['attempts']} attempts",
             'Cells show the best correct training run; — means no measured elite.']
    if report['mode'] == 'scripted':
        lines.append('Offline fixture search; numbers are work units, not model latency.')
    for cov in report['coverage']:
        cells = {(c['continuation'], c['duplicate_reads_bin']): c['elite'] for c in report['cells']
                 if all(c[k] == cov[k] for k in ('source', 'harness', 'version', 'tier', 'case'))}
        lines += ['', f"{cov['case']} · {cov['harness']} · {cov['tier']} · {cov['occupied']}/6 cells",
                  'Follow-up       No repeated read        Repeated read']
        for behavior in ('solo', 'fresh', 'reuse'):
            entries = []
            for reads in ('0', '1+'):
                e = cells.get((behavior, reads))
                if not e:
                    entries.append('—')
                elif e.get('genome') is not None:
                    entries.append(f"g{e['genome']} ({e['work_units']} units)")
                else:
                    entries.append(f"{e['arm']} ({e['follow_s']:.2f}s)")
            lines.append(f'{behavior:15} {entries[0]:23} {entries[1]}')
    for reason, count in report['failures'].items():
        lines.append(f'Excluded: {count} {reason}')
    for d in report['decisions']:
        lines.append(f"{d['tier']} roster: " + ('eligible for review' if d['promote'] else 'not promoted: ' + ', '.join(d['reasons'])))
    lines.extend(report.get('unavailable', []))
    return '\n'.join(lines)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--live', action='store_true', help='explicitly spend on the signed-in subscription')
    mode.add_argument('--replay', type=Path, help='rebuild the grid from a saved attempts.jsonl')
    parser.add_argument('--format', choices=('table', 'json'), default='table' if sys.stdout.isatty() else 'json')
    parser.add_argument('--provider', help='signed-in subscription provider (required for live runs)')
    parser.add_argument('--lead-model', help='explicit lead model (required for live runs)')
    parser.add_argument('--worker-model', help='explicit worker model (required for live runs)')
    parser.add_argument('--graff', default='graff')
    parser.add_argument('--fx', default='fx')
    parser.add_argument('--harness', choices=('graff', 'fx', 'both'), default='graff')
    parser.add_argument('--tier', choices=('default', 'fast', 'ultrafast'), default='ultrafast')
    parser.add_argument('--fx-tier', choices=('default', 'fast', 'ultrafast'), help='also measure Graff at this tier if different')
    parser.add_argument('--suite', choices=('smoke', 'validation'), default='smoke')
    parser.add_argument('--case', choices=CASES, action='append')
    parser.add_argument('--timeout', type=int, default=100, help='deadline seconds per two-turn trial (1–300)')
    parser.add_argument('--output-root', type=Path, help='new private directory for live results (default: temporary)')
    args = parser.parse_args(argv)
    if not 1 <= args.timeout <= 300 or (args.case and len(set(args.case)) != len(args.case)):
        parser.error('invalid timeout or repeated case')
    if args.live and os.name == 'nt':
        parser.error('live trials require POSIX process-group supervision; offline and replay are available')
    if args.live and not all((args.provider, args.lead_model, args.worker_model)):
        parser.error('--live requires --provider, --lead-model and --worker-model')
    os.umask(0o077)
    success = True
    if args.live:
        report, success = live(args, parser)
    elif args.replay:
        with args.replay.open(encoding='utf-8') as f:
            rows = [json.loads(line) for line in f if line.strip()]
        report = dict(mode='replay', attempts=len(rows), **summarize(rows))
    else:
        report = demo()
    print(table(report) if args.format == 'table' else json.dumps(report, sort_keys=True, allow_nan=False))
    return 0 if success else 1


if __name__ == '__main__':
    sys.exit(main())
