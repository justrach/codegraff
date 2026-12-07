# Live format comparison

Does an agent do macOS tasks better when `get_ui_tree` uses the compact format
(ADR 0395) than with the lines format that is the default? This runs the
**same Codegraff agent, model, prompts and tasks** against real AppKit
controls, through nanocua's own MCP hub and macOS backend, under two policies:

| Policy | `get_ui_tree` |
| --- | --- |
| `default` | `format: "lines"` (production default); `diff` dropped |
| `compact` | `format: "compact"`; `diff` as the agent sent it (default `true`) |

The policy is applied by the proxy (`live_server.py`) on every read, whatever
format the agent asked for. The driver keeps the previous compact tree for its
one connection exactly as nanocua.app keeps it per agent connection, so the
compact arm gets the server's own diffs; the lines arm never gets one.

## What it drives

- `live_fixture.swift`: the eval's own app, built and launched by the runner
  for each run (`open -g -n -F`: a new instance, in the background, without
  taking focus) and quit after it. Only made-up content. It holds the five tasks
  of `fixture.py` with their prompts unchanged, and four multi-step tasks:
  `checklist` (add three items, remove one, read the list back), `keypad` (a
  chain of operations on a button calculator), and on a large tracker window
  (8 groups of 7 task rows, a status line and a form: about 300 elements,
  10 KB as lines) `tracker_done` (mark two tasks done, read the status) and
  `tracker_edit` (edit a task through the form, save, read its row back).
- `nanocua-eval-driver` (`zig build live-eval`): nanocua's `mcp.Hub`, tool
  catalog and macOS backend over stdio, with input on for its one connection.
  `eval_confine.zig` pins every call to the fixture's pid and refuses
  `list_apps`, `screenshot`, `open_app`, `move_mouse`, `whole_screen`, menus
  and full-screen/zoom/minimize buttons. It doesn't use nanocua.app, its socket
  or its switches, and requests no permission: it needs the Accessibility
  permission the terminal running it already has, and stops if it is missing
  or the screen is locked.

System apps were considered and left out: Calculator restores the user's last
expression at launch and keeps a history, and TextEdit can restore documents
and lists recent files under its File menu.

## Checks

Every pass needs the fixture's own state file to show the goal reached
(checklist: the items added, then `milk` removed; keypad: the key chain, not
just `126`; tracker: the rows themselves, and no other row touched), a clean exit within the run's caps, and a correct final answer.
The five fixture tasks also need a read taken **after** the app reached success
that shows it (in either format), as in `fixture.py`. Failure reasons, first
that applies: `cap_hit` (model-call, tool-call or wall-time cap), `wrong_element`
(a control the task never needs, or a wrong value submitted), `stale_id` (a ref
the latest tree didn't hand out), `could_not_find`, `unverified_or_wrong_answer`
(the app got there; the agent didn't read it back or reported it wrong),
`gave_up`. Harness errors (fixture or MCP server didn't start, provider auth,
quota or transient failures, accessibility failures) are left out of pass
rates and counted on their own.

Before each run the runner checks, from the window list alone and without
spending tokens, that the fixture's window is on the user's current Space and
the screen is unlocked. If not, it waits and checks again (`--poll`, every 45 s,
for up to `--wait-limit`, 20 minutes). It never switches Spaces or takes focus. A
run that still can't start is logged as not run (`<output>.not-run.jsonl`) and
retried once at the end, as is a run that lost the window mid-run
(`window_off_space`, a harness error). `--stop-at N` starts no run that could
take the reported input tokens in `--output` past N.

Per run it records pass/fail, tool calls, tree reads and how many were diffs,
observation bytes (in total and per read), all reply bytes, the provider's
reported input and output tokens, wall time, per-read capture time (driver round trip), and the failure
reason. It keeps sizes, timings and error categories, never observation text,
transcripts or answers.

## Run

From `apps/nanocua`, on macOS with Zig 0.17 and Xcode's command-line tools:

```sh
zig build live-eval
python3 -m unittest discover -s evals/utility -p 'test_live.py' -v
python3 evals/utility/live.py --graff "$(command -v graff)" --model PROVIDER/MODEL \
  --runs 5 --output .zig-cache/live-format.jsonl
python3 evals/utility/live_analyze.py .zig-cache/live-format.jsonl \
  --group "large window=tracker_done,tracker_edit"
```

`live_analyze.py` takes several result files (`--labels` names them); pairs
never cross files, and a retried run replaces its harness-error attempt.

Runs use graff's configured provider and cost what it costs; each run is
graff's whole agent (its system prompt and tool catalog), not just the
observations. graff runs in a temporary working directory with this eval's MCP
config, plugins and local tools off, orchestrator planning off. It uses your
graff login unless `--isolated-home` (then supply credentials through the
provider's environment variable). Each (task, repetition) runs both policies
back to back, which first alternating, with task order shuffled per repetition
(`--seed`). `--tasks`, `--arms`, `--runs` and `--resume` bound a run.
`test_live.py` includes a dry run of the proxy against recorded fixture trees.

Results: [results/live-format-comparison.md](results/live-format-comparison.md).
