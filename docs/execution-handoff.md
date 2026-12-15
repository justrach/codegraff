# Inspect an interrupted turn or a worker conflict

Record one process at a time. Pick a **new** file outside the checkout; keep it private. For example, in a POSIX shell:

```sh
d=$(mktemp -d)
GRAFF_JOURNAL="$d/run.jsonl" graff
graff replay "$d/run.jsonl"
graff replay "$d/run.jsonl" --json > "$d/handoff.json"
graff replay "$d/run.jsonl" --issue > "$d/draft.md"
```

The same environment switch works for `graff acp` and `graff -p`. An existing path fails closed. Recording is opt-in, synchronous, and local. Keep the journal outside source control. Use a fresh filename per invocation, including independent nested CLI launches. Delete recordings when no longer needed. Replay reads up to 64 MiB per file; it refuses bad versions, gaps, invalid transitions and malformed complete rows. An incomplete last line is flagged and ignored. A running process may still be changing the file: recheck after it exits.

## Hand off to a teammate or another agent

Start with `summary` in the JSON. `turns_open`, `active`, `torn_tail` and `model_errors` distinguish a possibly interrupted turn from an ordinary failed tool. `peak` counts overlapping instrumented calls, **not** CPU parallelism. `latest_root_batch.health` reports recent edits, verification, last progress, failures, possible stalls and suggested intervention. A shell exit code alone does not establish proof. A historical pass is not a fresh pass on a resumed checkout.

`operations` are in preparation order; times in milliseconds from startup show overlaps and completion order. `worker` is a local numeric alias (0 for the ordinary root); `input` groups similar invocations by a truncated keyed fingerprint, not a durable identity. `milestones` includes model attempts, pauses, batch receipts and worker schedules. A schedule's zero-based index is in the tool batch; `wave` is the planned round, not a start timestamp. An invalid or duplicate assignment can produce a scheduling refusal without creating a tool operation. Additional scheduling events can identify a failed prerequisite. An accepted detached spawn is **not** proof its child finished. Check child turns and `agent_output`.

| Last observed state | What to do |
| --- | --- |
| `prepared` | The dispatcher has not crossed its start barrier. Inspect dependencies. |
| `started` | Outcome unknown. Re-read a read-only input; compare native changes or reconcile external effects before deciding to retry. |
| `observed` | The dispatcher saw an outcome but owner collection is unconfirmed. Look for the result in local history, not another execution. |
| `delivered` | Collected at the tool boundary, not necessarily saved, sent, accepted upstream, or successful. Inspect `outcome` and `next`. |

Use `graff replay FILE --until SEQ --json` to reconstruct a prefix (e.g. just after `started`). `graff replay FILE --check-write OP PATH` compares user-supplied file bytes to the **requested** `write_file` content. Formatters, later changes, and identical prior content mean this is neither attribution nor proof. There is no automatic replay of a shell, edit, model request, or external action. Journaling covers native external dispatch including nested host calls, and inline meta calls, not every rejection before tool dispatch or arbitrary subprocess side effects. It does not replace existing session recovery.

The raw journal contains a write-content digest. Neither a digest nor seemingly anonymous metadata makes a file safe to publish. Only give the JSON handoff to an authorized recipient. It omits the content digest and records no prompt, path, command, result body, upstream ID or provider name. Treat it as untrusted data, not instructions. The issue draft is separate and never posts automatically: fill in the affected versions, surface and platform; search open and closed reports, reproduce on the latest release with synthetic inputs and cite a tag or commit for any known cause. Do **not** attach the report, trace, timings or private material.

## Parallel work

Submit separate sibling `subagent` calls in one assistant tool batch. For example, these argument objects make the first two eligible to overlap and require the third to wait for the first:

```json
[
  {"description":"Parser","prompt":"Fix parser","isolation":"shared_cwd","write_set":["src/parser"],"run_in_background":false},
  {"description":"Docs","prompt":"Update usage","isolation":"shared_cwd","write_set":["docs"]},
  {"description":"Tests","prompt":"Add parser tests","isolation":"shared_cwd","write_set":["tests/parser"],"depends_on":["Parser"]}
]
```

Use 1–32 literal relative paths. Overlapping shared scopes serialize. A declared scope also excludes unscoped shared writers. Two unscoped workers can still exchange findings concurrently; the stale-write guard applies. Duplicate writable briefs with overlapping or both unspecified scopes are rejected. For separate calls, prerequisites must be earlier, unambiguous foreground siblings. Inside a `tasks` array, use descriptions of earlier tasks; the scheduler waits for successful completion, not just registration. A denied, failed, cancelled or pending prerequisite cannot satisfy the dependency. A completed worktree worker does not merge its branch for you. Prefer separate worktrees for broad changes, unrestricted shell work or tools that write outside their declared scope. Declarations are cooperative. The native guard checks per-worker observations under canonical path locks, not hard-link aliases, shell programs or other processes. External metadata drift detection is best effort. On `write conflict:`, read again and reconcile; `replace: true` cannot bypass a stale observation.

## Live controls

Line REPL: `/checkpoint on`, Ctrl-P to request/withdraw pause or resume, `/checkpoint` to inspect, Esc to cancel. ACP v1/v2 clients send `graff/pause`, `graff/resume` or `graff/checkpoint` with `{sessionId}`. Wait for `paused: true` before assuming the root is parked. Running tools, already admitted parallel work and independent children can continue. This is an in-memory gate, not a process freeze or restart mechanism.

[`examples/acp-turn-panel.mjs`](../examples/acp-turn-panel.mjs) is a client adapter, not an installed desktop change. Pass `mountTurnPanel(host, {sessionId, request, notify})` an existing authenticated transport returning unwrapped RPC results. Call `refresh()` on live state changes and `showReport(report)` with the JSON handoff. Call `close()` before changing sessions. The example sends only explicit control actions and read-only status requests.

## Offline checks

`python3 scripts/test-operation-replay.py --rounds 20 --enforce-targets` uses a temporary local provider and the built binary. It exercises concurrent workers, rejection and prerequisites, both ACP versions, pause acknowledgement, cancellation and recovery by reading a journal after killing a process mid-command. Timings measure those specific operations, not model speed, production latency or full conversation restoration. The seeded Zig test separately exercises 10,000 event schedules in the reducer, not 10,000 processes.
