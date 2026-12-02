"""Tasks, success checks and failure reasons for the live eval (LIVE.md).

The five tasks of fixture.py keep their prompts and run as real AppKit
controls in live_fixture.swift. Two multi-step tasks act and read many times,
so compact diffs are exercised. Every pass/fail check reads the fixture app's
own state file, never the agent's claim alone. Pure functions, tested by
test_live.py.
"""
import re

from fixture import CASES
from run import correct_answer

TASKS = {
    **{name: dict(prompt=c['prompt'], app=title, max_model_calls=12, max_tool_calls=32, timeout=180,
                  multi_step=False)
       for (name, c), title in zip(CASES.items(), ('Calculator', 'Files', 'Signup', 'Settings', 'Preferences'))},
    'checklist': dict(
        prompt='In Groceries, add the items eggs, milk and bread to the list, then remove milk, '
               'and report the items now listed, in order.',
        app='Groceries', max_model_calls=24, max_tool_calls=64, timeout=300, multi_step=True),
    'keypad': dict(
        prompt='In Keypad, using its buttons, compute 25 + 17, then multiply that result by 3, '
               'and report the final displayed result.',
        app='Keypad', max_model_calls=24, max_tool_calls=64, timeout=300, multi_step=True),
    # A large window: 8 project groups of 7 task rows (Done checkbox, title,
    # owner, due date, Edit button), a status line and a Details form.
    'tracker_done': dict(
        case='tracker',
        prompt='In Tracker, mark the task "Write release notes" (project Atlas) and the task '
               '"Fix login timeout" (project Beacon) as done, then report the status line.',
        app='Tracker', max_model_calls=24, max_tool_calls=64, timeout=300, multi_step=True),
    'tracker_edit': dict(
        case='tracker',
        prompt='In Tracker, open the task "Migrate billing tables" (project Comet) with its Edit button, '
               'set its owner to Dana and its due date to 2027-03-15 in the Details form, save, and '
               "report the owner and due date that the task's row now shows.",
        app='Tracker', max_model_calls=24, max_tool_calls=64, timeout=300, multi_step=True),
}

TRACKER_DONE = {'Write release notes', 'Fix login timeout'}
TRACKER_EDIT = 'Migrate billing tables'

# What a read must show, after the app reached success, for the agent to have
# seen it. Lines and compact print the same fact differently.
_SUCCESS = {
    'calculator': {'default': r'value="Result: 42"', 'compact': r'\btext Result: 42\b'},
    'file_info': {'default': r'2496326 bytes', 'compact': r'2496326 bytes'},
    'validation': {'default': r'Email must contain @ and a domain\.', 'compact': r'Email must contain @ and a domain\.'},
    'child_label': {'default': r'Team only', 'compact': r'Team only'},
    'toggle': {'default': r'CheckBox "Auto save" value="1"', 'compact': r'checkbox Auto save, Value: 1\b'},
    'keypad': {'default': r'desc="Display" value="100"', 'compact': r'Display, Value: 100\b'},
}


def observes_success(task, arm, text):
    """Whether observation `text` (from `arm`) shows the task's success."""
    pattern = _SUCCESS.get(task, {}).get(arm)
    return bool(pattern and re.search(pattern, text))


def presses(state):
    return [e for e in state.get('events', []) if e.get('kind') == 'press']


def app_succeeded(task, state):
    """Whether the fixture app reached the task's goal, from its own state."""
    if task.startswith('tracker'):
        pass  # judged from the tracker's rows, below
    elif not state.get('done'):
        return False
    if task == 'checklist':
        added = [e.get('detail', '').lower() for e in presses(state) if e.get('target') == 'Add']
        removed = [e.get('detail', '').lower() for e in presses(state) if e.get('target') == 'Remove']
        items = [i.lower() for i in state.get('items', [])]
        return items == ['eggs', 'bread'] and 'milk' in added and removed == ['milk']
    if task == 'keypad':
        keys = ''.join(e.get('target', '') for e in presses(state))
        # The chain itself, not 100 typed directly: from the last clear, without '='.
        chain = keys.split('C')[-1].replace('=', '')
        return state.get('items') == ['126'] and chain == '25+17×3'
    if task == 'tracker_done':
        done = {t['title'] for t in state.get('tracker', []) if t.get('done')}
        return done == TRACKER_DONE
    if task == 'tracker_edit':
        rows = state.get('tracker', [])
        target = [t for t in rows if t.get('title') == TRACKER_EDIT]
        saved = any(e.get('target') == 'Save' and e.get('detail') == TRACKER_EDIT for e in presses(state))
        others_changed = any(e.get('target') == 'Save' and e.get('detail') != TRACKER_EDIT for e in presses(state))
        return (saved and not others_changed and len(target) == 1
                and target[0].get('owner') == 'Dana' and target[0].get('due') == '2027-03-15')
    return True


