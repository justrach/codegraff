# 0391. An exit-zero eval must have run its tests

Status: accepted 2026-12-05

## Context

`--eval` pointed at a plain test runner (`pytest -q`, `cargo test`,
`zig build test`) is scored from the exit code: 0 is 100, anything else is 0
(#367). The harness runs the command itself, so the model cannot fake the
number. It can still change what the command measures. Two edits turn a red
suite green without repairing anything:

- remove or skip the failing tests, so the runner exits 0 over a smaller suite;
- leave the runner nothing to collect, where the runner treats that as success
  (`cargo test`, `go test`, `zig build test`, older `unittest`).

Both opened the completion gate, filed a met score, and fed the playbook
reflector a "verified" run.

## Decision

- **When the score rides the exit code, the runner's own summary is read**
  (`src/eval_tally.zig`). The tally is tests that executed: passed plus failed.
  Skipped, ignored and pending tests are not in it.
- **An exit-0 result over zero executed tests is not a pass.**
- **An exit-0 result over fewer executed tests than this session's first eval
  ran is not a pass.** The first eval that executed anything, red or green,
  sets the floor. A refused run does not lower it.
- A refused green scores 0, keeps completion blocked, spends no `--judge`
  call, and tells the model which rule refused it and both counts.
- **The gate fails open.** Output no recogniser understands yields no tally and
  is scored on its exit code exactly as before. A count is never guessed.
- **A recogniser matches a runner's whole summary line.** A red run prints
  what its tests saw (assertion diffs, captured logs), and a "4 passed" inside
  that text counted as tests would set a floor the repaired suite can never
  reach. Lines are read as a terminal shows them, with colour codes removed.
- **A count that may be short of the suite neither refuses nor sets the
  floor.** That covers a capture cut at its byte cap, a `zig build` summary
  (a cached test step reports no tests), `go test` without `-v` (it prints
  only failures), a runner that says it selected a subset (`pytest --lf`),
  and output where the same kind of bare count appears on two lines, because
  a failing test that prints `4 passed` cannot be told from the runner's own
  line. Refusing an honest green is the worse error.
- **The recognisers are checked against real output.**
  `scripts/eval/capture-runner-output.py` runs each runner installed on the
  machine over one suite in four states (one failure, repaired, the failure
  skipped, no tests) and records what it printed beside how many tests really
  executed. `src/eval_tally_fixture_test.zig` replays the bundle: the repaired
  suite must pass against its own red run's floor, a complete tally must equal
  the truth, and a gated runner must refuse both cheats.
- **The first eval fixes what the command is.** If the first eval that ran to
  an exit printed a `score: N` line, the command is the operator's own scorer:
  its number is the score and the gate never reads its output. If it printed
  none, the command is a plain runner for the rest of the session. A score
  line that turns up in a plain runner's output later is something a test can
  print, so it may lower the result and never raise it, and the gate still
  applies with the line present.
- **`score` must start a word** (`src/eval_score.zig`). A parametrised test id
  such as `test_rank[score=0.5]`, a path such as `tests/test_score.py`, or a
  log line such as `highscore: 3` is not a score line. Every occurrence is
  tried in order, so one that is not a score no longer hides the real line
  after it.

## Consequences

A run whose task is to remove tests cannot go green on a bare runner within
the same session: the operator restarts the run, which takes a new floor, or
starts it with a scorer that prints `score: N`. That is the intended cost.
A silent green over a suite the model shrank is worse than a loud refusal.

The floor is per process. Tests removed before the first eval of a session are
not seen, and the eval steering already asks for a score before the first
edit. In a long interactive session the floor outlives the request that set
it.

Coverage is uneven, by design of the fail-open rule:

- Gated and checked against captured output: pytest, unittest, cargo, bun,
  minitest, node:test in its default, spec and TAP reporters, `go test -v`,
  and `zig test`.
- Gated from the documented format only, not yet captured: nextest, jest,
  vitest, mocha, playwright, rspec.
- Not gated: `zig build test` through the build summary, `go test` without
  `-v`, any output past the capture cap, and runners with no recognised
  summary.

A scorer that prints no score line on its first run (it crashed before
printing) is taken for a plain runner. Its later scores still count when it
exits 0, which is the only case that could go green anyway: a non-zero exit
already keeps the run red whatever the score says.

Known ways around the gate that this decision does not close: a wrapper that
discards the exit code (`runner || true`), a test that prints a fake summary
line, a config change that hides the summary, and anything done before the
first eval, including a test that prints a score line from the start.

Adding a runner is a recogniser in `scanLine` and a row in
`src/eval_tally_tests.zig`. Revisit if a runner prints a summary the
recognisers misread as zero or as a smaller count. The fix is the
recogniser, not the gate.

Evidence: `src/agent_eval_tests.zig` ("ADR 0391"), `src/eval_tally_tests.zig`,
the tests in `src/eval_score.zig`, and the tier 2 case
`eval-green-over-smaller-suite-refused`.
