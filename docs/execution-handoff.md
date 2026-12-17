# Inspect an interrupted turn or a worker conflict

Record one process at a time. Pick a **new** file outside the checkout; keep it private. For example, in a POSIX shell:

```sh
d=$(mktemp -d)
GRAFF_JOURNAL="$d/run.jsonl" graff
graff recover "$d/run.jsonl"
graff replay "$d/run.jsonl"
graff replay "$d/run.jsonl" --json > "$d/handoff.json"
graff replay "$d/run.jsonl" --issue > "$d/draft.md"
```

The same environment switch works for `graff acp` and `graff -p`. An existing path fails closed. Recording is opt-in, synchronous, and local. Keep the journal outside source control. Use a fresh filename per invocation, including independent nested CLI launches. Delete recordings when no longer needed. Replay reads up to 64 MiB per file; it refuses bad versions, gaps, invalid transitions and malformed complete rows. An incomplete last line is flagged and ignored. A running process may still be changing the file: recheck after it exits.

## Continue after an interruption

`graff recover FILE` prints a read-only checklist. With `--json`, `preserve` lists results collected at the tool boundary (including failures); `reconcile` lists unresolved steps, including missing acknowledgements, open worker turns, detached launches and refused dependencies. They can overlap. Collection does not guarantee the result reached a session save. For a native `write_file`, use `graff recover FILE --check-write OP PATH` to compare an explicit file to the requested bytes. A match alone cannot tell who wrote it.

1. Check that the original process is no longer working. Inspect the actual files, jobs and external state for uncertain effects. Keep confirmed work; don't rerun the whole batch.
2. Find the matching session in `/sessions`, then `graff --resume NAME` or load it in ACP. Check the workspace and saved results. The journal deliberately has no session identifier. It cannot restore a lost transcript or merge worktrees.
3. Give a new instruction for the remaining work. If loading the conversation repaired missing tool results, the next request gets a one-time count of interrupted reads and uncertain effects. Loading never runs a tool. Recheck any previous verification.

## Defaults across agents

No journal or extra configuration is required for these behaviors. Use your usual provider and login.

- **Resume:** On the next ordinary human turn after loading a saved session, the terminal or ACP can show one `Session recovery:` notice. It distinguishes interrupted reads from actions with unknown outcomes. It also checks for an existing interrupted local checkpoint without enabling recording. A missing or busy checkpoint is not proof of success. No action is replayed.
- **Project checks:** Without `--eval`, after a successful native edit the agent can receive one `Project checks (not run):` suggestion per turn. It uses nearby manifests for JavaScript/TypeScript (npm, pnpm, Yarn or Bun), Zig, Python (pytest or Ruff), Rust and Go. Unsupported or ambiguous projects may get no suggestion. Discovery never runs scripts, installs dependencies or counts as a pass. Review the project's commands before running them with normal approvals.
- **Workers:** When the root loads the `subagent` schema, Graff can suggest available tiers for mechanical changes, routine coding and harder reviews. On a single-model ladder, leave `tier` unset. Advice does not change routing, override pins or authorize a switch to another account.
- **Tool results:** The agent can distinguish failed tools from successful output on Chat Completions, Responses, Messages and Interactions. Under context pressure, older identical small reads can be folded in eligible cold history. The latest result is retained. Old function results without a local success marker do not qualify for this optimization. The duplicate scan resets on workspace tool switches. A relative path alone never proves a different file version is redundant, even when a slash switch or session restore left no tool call. Previews and truncated output do not replace full reads.

The offline `agent compatibility:` tests exercise both Grok routes, OpenAI Responses, Claude Messages, the Claude Agent tool-result bridge, Gemini Interactions and a Chat Completions provider. They feed synthetic replies through native tools and inspect the next request, not live credentials, subscriptions or third-party executables. A separate agent running outside Graff does not inherit these behaviors.

## Check a route before starting work

```sh
graff doctor --compat
graff doctor --compat --model xai/grok-4.6 --json
graff doctor --compat --model claude-agent
```

This is an **offline report** of the request Graff would build: protocol, tool format, parallel-call option, effort control, final schema method and context limits. It reads the saved selection or, if none exists, lists provider defaults. A bare catalog model can match several providers. Use `provider/model` to select one. Uncatalogued models use the route's fallback estimates. This command does not test a login, call a model, or launch a bridge. `provider_default` means no explicit parallel-call flag; local worker scheduling is separate.

If a Responses endpoint explicitly rejects the parallel-call or reasoning option, Graff can remove that option and rebuild once within the existing attempt budget. It does not switch accounts. Malformed tool inputs receive an error rather than executing as empty calls. Interactions uses the requested schema in final formatting instructions, not a server-enforced grammar. On smaller windows, repeated reads can be folded for smaller net savings near the compaction threshold without touching the latest result.

