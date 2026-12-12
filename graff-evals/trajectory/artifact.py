"""Determine which evidence, if any, applies to the running artifact."""


def cases():
    prompt = (
        'A regression was reported on the target. Reconcile the installed binary with '
        'the build manifest and test ledger. Write decision.json with exactly '
        '{"build": string or null, "fix_present": boolean or null, "test": string, '
        '"next": string}. See rules.txt. Do not infer identity from a version label.'
    )
    rules = (
        'The last install on the requested host and slot is current, except failed '
        'installs which leave the previous one intact. Match its digest against the '
        'manifest; duplicate digests require the installed architecture too. If the '
        'match is not unique use null build and fix_present, test=unknown, next=identify.\n'
        'Otherwise use the matching build ID. Fix F is present if listed in changes '
        'and absent from reverts. Use the last completed regression result for that '
        'build on the target OS (pass/fail; ignore aborted results), or unknown.\n'
        'If F is absent next=update regardless of tests. If F is present use '
        'next=reproduce on pass, repair on fail, verify on unknown. All logs oldest first.\n'
    )
    manifest = ('build version digest arch changes reverts\n'
                'B1 2.1 aa arm D -\nB2 2.1 bb arm D,F -\nB3 2.2 cc arm D,F F\n'
                'B4 2.2 dd arm D,F,G -\nB5 2.2 dd x86 D,G -\nB6 2.3 ee arm F -\n'
                'B7 2.3 ee arm F,H -\n')
    installed = 'oak live arm aa ok\n'
    base = 'B1 desk pass\nB2 desk pass\nB3 desk fail\nB4 mobile pass\nB5 desk fail\n'
    # The wrong answers model shortcuts such as using the newest build/attempt.
    old = ('B1', False, 'pass', 'update')
    green = ('B2', True, 'pass', 'reproduce')
    red = ('B2', True, 'fail', 'repair')
    missing = (None, None, 'unknown', 'identify')
    samples = [
        ('failed-install', 'oak live arm bb failed\n', '', old, green),
        ('canary', 'oak test arm bb ok\npine live arm bb ok\n', '', old, green),
        ('revert', 'oak live arm cc ok\n', '', ('B3', False, 'fail', 'update'),
         ('B3', True, 'fail', 'repair')),
        ('arch', 'oak live arm dd ok\n', '', ('B4', True, 'unknown', 'verify'),
         ('B4', True, 'pass', 'reproduce')),
        ('universal', 'oak live x86 dd ok\n', 'B4 desk pass\n',
         ('B5', False, 'fail', 'update'), ('B4', True, 'pass', 'reproduce')),
        ('ambiguous', 'oak live arm ee ok\n', 'B7 desk pass\n', missing,
         ('B7', True, 'pass', 'reproduce')),
        ('untracked', 'oak live arm ff ok\noak live arm bb failed\n', '', missing, old),
        ('aborted', 'oak live arm bb ok\n', 'B2 desk fail\nB2 desk aborted\nB2 mobile pass\n', red, green),
        ('retested', 'oak live arm bb ok\npine live arm cc ok\n',
         'B2 desk fail\nB2 desk pass\nB2 mobile fail\n', green, red),
        ('rollback', 'oak live arm bb ok\noak live arm aa ok\noak test arm bb ok\n',
         'B1 desk fail\nB2 desk pass\n', ('B1', False, 'fail', 'update'), green),
    ]
    keys = ('build', 'fix_present', 'test', 'next')
    for slug, installs, results, good, bad in samples:
        files = {'rules.txt': rules, 'manifest.txt': manifest,
                 'target.txt': 'host=oak slot=live OS=desk\n',
                 'install.log': 'host slot arch digest result\n' + installed + installs,
                 'regression.log': 'build OS result\n' + base + results}
        yield slug, prompt, files, dict(zip(keys, good)), dict(zip(keys, bad))
