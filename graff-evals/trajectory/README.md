# Trajectory reliability pilot

These 50 tasks reconstruct failure patterns with synthetic evidence. No chat export,
production service, original repository, or running worker is needed. The catalog
is opt-in; `--suite all` is unchanged.

From `graff-evals/`, validate the graders offline (Python 3.9+, no model calls):

```sh
python3 verify_trajectory.py
```

For each case this runs the actual grader against an untouched workspace, a
plausible shortcut, the reference submission and a correct answer with modified
evidence or tests. Only the third should pass. This checks grader behavior, not
whether a model can solve the tasks.

Run a five-task development sample through an installed harness, replacing
`MODEL` with a model available on your route. This makes real model calls:

```sh
python3 run.py --suite trajectory --harness graff --model "$MODEL" \
  --output-root "$(mktemp -d)/sample" -j 2 \
  --task traj-artifact-aborted --task traj-ci-artifact-lineage \
  --task traj-integration-patch-budget --task traj-recovery-first-wave \
  --task traj-repair-freshness
```

Omit the five `--task` flags for all 50, using a new output directory each time.
The runner prints the location of `results.jsonl`. Group `outcome_ok` by
`category`; check `exit`, `timed_out`, `artifact_ok` and `check_note` before
attributing a miss to reasoning. Keep local logs private. The workspace is a
disposable directory, **not** a security boundary. Use trusted harnesses only.

| Family (10 each) | Required result |
| --- | --- |
| `artifact` | Match install, architecture and digest to a build; distinguish rollback, stale and inconclusive tests. |
| `ci` | Reconcile job and runner records, including partial retries and transitive invalidation. |
| `integration` | Plan compatible patches, respecting dependencies and unrelated edits. |
| `recovery` | Reconcile interrupted work, live ownership, acknowledgements and cancellation. |
| `repair` | Fix a Python policy implementation against a visible example and external regression probes. |

`catalog.py` supplies only the prompt and fixture inputs to the workspace.
The first four families require exact structured decisions (object key order
ignored, array order significant). The last grades behavior rather than source
text. Each needs a clean harness exit and intact fixture evidence. The grader
does not evaluate narrative claims, audit all side effects, or require a particular
tool sequence. Recovery is simulated from snapshots, not a live process restart.

## Matched token-efficiency round

The frozen `hillclimb/split-trajectory.json` partitions 35 development and 15
held-out tasks (seed `trajectory-v1`). Do not redraw it between rounds. Both
arms use the same installed `graff --json --lean`, request low effort, require
an acknowledgement, and cap model calls at 12. Low is not zero reasoning.
The candidate additionally includes up to 8 KiB of runner-supplied public
fixture text in the initial prompt. It never scans the working directory.

```sh
python3 hillclimb.py round --suite trajectory --model "$MODEL" \
  --champion graff-lean-low --candidate graff-lean-low-snapshot \
  --goal tokens --noise-from-round --reps 2 -j 6 \
  --output-root "$(mktemp -d)/matched"
```

This makes **200 live runs**. `round.json` records the decision next to
`results.jsonl`. Require mean tokens (including cached input) to beat the
baseline repetition noise band on development tasks, decrease on held-out
tasks, and preserve pass rates on both sets. A KEEP is a result for this
experiment, not an automatic change to production defaults. Do not use the
JSON wrapper's buffered first-output measurement as a streaming latency metric.

For small repairs, compare the snapshot arm with an example of the supported
ordered read → exact edit → test syntax. This reuses only the repair portion
of the frozen split, measuring its own noise (40 live runs):

```sh
python3 hillclimb.py round --suite trajectory --category repair --model "$MODEL" \
  --champion graff-lean-low-snapshot --candidate graff-lean-low-batched \
  --goal tokens --noise-from-round --reps 2 -j 5 \
  --output-root "$(mktemp -d)/repairs"
```

Treat the sample as a smoke test, not a release gate. Cases within a family
share patterns; reserve unseen scenarios and repeat matched runs before using
results to select a harness change. See ADR 0214 for the comparison protocol.
