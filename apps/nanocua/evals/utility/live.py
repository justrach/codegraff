#!/usr/bin/env python3
"""Live format comparison: the same Codegraff agent, the same tasks and prompts,
with get_ui_tree in the lines format (production default) or the compact one.

Drives real AppKit controls in the eval's own fixture app (live_fixture.swift),
launched in the background for each run and quit afterwards. No other app is
read or touched: nanocua-eval-driver confines every call to the fixture's pid.
Nothing here requests or changes a macOS permission. See LIVE.md.
"""
import argparse
import ctypes
import json
import os
from pathlib import Path
import random
import signal
import subprocess
import sys
import tempfile
import time

import live_tasks

HERE = Path(__file__).resolve().parent
APP = HERE.parent.parent
ARMS = ('default', 'compact')
SYSTEM = '''You are testing an application on this computer through nanocua MCP tools.
Only use nanocua tools and load_tool_schemas if needed. Never use other tools,
network, files, shell, subagents, screenshots, menus, or other applications.
Start with get_ui_tree using its default options. Act using refs returned by
the latest tree, not guessed refs or coordinates. If a necessary label or
result is absent, request get_ui_tree with interactive_only:false and
include_frames:false. If that still omits it, report that you cannot read it.
After acting, read the tree again to verify the actual result. Do not calculate,
infer, or guess an answer that the tool did not show. Return the requested
answer concisely. Do not explain the test or request permissions.'''

PLIST = '''<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Fixture</string>
<key>CFBundleIdentifier</key><string>com.codegraff.nanocua-eval-fixture</string>
<key>CFBundleName</key><string>Fixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
'''


def schedule(tasks, runs, seed):
    """(rep, task, arm) in run order. Each (task, rep) pair runs both arms back
    to back, which arm first alternating, and task order shuffles per rep, so
    machine load and time of day fall on both arms alike."""
    rng = random.Random(seed)
    order = []
    for rep in range(runs):
        ts = list(tasks)
        rng.shuffle(ts)
        for i, task in enumerate(ts):
            arms = ARMS if (rep + i) % 2 == 0 else ARMS[::-1]
            order.extend((rep, task, arm) for arm in arms)
    return order


def screen_locked():
    out = subprocess.run(['ioreg', '-n', 'Root', '-d1', '-a'], capture_output=True, text=True).stdout
    return '<key>CGSSessionScreenIsLocked</key>\n\t<true/>' in out or '<key>IOConsoleLocked</key>\n\t<true/>' in out


def wait_reachable(driver, pid, poll, limit, check=None, sleep=time.sleep, clock=time.time):
    """Waits, without spending tokens, until app `pid`'s window is on the user's
    current Space and the screen is unlocked. Reads the window list only: never
    switches Spaces or takes focus. Returns (reachable, seconds waited)."""
    check = check or (lambda: not screen_locked() and subprocess.run(
        [str(driver), '--reachable', str(pid)], capture_output=True).returncode == 0)
    started = clock()
    for _ in range(3):  # a new window takes a moment to appear
        if check():
            return True, round(clock() - started, 1)
        sleep(1)
    while clock() - started < limit:
        sleep(poll)
        if check():
            return True, round(clock() - started, 1)
    return False, round(clock() - started, 1)


def preflight():
    """Why live runs can't start here, or None. Reads, never requests."""
    if sys.platform != 'darwin':
        return 'live runs need macOS'
    ax = ctypes.cdll.LoadLibrary('/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices')
    ax.AXIsProcessTrusted.restype = ctypes.c_bool
    if not ax.AXIsProcessTrusted():
        return ('this terminal has no Accessibility permission; grant it yourself in System Settings '
                '(Privacy & Security > Accessibility), then rerun')
    return None


def build_fixture(cache):
    """The fixture app bundle, rebuilt when its source changes."""
    bundle = cache / 'Fixture.app'
    exe = bundle / 'Contents/MacOS/Fixture'
    src = HERE / 'live_fixture.swift'
    if not exe.exists() or exe.stat().st_mtime < src.stat().st_mtime:
        exe.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(['swiftc', '-O', str(src), '-o', str(exe)], check=True)
        (bundle / 'Contents/Info.plist').write_text(PLIST)
    return bundle