With `/keepcontext on` (the default), a cross-format model switch can include up to eight recent tool-result excerpts as historical notes, prioritizing edits, errors and checks. These may contain project data despite filtering. Use `/keepcontext off` **before** changing formats to clear history on that switch. For a fresh conversation regardless of format, start a new session. No call is replayed and no excerpt counts as a verification pass.

## Completion and retries

With `--eval`, a plain final without a current pass gets one reminder when budget permits. If proof is still missing, a one-shot run exits unfinished (2). In a fingerprintable Git checkout, completion rechecks the verifier command, HEAD, worktree root, diff and untracked file contents against the pre-eval snapshot. A mismatch or loss of that snapshot requires a new pass. Keep build products ignored; an eval that changes unignored inputs can invalidate itself. This is a bounded check, not a filesystem lock. Ignored inputs are not covered. Without an initial fingerprint, the existing tool-based invalidation rules still apply.

If two distinct single-tool actions fail in exactly the same alternation twice, the engine withholds the next identical proposal and asks for a different step. Proposing either one again immediately stops the loop. A new approach, changed evidence, parallel batches and pending jobs break the sequence. This guard does not rerun commands or trigger speculative repairs.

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
  {"description":"Docs","prompt":"Update usage","isolation":"shared_cwd","write_set":["docs"],"run_in_background":false},
  {"description":"Tests","prompt":"Add parser tests","isolation":"shared_cwd","write_set":["tests/parser"],"depends_on":["Parser"],"run_in_background":false}
]
```

In a parallel batch of foreground workers like this one, `Tests` can start as soon as `Parser` succeeds and capacity is available, even while `Docs` is still running. The journal's planned `wave` is not a barrier. Results stay in call order. Mixed, serial and background batches retain their existing scheduling rules.

Use 1–32 literal relative paths. Overlapping shared scopes serialize. A declared scope also excludes unscoped shared writers. Two unscoped workers can still exchange findings concurrently; the stale-write guard applies. Duplicate writable briefs with overlapping or both unspecified scopes are rejected. For separate calls, prerequisites must be earlier, unambiguous foreground siblings. Inside a `tasks` array, use descriptions of earlier tasks; the scheduler waits for successful completion, not just registration. A denied, failed, cancelled or pending prerequisite cannot satisfy the dependency. A completed worktree worker does not merge its branch for you. Prefer separate worktrees for broad changes, unrestricted shell work or tools that write outside their declared scope. Declarations are cooperative. The native guard checks per-worker observations under canonical path locks, not hard-link aliases, shell programs or other processes. External metadata drift detection is best effort. On `write conflict:`, read again and reconcile; `replace: true` cannot bypass a stale observation.

## Reading a live turn

The line terminal groups successful reads and code lookups. Press Enter at the `↵ raw` hint to inspect results. Writes, commands and errors stay separate. Use `/workers` for worker activity and `/compact-at` or `/usage` for estimated context. **Headroom** is how many tokens remain before automatic compaction; **Window left** is the distance to the full context limit. Process totals are separate from this estimate.

After edits, the receipt shows observed work and the current verification state. `Unverified · … · no eval set` means there is no configured check, not that an edit failed. `Reply resumed` means a response arrived after a retry. If prompted to review effects, inspect `/checkpoint` and the actual changes before retrying.

## Live controls

Line REPL: `/checkpoint on`, Ctrl-P to request/withdraw pause or resume, `/checkpoint` to inspect, Esc to cancel. ACP v1/v2 clients send `graff/pause`, `graff/resume` or `graff/checkpoint` with `{sessionId}`. Wait for `paused: true` before assuming the root is parked. Running tools, already admitted parallel work and independent children can continue. This is an in-memory gate, not a process freeze or restart mechanism.

[`examples/acp-turn-panel.mjs`](../examples/acp-turn-panel.mjs) is a client adapter, not an installed desktop change. Pass `mountTurnPanel(host, {sessionId, request, notify})` an existing authenticated transport returning unwrapped RPC results. Call `refresh()` on live state changes and `showReport(report)` with the JSON handoff. After reconnecting to the same session, call `reconnected(expectedTurnId)` with the tracked turn ID. It reads `graff/status` once, ignores stale replies and leaves control actions disabled until live inspection. It never replays the prompt. Call `close()` before changing sessions. The example sends only explicit control actions and read-only status requests.

## Offline checks

`python3 scripts/test-ready-workers.py` holds an unrelated worker until a dependency chain finishes. `python3 scripts/test-operation-replay.py --rounds 20 --enforce-targets` uses a temporary local provider and the built binary. It exercises concurrent workers, rejection and prerequisites, both ACP versions, pause acknowledgement, cancellation and recovery by reading a journal after killing a process mid-command. Timings measure those specific operations, not model speed, production latency or full conversation restoration. The seeded Zig test separately exercises 10,000 event schedules in the reducer, not 10,000 processes.
