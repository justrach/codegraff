# 0380. `/swarm` is a per-turn brief on the subagent batch, with a turn cap

Status: accepted 2026-12-01

## Context

Users want to state a goal and have the root split it across a batch of
subagents that run at the same time, then get one checked, integrated
result. Graff already has every mechanical piece: the `subagent` tool's
`tasks` array launches 2–8 background workers in one call
(`subagent_batch.zig`), `agent_output` joins them, children are capped at
eight live (`subagent_spawn.max_live`), fan-out children default to their own
worktrees, read-only personas and informational briefs run read-only
(ADR 0372), and reports arrive framed as unverified (ADR 0372). What was
missing was a way to ask for that shape on purpose, and a bound the user sets.

The root prompt has a hard byte envelope, so swarm guidance cannot live in
the base prompt. A second orchestration engine would duplicate the batch,
its budgets and its approval gates.

## Decision

- `/swarm [-n N] <goal>` is a turn, like `/issue`: the line expands
  (`slash_turns.expand`, shared by the line REPL and ACP) into the goal
  followed by a `[harness note: swarm turn …]` brief. The brief tells the
  root to split first and fall back to doing the work itself when the goal
  does not split into two or more independent pieces; to launch all pieces
  in ONE `subagent` call with a `tasks` array of at most N; to make each
  task self-contained (owned files, what not to touch, its check, its report
  shape); to keep writers on disjoint files (`shared_cwd`) or in worktrees it
  then merges; to mark read-only pieces; to collect with one `agent_output`
  call; to treat reports as unverified and check the diff and tests; and to
  end with one line per agent.
- N defaults to 6 and is clamped to 2..8: two is the batch minimum and
  eight is both the batch width and the live-agent cap. `-n`, `-nN`,
  `-n=N`, `--agents N` and `--agents=N` are accepted; anything else is a
  usage error, as is a bare `/swarm`, which prints usage and the limits.
- The cap is mechanical for the turn, not only advice. Reading a turn's
  input arms `swarm_cmd`'s cap (every turn re-arms it, so it cannot outlive
  its swarm). While armed, `subagent_spawn.refuse` refuses a spawn once N
  agents are live, and `subagent_batch.exec` refuses a batch that would pass
  N whole, before any member starts.
- The swarm turn preloads the folded `subagent` and `agent_output` schemas,
  so the root sees the `tasks` shape without a load round trip.
- A swarm turn stays on the root seat: the orchestrator's baton handoff
  skips a turn whose user text carries the swarm marker, because the root is
  the one that fans out and integrates.
- Surfaces: the line REPL and ACP run the same expansion; ACP advertises
  `/swarm` from the shared catalog with its usage hint and shows a notice
  line; `--json` takes `{"type":"swarm","text":"<goal>","agents":N}`, the
  `review` request's pattern. Progress is the existing child cards and
  `/workers`; nothing new is drawn.
- Nothing about approval or budgets changes: declined calls are not
  rerouted, `--max-model-calls` and the per-turn tool ceiling bind every
  member, and children keep their allowlist gate.

## Consequences

A swarm costs one brief per turn and one catalog append when the launch
tools were not loaded yet. The model can still decide a goal is not worth a
swarm; that is intended. Mixed read-only and writing pieces share one
batch's persona and isolation, so in a shared tree read-only pieces rely
on their prompt (informational briefs run read-only there). Revisit if the
batch grows per-task personas or isolation, or if the live cap changes.