def launch(bundle, task, state, timeout=10):
    """Starts a new fixture instance in the background; returns its pid."""
    case = live_tasks.TASKS[task].get('case', task)
    subprocess.run(['open', '-g', '-n', '-F', str(bundle), '--args', '--case', case, '--state', str(state)], check=True)
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            return json.loads(state.read_text())['pid']
        except (OSError, ValueError, KeyError):
            time.sleep(0.2)
    return None


def quit_app(pid, bundle):
    """Ends the fixture instance the eval started, and only that one."""
    try:
        exe = subprocess.run(['ps', '-o', 'comm=', '-p', str(pid)], capture_output=True, text=True).stdout.strip()
        if exe.endswith('Fixture.app/Contents/MacOS/Fixture') or exe.endswith('/Fixture'):
            os.kill(pid, signal.SIGTERM)
    except (ProcessLookupError, PermissionError):
        pass


def run_graff(args, task, arm, pid, tmp, state, metrics):
    t = live_tasks.TASKS[task]
    config = Path(tmp) / 'mcp.json'
    config.write_text(json.dumps({'mcpServers': {'nanocua': {
        'command': sys.executable,
        'args': [str(HERE / 'live_server.py'), '--driver', str(args.driver), '--pid', str(pid),
                 '--task', task, '--arm', arm, '--state', str(state), '--metrics', str(metrics)],
    }}}))
    env = dict(os.environ, GRAFF_MCP_CONFIG=str(config), GRAFF_NO_PLUGINS='1', GRAFF_NO_TELEMETRY='1',
               GRAFF_FLEET='off', GRAFF_NO_SMOLIFY='1', GRAFF_NO_UPDATE_CHECK='1',
               # Act in the same turn (no read-only planning phase), and give the
               # nanocua tools' schemas up front rather than behind a load call.
               GRAFF_ORCHESTRATOR='off', GRAFF_MCP_EAGER='nanocua')
    if args.isolated_home:
        env.update(HOME=tmp, USERPROFILE=tmp)
    command = [str(args.graff), '-p', '--yolo', '--no-local-tools', '--no-rlm', '--lean' if args.lean else '--no-lean',
               '--no-telemetry', '--learning-privacy', 'local',
               '--max-model-calls', str(t['max_model_calls']), '--max-run-tool-calls', str(t['max_tool_calls']),
               '--output-format', 'stream-json', '--system-prompt', SYSTEM]
    if args.model:
        command.extend(['--model', args.model])
    command.append(t['prompt'])
    work = Path(tmp) / 'work'
    work.mkdir()
    proc = subprocess.Popen(command, cwd=work, env=env, text=True, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, start_new_session=True)
    timed_out = False
    try:
        stdout, stderr = proc.communicate(timeout=t['timeout'])
    except subprocess.TimeoutExpired:
        timed_out = True
        os.killpg(proc.pid, signal.SIGTERM)
        try:
            stdout, stderr = proc.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGKILL)
            stdout, stderr = proc.communicate()
    if args.debug_dir:
        # Local debugging only: the agent's stream for this run, never committed.
        args.debug_dir.mkdir(parents=True, exist_ok=True)
        (args.debug_dir / f'{task}-{arm}-{int(time.time())}.jsonl').write_text(stdout)
    events = []
    for line in stdout.splitlines():
        try:
            events.append(json.loads(line))
        except ValueError:
            pass
    result = next((e for e in reversed(events) if e.get('type') == 'result'), None)
    return proc.returncode, timed_out, result, stderr


