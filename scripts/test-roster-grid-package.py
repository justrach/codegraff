#!/usr/bin/env python3
"""Smoke the installed-style entry from an empty workspace and empty home."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile

parser = argparse.ArgumentParser()
parser.add_argument('--graff', required=True)
args = parser.parse_args()
graff = str(Path(args.graff).resolve())
with tempfile.TemporaryDirectory() as root:
    root = Path(root)
    cwd, home = root / 'cwd', root / 'home'
    cwd.mkdir()
    home.mkdir()
    env = {'PATH': os.environ.get('PATH', os.defpath), 'HOME': str(home),
           'GRAFF_NO_TELEMETRY': '1'}
    # Windows needs these for process creation and its temporary directory.
    for key in ('SystemRoot', 'TEMP', 'TMP'):
        if key in os.environ:
            env[key] = os.environ[key]
    result = subprocess.run([graff, 'learn', 'roster-grid'], cwd=cwd, env=env,
                            capture_output=True, text=True, timeout=60)
    assert result.returncode == 0, (result.returncode, result.stdout, result.stderr)
    data = json.loads(result.stdout)
    # Accept an enclosing report object but insist on real scripted cells.
    def objects(value):
        if isinstance(value, dict):
            yield value
            for child in value.values():
                yield from objects(child)
        elif isinstance(value, list):
            for child in value:
                yield from objects(child)
    archives = [v for v in objects(data) if 'cells' in v and 'decisions' in v]
    assert archives, data
    archive = archives[0]
    assert archive['cells'] and all(c['source'] == 'scripted' for c in archive['cells']), archive
    assert archive['decisions'] == [], archive
    assert not list(cwd.iterdir()), list(cwd.iterdir())
    assert not list(home.iterdir()), list(home.iterdir())

    # Preserve an argument containing spaces and propagate argparse's failure.
    bad = subprocess.run([graff, 'learn', 'roster-grid', '--not-an-option=two words'],
                         cwd=cwd, env=env, capture_output=True, text=True, timeout=60)
    assert bad.returncode == 2, (bad.returncode, bad.stdout, bad.stderr)
    assert '--not-an-option=two words' in bad.stderr, bad.stderr

    # A Python module in the working directory must not override the stdlib.
    (cwd / 'json.py').write_text('raise RuntimeError("cwd injection")\n')
    help_result = subprocess.run([graff, 'learn', 'roster-grid', '--help'],
                                 cwd=cwd, env=env, capture_output=True, text=True, timeout=60)
    assert help_result.returncode == 0, (help_result.stdout, help_result.stderr)
    assert 'cwd injection' not in help_result.stderr, help_result.stderr