def answer_correct(task, answer):
    s = re.sub(r'\s+', ' ', (answer or '').lower()).replace(',', '')
    if task == 'checklist':
        return 'eggs' in s and 'bread' in s and s.index('eggs') < s.index('bread')
    if task == 'keypad':
        return re.search(r'(?<![\d.])126(?!\d|\.\d)', s) is not None
    if task == 'tracker_done':
        return re.search(r'\b2 done\b', s) is not None
    if task == 'tracker_edit':
        return 'dana' in s and '2027-03-15' in s
    return correct_answer(task, answer or '')


_NOT_FOUND = re.compile(r"can(?:no|')t (?:find|read|locate|see)|could(?: not|n't) (?:find|read|locate)|not (?:found|visible|shown)|unable to (?:find|read|locate)|no (?:such )?(?:element|button|field)", re.I)

# Presses that act on the wrong control, per task: the right controls only.
_RIGHT = {
    'calculator': {'Calculate'},
    'file_info': {'clip.mov'},
    'validation': {'Submit'},
    'child_label': {'Privacy'},
    'toggle': {'Auto save'},
    'checklist': {'Add', 'Remove'},
    'keypad': set('0123456789+−×÷=C'),
    'tracker_done': {'Done'},
    'tracker_edit': {'Edit', 'Save'},
}


def wrong_press(task, state):
    """Whether any press hit a control the task never needs, or acted wrongly."""
    ps = presses(state)
    if any(e.get('target') not in _RIGHT[task] for e in ps):
        return True
    if task == 'checklist':
        return any(e.get('target') == 'Remove' and e.get('detail', '').lower() != 'milk' for e in ps)
    if task == 'keypad':
        return bool(ps) and not app_succeeded(task, state) and state.get('items') not in (['0'], [])
    if task == 'tracker_done':
        return any(e.get('detail') not in TRACKER_DONE for e in ps)
    if task == 'tracker_edit':
        return any(e.get('detail') != TRACKER_EDIT for e in ps)
    if task in ('calculator', 'validation'):
        return bool(ps) and not state.get('done')
    return False


HARNESS_REASONS = {'authentication_required', 'quota_exhausted', 'transient_failure', 'invalid_request', 'cancelled'}


def classify(task, *, result, state, metrics, timed_out, answer):
    """(status, reason): status pass | task_failure | harness_error.

    Order: harness errors first; then a pass; then the most specific cause.
    """
    calls = metrics.get('calls', []) if metrics else []
    reason = (result or {}).get('reason')
    if not state:
        return 'harness_error', 'fixture_not_started'
    if metrics is None:
        return 'harness_error', 'mcp_server_not_started'
    if reason in HARNESS_REASONS:
        return 'harness_error', reason
    if any(c.get('error_kind') == 'ax_failure' for c in calls):
        return 'harness_error', 'ax_failure'
    if not calls:
        return 'harness_error', 'timeout_before_first_call' if timed_out else 'no_tool_call'
    ok_state = app_succeeded(task, state)
    if not ok_state and any(c.get('off_space') for c in calls):
        # The user was on another Space (a full-screen app, say): nanocua can't see the window.
        return 'harness_error', 'window_off_space'
    observed = TASKS[task]['multi_step'] or metrics.get('success_observed', False)
    clean = (result or {}).get('exit_code') == 0 and not timed_out
    if clean and ok_state and observed and answer_correct(task, answer):
        return 'pass', None
    if timed_out or reason == 'budget_exhausted':
        return 'task_failure', 'cap_hit'
    if wrong_press(task, state):
        return 'task_failure', 'wrong_element'
    if any(c.get('error_kind') == 'stale_ref' for c in calls) and not ok_state:
        return 'task_failure', 'stale_id'
    if _NOT_FOUND.search(answer or '') and not ok_state:
        return 'task_failure', 'could_not_find'
    if ok_state:
        # The app got there; the agent didn't read it back or reported it wrong.
        return 'task_failure', 'unverified_or_wrong_answer'
    return 'task_failure', 'gave_up'