def run_one(args, bundle, rep, task, arm):
    started = time.time()
    with tempfile.TemporaryDirectory(prefix='nanocua-live-') as tmp:
        state = Path(tmp) / 'state.json'
        metrics_path = Path(tmp) / 'metrics.json'
        pid = launch(bundle, task, state)
        waited = 0.0
        try:
            if pid is None:
                code, timed_out, result, stderr = None, False, None, ''
            else:
                reachable, waited = wait_reachable(args.driver, pid, args.poll, args.wait_limit)
                if not reachable:
                    # Not run: no model call was made. Retried at the end.
                    return dict(rep=rep, task=task, arm=arm, not_run=True, waited_s=waited)
                time.sleep(0.5)  # let the window finish appearing
                code, timed_out, result, stderr = run_graff(args, task, arm, pid, tmp, state, metrics_path)
        finally:
            if pid is not None:
                quit_app(pid, bundle)
        try:
            app_state = json.loads(state.read_text())
        except (OSError, ValueError):
            app_state = None
        try:
            metrics = json.loads(metrics_path.read_text())
        except (OSError, ValueError):
            metrics = None
    answer = (result or {}).get('result', '')
    status, reason = live_tasks.classify(task, result=result, state=app_state, metrics=metrics,
                                         timed_out=timed_out, answer=answer)
    calls = (metrics or {}).get('calls', [])
    reads = [c for c in calls if c['tool'] == 'get_ui_tree' and not c['error']]
    usage = (result or {}).get('usage') or {}
    row = dict(
        rep=rep, task=task, arm=arm, status=status, passed=status == 'pass', failure_reason=reason,
        exit_code=code, result_reason=(result or {}).get('reason'), timed_out=timed_out,
        wall_s=round(time.time() - started, 2), agent_s=round((result or {}).get('duration_ms', 0) / 1000, 2),
        model_calls=(result or {}).get('model_calls'),
        input_tokens=usage.get('input_tokens'), cached_input_tokens=usage.get('cached_input_tokens'),
        output_tokens=usage.get('output_tokens'), missing_usage_calls=usage.get('missing_usage_calls'),
        tool_calls=len(calls), tool_errors=sum(c['error'] for c in calls),
        error_kinds=sorted({c.get('error_kind') for c in calls if c.get('error_kind')}),
        stale_refs=sum(c.get('error_kind') == 'stale_ref' for c in calls),
        tree_reads=len(reads), diff_reads=sum(bool(c.get('diff')) for c in reads),
        off_space_reads=sum(bool(c.get('off_space')) for c in reads),
        observation_bytes=sum(c.get('observation_bytes', 0) for c in reads),
        reply_bytes=sum(c['reply_bytes'] for c in calls),
        capture_ms=round(sum(c['ms'] for c in reads), 1),
        capture_ms_per_read=sorted(c['ms'] for c in reads),
        observation_bytes_per_read=[c.get('observation_bytes', 0) for c in reads],
        waited_s=waited, run_label=args.label,
        success_observed=(metrics or {}).get('success_observed'),
        app_succeeded=bool(app_state and live_tasks.app_succeeded(task, app_state)),
        answer_correct=live_tasks.answer_correct(task, answer),
    )
    if status == 'harness_error' and args.diagnostics and stderr:
        # Shown locally for a failed pilot, never saved.
        print(stderr.strip().splitlines()[-1][:300], file=sys.stderr)
    return row


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--graff', type=Path, required=True)
    p.add_argument('--driver', type=Path, default=APP / 'zig-out/bin/nanocua-eval-driver')
    p.add_argument('--model', help='The same explicit model for every run (else graff\'s configured default)')
    p.add_argument('--tasks', nargs='+', choices=live_tasks.TASKS, default=list(live_tasks.TASKS))
    p.add_argument('--arms', nargs='+', choices=ARMS, default=list(ARMS))
    p.add_argument('--runs', type=int, default=5, help='Runs per task and arm')
    p.add_argument('--seed', type=int, default=384)
    p.add_argument('--output', type=Path, required=True, help='JSONL, appended run by run')
    p.add_argument('--resume', action='store_true', help='Skip (rep, task, arm) already in --output')
    p.add_argument('--isolated-home', action='store_true',
                   help='Run graff with a temporary HOME (needs provider credentials in the environment)')
    p.add_argument('--lean', action='store_true', help="graff's slim tool surface (fewer tokens per model call)")
    p.add_argument('--diagnostics', action='store_true')
    p.add_argument('--debug-dir', type=Path, help='Save each run\'s raw agent stream here (local debugging only)')
    p.add_argument('--poll', type=float, default=45, help='Seconds between reachability checks')
    p.add_argument('--wait-limit', type=float, default=1200, help='Longest wait for a reachable window, per run')
    p.add_argument('--stop-at', type=int, default=0,
                   help='Start no run that could take reported input tokens in --output past this')
    p.add_argument('--label', default='', help='Stored with each row, to tell runs apart when merging')
    args = p.parse_args()
    args.not_run_log = lambda: args.output.with_suffix('.not-run.jsonl')
    why = preflight()
    if why:
        print(f'live eval not run: {why}', file=sys.stderr)
        return 2
    if not args.driver.exists():
        print('build the driver first: zig build live-eval', file=sys.stderr)
        return 2
    args.graff, args.driver = args.graff.resolve(), args.driver.resolve()
    bundle = build_fixture(APP / '.zig-cache/live-fixture')
    done = set()
    if args.resume and args.output.exists():
        for line in args.output.read_text().splitlines():
            r = json.loads(line)
            done.add((r['rep'], r['task'], r['arm']))
    args.output.parent.mkdir(parents=True, exist_ok=True)
    plan = [x for x in schedule(args.tasks, args.runs, args.seed) if x[2] in args.arms and x not in done]
    retry = []
    for i, (rep, task, arm) in enumerate(plan, 1):
        if over_budget(args):
            return 0
        if not record(args, run_one(args, bundle, rep, task, arm), f'{i}/{len(plan)}'):
            retry.append((rep, task, arm))
    # Runs the Space kept from starting, or that lost the window mid-run, once more.
    for i, (rep, task, arm) in enumerate(retry, 1):
        if over_budget(args):
            return 0
        record(args, run_one(args, bundle, rep, task, arm), f'retry {i}/{len(retry)}')
    return 0


