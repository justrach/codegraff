# 0383. Swarm cap lifetime, collection roll-up and worktree merge-back

Status: accepted 2026-12-02

## Context

ADR 0380 made `/swarm` a per-turn brief with a live-agent cap. An audit of
how a swarm actually runs found that the cap and the brief did not hold up
past the launch:

- `slash_turns.expand` re-armed the cap on every line it saw. The idle wake
  that reports a parked worker (`[agent N completed] …`, synthesised by
  `subagent_interactive.takeWake` on both surfaces), an ACP `&` side request
  and an `@agent` steer all went through it and disarmed the cap mid-swarm.
- A scalar `after_first` launch passes the admission gate with zero live
  agents (its wait frees a source slot), and registration only rechecked the
  global cap of eight, so a dependent launch against already-finished sources
  could pass the swarm's N.
- A batch refused for stray running agents told the root to merge its
  pieces, though the batch itself fit.
- `agent_output(ids)` returned the reports one after another with no
  outcome line, and a report header carried an id but not the piece it was.
- Worktree children were never told to commit. A kept dirty tree's branch
  tip equals its base, so "merge each kept branch" merged nothing.
- The brief sent every goal with a dependency to solo work, repeated shared
  constraints in every prompt, did not bound edits to the goal, and gave no
  retry rule.

## Decision

- **Cap lifetime.** A `/swarm` line always arms its cap. Any other line ends
  the cap only when it is a genuine new user turn (`slash_turns.userTurn`):
  not an idle wake (`subagent_interactive.line_notice`, set by the line REPL
  and ACP wake paths alike), not a `&` side request, not an `@agent` steer,
  and not the line REPL's queued follow-up typed during the previous turn
  (it continues that turn, as an ACP mid-turn steer does). A wake never
  expands, so slash text inside peer mail cannot arm a swarm. `--json` applies
  the same rule to its `user` requests.
- **One cap per process.** The cap stays a process-global value: a
  `graff acp` process serves one root and one turn at a time, and the line
  REPL has one root. If one process ever hosts concurrent roots, the cap must
  move onto the root.
- **Counting the consumer.** Registration rechecks the swarm cap as well as
  the global one, so a dependent launch is counted when it registers. A
  batch's `then_first` consumer is not counted up front: it registers only
  after a source has finished, so a batch of N plus its consumer peaks at N.
- **Refusals name the live count.** A batch refusal says how many agents are
  still running and how many may launch now; only a batch that alone passes
  N is told to merge pieces. The scalar refusal names the running count too.
- **Collection roll-up.** `agent_output(ids)` leads with one line
  (`agent_output: 3 completed, 1 failed (ids 4), 1 running (ids 5)`) and ends
  with a compact table: id, task label, state (a failure says whether retry
  is safe, from the failure class), duration, tool calls, context tokens, and
  the kept worktree with its state. Two kept trees that changed the same path
  get an `overlap:` line (at most twelve, then a count). `is_error` keeps its
  meaning: every listed agent failed. Every `agent_output` header carries
  ` task: <label>` after the bracket; the bracket stays a prefix because
  SDKs match `[agent N: running]`.
- **Merge-back.** The fixed worktree note (ADR 0372; still free of counts,
  ids and paths) tells the child to commit its changes on its branch before
  the final report and never push. The kept-tree and failed-tree lines say
  whether the tree is committed, uncommitted only (commit there before
  merging), or both, and list the changed paths against the commit the tree
  was cut from (`git diff --name-only <base>` plus untracked entries, sorted,
  at most twelve named).
- **Empty reports.** A child whose final answer is empty gets the same
  capped, marked evidence a failed child gets (earlier text and tool output),
  instead of only "subagent finished without a report".
- **Brief.** The brief now says: swarm the independent wave and do dependent
  steps after collecting it (`then_first` starts one dependent worker from the
  first result); put shared constraints once in the batch's `context`,
  `scope` and `deliverable`; nobody edits outside the goal; children commit
  and the root merges each kept branch; the collect call waits for all; and
  relaunch only failed pieces whose report says retry is likely safe, one
  scalar call each, after checking any kept tree. It is 1697 bytes at N=6,
  down from 1705, and a test holds it at or under the old size.
- **Trace and `--json`.** Arming records `swarm agents=N requested=M` in the
  trace. A `--json` swarm request emits
  `{"type":"swarm","agents":N,"requested":M,"text":…}` as its turn starts,
  so a clamped N is visible there as it is on the REPL and ACP notice. It is
  not a control acknowledgement and not a terminal event: the turn's own
  `turn` event ends the request, so `graff serve` keeps streaming past it.
- **Not changed: `wait_ms`.** `agent_output` keeps ADR 0010: a positive
  `wait_ms` waits for completion, up to ten hours, and is not a deadline.
  Honouring it as a timeout would bring back the measured poll loop that ADR
  avoided. A stalled child is bounded by its own stream stall handling, and
  Esc or a follow-up ends the root's wait. The brief no longer implies a
  timeout.
- **Per-task options.** A `tasks` entry may set its own `agent`,
  `isolation`, `effort` and `tier` (strings), which override the batch's for
  that member; model, fork, retention and the rest stay batch-wide. This
  takes up ADR 0380's revisit clause: read-only reviewers and writers can
  share one batch, each with the persona and isolation it needs. Plan mode
  checks each member's resolved isolation. The swarm brief tells read-only
  tasks to set a read-only persona themselves.
- Fan-out stays one level deep: children cannot launch a batch or a scalar
  spawn (`subagent_spawn.refuse`, `subagent_batch.exec`), and a child's task
  text never goes through `slash_turns`, so it cannot start a swarm.

## Consequences

A wake turn of a parked swarm still runs under the swarm's N, and the user's
next own prompt lifts it. Each kept worktree costs three more `git` calls at
the end of the child. Overlap detection covers worktree children only:
`shared_cwd` children have no per-child tree, and recording edited paths per
agent would touch every edit tool, so it is left out. Overlaps are found
among the twelve paths a kept-tree line names. A per-task `tier` can seat a
member on a different model than its `then_first` consumer; that handoff
then stops with its existing "same model and credential route" message.

## Addendum: batch admission and shared-checkout writes

- Before launching any member, a finite model-call budget must have two
  calls per member (including a `then_first` consumer) plus two for the
  root. This checks headroom at admission; it does not prepay model calls.
- A shared-checkout worker records up to 64 distinct paths modified by
  `edit_file` or `write_file`. Joined reports compare those paths and use
  the same twelve-line overlap limit as kept trees. Reads and shell writes
  do not enter this list.
- Every `then_first` source must resolve to the consumer's model and
  credential route before dispatch. A mismatch names the source and how
  to align it; the handoff still checks the actual route at runtime.
