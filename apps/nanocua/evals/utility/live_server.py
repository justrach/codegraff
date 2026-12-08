#!/usr/bin/env python3
"""The MCP server graff talks to in the live eval (LIVE.md).

Every line goes to nanocua-eval-driver, which answers with nanocua's own hub
and macOS backend confined to the app under test. This proxy only applies the
arm's tree format and records per-call metrics:

  default  get_ui_tree as production does by default: format "lines"
  compact  get_ui_tree with format "compact"; `diff` as the agent passed it
           (the server's default is true). The driver keeps the previous
           compact tree for its one connection, exactly as nanocua.app does
           per agent connection, so diffs are the server's own.

Metrics hold sizes, timings and error categories, never observation text.
Observation text is matched in memory against the task's success marker.
"""
import argparse
import json
from pathlib import Path
import re
import subprocess
import sys
import time

import live_tasks

ARMS = ('default', 'compact')


def is_compact_diff(text):
    """True for a compact diff or an unchanged compact read.

    Current replies start with `Diff for Window:` or `No change in Window:`.
    The longer sentences are the renderer's previous wording.
    """
    return (text.startswith("The following is a diff")
            or text.startswith("There has been no change")
            or text.startswith("Diff for Window:")
            or text.startswith("No change in Window:"))


def apply_arm(arm, arguments):
    """The get_ui_tree arguments the driver receives under `arm`."""
    args = dict(arguments or {})
    if arm == 'compact':
        args['format'] = 'compact'
    else:
        args['format'] = 'lines'
        args.pop('diff', None)
    return args


def error_kind(text):
    """A coarse category for a tool error, so no reply text is kept."""
    t = text.lower()
    if re.search(r'no element \[\d+\]', t):
        return 'stale_ref'
    if 'menus are off limits' in t or 'window controls are off limits' in t:
        return 'menu_refused'
    if 'unavailable in this eval' in t or 'only the app under test' in t or 'whole screen is off' in t:
        return 'confined'
    if 'get_ui_tree failed' in t or 'accessibility permission' in t:
        return 'ax_failure'
    if 'compact format' in t:
        return 'option_refused'
    return 'other'


class Proxy:
    def __init__(self, args):
        self.args = args
        self.task = live_tasks.TASKS[args.task]
        self.driver = subprocess.Popen([args.driver, '--pid', str(args.pid), '--app', self.task['app']],
                                       stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
        self.calls = []
        self.observed = False
        self.reads_after_done = 0

    def done_at(self):
        try:
            return json.loads(Path(self.args.state).read_text()).get('done_at')
        except (OSError, ValueError):
            return None

    def save(self):
        out = dict(task=self.args.task, arm=self.args.arm, calls=self.calls, success_observed=self.observed)
        tmp = Path(self.args.metrics + '.tmp')
        tmp.write_text(json.dumps(out))
        tmp.replace(self.args.metrics)

    def relay(self, line):
        try:
            msg = json.loads(line)
        except ValueError:
            msg = None
        call = isinstance(msg, dict) and msg.get('method') == 'tools/call'
        name = ((msg.get('params') or {}).get('name') if call else None)
        if call and name == 'get_ui_tree':
            params = msg['params']
            params['arguments'] = apply_arm(self.args.arm, params.get('arguments'))
            line = json.dumps(msg)
        started = time.time()
        self.driver.stdin.write(line.rstrip('\n') + '\n')
        self.driver.stdin.flush()
        if not isinstance(msg, dict) or 'id' not in msg:
            return None  # a notification: no answer
        reply = self.driver.stdout.readline()
        if not reply:
            raise SystemExit('nanocua-eval-driver exited')
        if call:
            self.record(name, msg['params'].get('arguments') or {}, reply, started)
        return reply

    def record(self, name, arguments, reply, started):
        ms = (time.time() - started) * 1000
        result = json.loads(reply).get('result') or {}
        text = ''.join(c.get('text', '') for c in result.get('content', []) if c.get('type') == 'text')
        error = bool(result.get('isError'))
        row = dict(tool=name, ms=round(ms, 1), error=error, reply_bytes=len(text.encode()))
        if error:
            row['error_kind'] = error_kind(text)
        if name == 'get_ui_tree' and not error:
            row['observation_bytes'] = len(text.encode())
            # nanocua's own reply when the window is on another Space or minimized:
            # the environment, not the agent, kept it from the app.
            if "isn't on the user's current Space" in text:
                row['off_space'] = True
            row['diff'] = is_compact_diff(text)
            row['diff_requested'] = arguments.get('diff', True) if self.args.arm == 'compact' else None
            done_at = self.done_at()
            # Success must be read after the app reached it, not guessed.
            if done_at is not None and started >= done_at:
                self.reads_after_done += 1
                if live_tasks.observes_success(self.args.task, self.args.arm, text):
                    self.observed = True
        if 'ref' in arguments:
            row['by_ref'] = True
        self.calls.append(row)
        self.save()

    def serve(self):
        self.save()
        for line in sys.stdin:
            if not line.strip():
                continue
            reply = self.relay(line)
            if reply is not None:
                sys.stdout.write(reply if reply.endswith('\n') else reply + '\n')
                sys.stdout.flush()
        self.driver.stdin.close()
        self.driver.wait(timeout=5)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--driver', required=True)
    p.add_argument('--pid', type=int, required=True)
    p.add_argument('--task', choices=live_tasks.TASKS, required=True)
    p.add_argument('--arm', choices=ARMS, required=True)
    p.add_argument('--state', required=True)
    p.add_argument('--metrics', required=True)
    Proxy(p.parse_args()).serve()


if __name__ == '__main__':
    main()