def spent(path):
    """Input tokens the provider reported for every run in `path`."""
    if not path.exists():
        return 0
    return sum(json.loads(l).get('input_tokens') or 0 for l in path.read_text().splitlines() if l.strip())


def over_budget(args):
    """Whether the next run could pass --stop-at (the costliest run so far as its estimate)."""
    if not args.stop_at:
        return False
    rows = [json.loads(l) for l in args.output.read_text().splitlines() if l.strip()] if args.output.exists() else []
    worst = max((r.get('input_tokens') or 0 for r in rows), default=0)
    total = spent(args.output)
    if total + worst > args.stop_at:
        print(f'stopping: {total} input tokens spent, next run could pass {args.stop_at}', flush=True)
        return True
    return False


def record(args, row, where):
    """Logs a run; False if it should be retried at the end."""
    if row.get('not_run'):
        with args.not_run_log().open('a') as f:
            f.write(json.dumps(row) + '\n')
        print(f'[{where}] rep {row["rep"]} {row["task"]}/{row["arm"]}: not run, window unreachable for '
              f'{row["waited_s"]}s (no tokens spent)', flush=True)
        return False
    with args.output.open('a') as f:
        f.write(json.dumps(row) + '\n')
    print(f'[{where}] rep {row["rep"]} {row["task"]}/{row["arm"]}: {row["status"]}'
          f'{" (" + row["failure_reason"] + ")" if row["failure_reason"] else ""}; '
          f'{row["tool_calls"]} calls, {row["tree_reads"]} reads ({row["diff_reads"]} diffs), '
          f'{row["observation_bytes"]} obs bytes, in {row["input_tokens"]} out {row["output_tokens"]} tokens, '
          f'{row["wall_s"]}s (waited {row["waited_s"]}s)', flush=True)
    return row['failure_reason'] != 'window_off_space'



if __name__ == '__main__':
    sys.exit(main())
