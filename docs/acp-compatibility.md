# ACP compatibility

Graff implements ACP wire protocol **v1**. The upstream repository identifies
v1 as stable. The v2 draft is available as a preview: a client that sends
`protocolVersion` 2 or higher to a graff started with `GRAFF_ACP_V2=1` gets the
v2 shapes (ADR 0206); every other connection gets v1, unchanged.
Protocol versions are negotiated through `initialize.protocolVersion`, not
inferred from SDK package versions.

References:

- [Upstream versioning](https://github.com/agentclientprotocol/agent-client-protocol#versioning)
- [Stable v1 schema](https://github.com/agentclientprotocol/agent-client-protocol/blob/main/schema/v1/schema.json)
- [Protocol documentation](https://agentclientprotocol.com/protocol/overview)
- [DeepWiki overview](https://deepwiki.com/agentclientprotocol/agent-client-protocol)

The upstream schema is authoritative when a secondary explanation differs.
Optional capabilities must be negotiated; supporting ACP does not mean every
optional feature or draft extension is enabled.

## Opt-in turn lifecycle

For a plain-text `session/prompt` on an active durable session, send
`params._meta["graff/lifecycle"] = true` or supply `params.clientUserMessageId`
(a nonempty string up to 1024 bytes). Use a fresh ID per intentional message,
even if the words repeat; reuse the ID only to retry the same delivery.
Without a supplied ID the worker generates one. Legacy turns send no extra
events. Commands, room posts, side requests and attachments use ordinary ACP.

- `graff/turn` carries `sessionId`, `turnId`, increasing per-turn `seq` and
  `phase`. Phases include `preparing`, `compacting`, `requesting`, `streaming`,
  `tool`, `approval`, `steering`, `retrying`, `offline`, and `settling`.
  Retry events add `reason`, `attempt` (failed attempt, starting at one),
  `limit`, `delayMs` and `willRetry`. These are progress, not answer text.
  Terminal phases are `completed`, `cancelled`, `yielded`, `failed` and
  `recoverable`. Keep using the standard ACP reply or v2 idle as the wire
  boundary; a terminal phase is not an instruction to send another prompt.
- For a live update, use `expectedTurnId` on `session/prompt` or explicit
  `_session/steering`. A stale or unavailable target and a conflicting message
  ID fail with `-32602`. In queue mode use explicit steering for Send now, or
  omit the target on a normal prompt to wait for the next turn.
- `graff/receipt` carries `sessionId`, `turnId`, `messageId` and `state`.
  `queued` records acceptance, `submitted` means local request admission or
  incorporation of a steer into history, and `answered` follows a successful
  checkpoint. None proves remote execution. Duplicate delivery acknowledges
  without re-running; ACP v2 uses the admitted ID in the insertion reply.
- Request `graff/status` with `{sessionId}` during execution or after load for
  `{turnId, phase, seq, retry, receipts}` of the latest tracked turn and the
  session's receipts. `retry` is populated during backoff. A process lost
  before settlement reports `recoverable`; `interrupted` or `uncertain`
  receipts can be inspected with `includePendingText: true`. Check saved history
  and tool effects before explicitly continuing with a new ID. There is no
  automatic retry on load. The private journal is capped at 8192 entries or
  8 MiB of receipts per session; admission fails rather than evicting accepted IDs.
- `graff/progress` is a snapshot roughly every three seconds during a live
  tracked turn. Its `seq` references the current phase; it does not advance it.
  `graff/status` also returns `progress` while live. Inspect `elapsedMs`,
  `phaseMs`, `idleMs`, `retryRemainingMs`, `attemptsLeft` and `action`.
  `state` distinguishes `active`, `awaiting_input`, `backoff`, `offline`,
  `quiet_tool` and `stalled` (30 s without progress, excluding scheduled waits).
  Nothing retries because of a heartbeat. `canSteer` describes normal follow-up
  routing, not permission to interrupt a tool. A nonzero `compactSteerRoom`
  means preflight can yield to a fitting follow-up. Foreground commands that
  support backgrounding can yield on a follow-up; cancellation remains explicit.
  `contextTokens`, `windowTokens` and `compactAt` are sampled on the turn thread.
  Terminal `graff/turn` also reports final context, `reclaimedBytes` from local
  pruning, `compactedTokens` and `toolTokens` (estimated changes, not billing).
- Live tracked progress includes `work`: observed `reads`, `edits`, `commands`,
  `failures`, `cancelled`, `background`, `retries` and `recovery`. Background
  counts launches, not completions. `resumed` means a reply returned after a
  retry, not that external work succeeded. The final `graff/turn` carries a
  `report` with `work`, `elapsedMs`, `verification`, `eval`, `freshness` and
  `openItems`. These counts are not a durable checkpoint. Running child updates
  may include `elapsedMs` and `toolCalls` in `_meta["graff/subagent"]`.
- Where a compaction threshold is known, `usage_update` adds
  `_meta["codegraff/context"]`: `usedEstimated`, `remainingTokens`, `compactAt`,
  `headroomTokens`, `savingsScope` (`connection`) and `compactedTokensEstimated`.
  Headroom is the distance to compaction, not the whole unused window.
  `repeatedReadBytes` is part of `reclaimedBytes` in `_meta["codegraff/savings"]`;
  do not add the two or deduct either from the live token estimate.
- After `session/load`, inspect `graff/status` before continuing. `checkpoint`
  includes `ageMs`, `resultsSaved`, `unconfirmed`, `possibleEffects` and up to
  64 `recent` records with `tool`, `readOnly`, and `state` (`unconfirmed`,
  `result_saved`, `failed`, `not_started`, `cancelled`, `background`). Counts
  cover all batches in the latest tracked turn. A saved result does not prove
  success. Review the saved history and actual changes, not just the counters.
- When `canResume`, send a **new** `session/prompt` with `resumeFromTurnId`
  matching `turnId`, a fresh `clientUserMessageId` and an explicit continuation.
  No previous prompt or tool is automatically submitted. Check interrupted
  receipt text separately; a crash can precede its insertion in saved history.
  `ReviewRequired` means resolve possible effects first; `StaleTurn` means the
  checkpoint is no longer eligible. When `canDiscard`, `graff/discard` with
  `{sessionId, expectedTurnId}` dismisses recovery and scrubs that turn's pending
  receipt text while retaining ID digests. It does not undo changes or erase
  conversation history. These controls are for idle sessions only.

In the interactive line REPL, `/checkpoint on` enables tracking, `/checkpoint`
inspects the current session, `/checkpoint discard TURN_ID` dismisses recovery,
and `/checkpoint off` stops new tracking. After reviewing a checkpoint, enter
an explicit new instruction to continue. No commands are replayed on load.

## Release contract

| Surface | Behavior and scope | Regression coverage |
| --- | --- | --- |
| Initialization | Return protocol version 1 and explicit capabilities. Clients must reject a version they cannot speak. | `src/acp_protocol.zig`, `scripts/test-acp-startup.py`, `sdk/ts/acp.test.ts` |
| Authentication | Credential-free initialization is available. Operations requiring a live agent remain authentication-gated. | `scripts/test-acp-preauth.py` |
| Sessions | Create a session in its selected workspace. A live process owns one session; duplicate creation cannot replace its history. Load is advertised only when the live implementation can replay saved history; a replayed tool call carries the live row's title, kind, locations, `rawInput` and `diff` content, and a successful edit keeps its diff. The live CLI also advertises `sessionCapabilities.list`, `resume` and `close` (ADR 0382): `session/list` returns the saves `session/load` accepts from the requested `cwd`, newest first, with `title`, `updatedAt` and an opaque `nextCursor` (pages of 100); `session/resume` restores a save without replay; `session/close` saves and deactivates the session (a running turn is cancelled first), after which requests naming it get `-32002` and only load/resume reopen it. Closing an inactive session succeeds. | `scripts/test-acp-session-load.py`, `scripts/test-acp-released-fixes.py`, `scripts/test-acp-conformance.py` |
| JSON-RPC errors | A line that is not JSON gets `-32700` with `id: null`; a batch, a scalar, or an object with no `method`, `result` or `error` gets `-32600` (with its `id` when it had one). A response to one of graff's own requests is never answered. A session-scoped request naming a session that is not active gets `-32002` with `data.sessionId`; malformed parameters get `-32602`. Batches are not supported. | `src/acp_protocol.zig`, `scripts/test-acp-conformance.py`, ADR 0382 |
| Workspace and worktrees | `session/new` and `session/load` adopt the client's absolute `cwd`; naming the checkout that owns a `-w` or auto-isolated tree keeps that tree. Replies carry `_meta["graff/worktree"]` (`name`, `path`, `branch`, `base`, `baseSha`, `root`, `generated`, or `null` in a main checkout). A workspace switch emits `session_info_update` with the same `_meta` plus `graff/cwd`, right after the `workspace` tool result (before the next call), or before the reply for `/workspace use`. | `scripts/test-acp-workspace.py`, `src/acp_workspace.zig`, ADR 0202 |
| Prompt lifecycle | Stream session-scoped updates and return the terminal stop reason. Cancellation interrupts the active turn and cannot grant a pending permission. A cancelled reply is saved as the text it streamed followed by the cancel marker, as on the line REPL, so the next turn and `session/load` see what the client showed. A turn that ends on a stalled or dropped stream answers with a sentence saying so, not the error name. | `scripts/test-acp-failure.py`, `scripts/test-acp-permissions.py`, `scripts/test-acp-conformance.py` |
| Slash commands | `available_commands_update` lists the REPL command catalog. Each command's `input.hint` carries only its arguments (`/swarm` hints `[-n N] <goal>`). | `src/acp_protocol.zig` |
| Tool calls | Preserve call identity, status and terminal results. A `tool_call` (and a permission request's `toolCall`) carries the tool's `name`. Tool-like prose is not execution evidence. | `src/acp_stream.zig`, `src/agent_steps_tests.zig` |
| Questions (`ask_user`) | A client that advertises `clientCapabilities.elicitation.form` gets a standard `elicitation/create` form request (one required `answer` string, an `enum` when the model offered choices); `accept` returns the answer, `decline`/`cancel` end the question. A client that opts in with `_meta["graff/askUser"]` gets graff's `gui_ask_user` and answers with `session/answer`. Any other client cannot show the question, so `ask_user` returns at once and tells the model to assume or ask in its reply; it never waits on a client that cannot answer. | `scripts/test-acp-ask-user.py`, `src/acp_elicit.zig` |
| Permissions | Send the advertised choices to the active client and await its response. Clients must honor an explicit rejection or cancellation; automatic approval is a separate user setting. | `scripts/test-acp-permissions.py` |
| Effort configuration | Expose supported `thought_level` values in session configuration. Validate setters, return the full option list, and emit `config_option_update` when agent-originated changes alter that state. | `scripts/test-acp-effort-config.py`, `src/acp_config.zig` |
| Configuration timing | Client changes arriving during a prompt are queued for after that turn. An effort-tool result applies on the owning agent thread before the next model request; clients refresh the affected session's controls. | `src/acp_idle.zig`, `src/jev_effort_state.zig` |
| Content | Text, resource links and supported embedded text resources are accepted. `image` blocks (`data` + `mimeType`) are accepted and advertised (`promptCapabilities.image`); they reach the next model request when the model accepts images and are skipped otherwise, the same as `@[path]` attachments. Audio is advertised as false. | `src/acp_protocol.zig`, `src/acp_images.zig`, `scripts/test-acp-images.py` |
| Client filesystem and terminals | These are optional negotiated ACP facilities, not a requirement that local harness tools be replaced by client tools. The local tool implementation does not imply support for every client-side method. | Capability negotiation and the upstream v1 schema |
| Context meter | Standard `usage_update` (stable in ACP v1): `used` tokens in context and the model's `size`, plus `cost` `{amount, currency: "USD"}` only when every call so far was priced. Sent after tool steps whenever the count moved (so it drops visibly after compaction) and at the end of each prompt turn. | `src/acp_context_meter.zig`, `src/acp_engine_test.zig` |
| Usage | Connection usage is a namespaced extension. It preserves unknown totals and is not a standard ACP v1 billing contract. | `scripts/test-acp-usage.py`, ADR 0182 |
| Subagents | Default: a top-level subagent streams its work onto the parent tool call as standard `tool_call_update` content (a rolling log of its tool calls, failures and message tail), with no `status` change, a tool title containing the resolved worker model, and `_meta["graff/subagent"]` = `{sessionId, name, state, provider, model}`; `GRAFF_ACP_SUBAGENT_PROGRESS=0` disables it. Opt-in preview: the proposed child-session stream (client `subagents` capability plus `GRAFF_ACP_DRAFT_SUBAGENTS=1`) replaces it for foreground children. A client that sends `clientCapabilities._meta["graff/backgroundSubagents"] = true` gets `graff/subagent_event` notifications for detached children: `{parentSessionId, subagentSessionId, parentToolCallId, seq, event}`, where `event` is `spawn`, `update`, then `terminal` `{type, state}`. A child that ends `failed` or `cancelled` says why on its terminal frame: `reason` (one line, at most 280 bytes, control bytes removed and credentials redacted; the cause and `[<class> failure, N attempts]` bracket of the parent's failed result) and `failureKind` (`quota`, `transport`, `model`, `invalid`, `auth`, `budget_exhausted`, `cancelled`, `synthesis_limit` or `unknown`; omitted for an empty report). They sit in the last progress row's `_meta["graff/subagent"]`, in the draft terminal `subagent_update`'s `_meta["graff/subagent"]`, and beside `state` in the background `terminal` event. For a detached child this is the only place the cause reaches the client. A completed child's frames carry neither. Detached workers also keep `graff/agents` inspection. Child history is not yet replayed on `session/load`. | `scripts/test-acp-subagent-update.py`, `scripts/test-acp-background-subagent.py`, `src/acp_subagent_reason_tests.zig`, ADR 0194, ADR 0196, ADR 0205, ADR 0358 |
| Session-changing commands | `/resume SOURCE` (and `--branch DEST`) moves the live session onto another save while the connection keeps its session ID. The `session/prompt` result then carries `_meta["graff/durableSessionId"]`: the save the session now writes. A host that restores sessions should keep that ID and pass it to `session/load` after a restart; the old ID may name no save, or a save from before the switch. v1 only. | `scripts/test-acp-resume-identity.py`, `src/acp_engine.zig` (#1529) |
| Resent prompts | `session/prompt` may carry a client message id as `messageId` or `_meta["graff/messageId"]`. Resending a prompt this process already finished for that session answers with the first turn's `stopReason` instead of starting another turn; a failed turn is not recorded, so its resend runs. The last 32 ids are kept in memory. `graff serve` and remote control take the same id as `message_id` on the request body and replay the first request's events. | `src/resend.zig`, `scripts/test-serve-resume.py` |
| Saved views | A completed `tool_call_update` whose result saved a `render_html` page or an MCP Apps result also carries `_meta["graff/view"]` = `{kind: "html" \| "mcp_app", id, path}`. `id` is the 32-hex snapshot name under `.graff/views` or `.graff/mcp-apps`; resolve by id and treat `path` as informational. The `[Rendered view](…)` / `[MCP app](…)` text link stays in the content. Replayed on `session/load`. | `scripts/test-acp-view-meta.py`, `src/acp_view_meta.zig` |
| Compaction | When the root agent compacts (automatically, `/compact`, or server-side), graff sends `compaction_update` `{compactionId, status}`: `in_progress`, then one of `completed` (a local summary rides `summary` as a text block), `failed` (with `error`) or `cancelled`. A provider that compacted in-stream gets one `completed`. ACP v1 marks this unstable, so it is sent only to clients that advertise `clientCapabilities.session.compaction`; ACP v2 clients always get it. | `src/acp_compaction.zig`, `scripts/test-acp-compaction.py` |
| Client profiles | A client whose `clientInfo.name` starts with `t3-code` gets the T3 Code profile: a slash command is the first prompt block, the session `cwd` is never swapped for an auto-isolated tree, a `model`-category config option lists reachable models (`<provider>/<model>`), and `/model` and `/yolo` are not advertised. | `src/acp_t3_tests.zig`, ADR 0278 |
| Transport | ACP uses JSON-RPC over stdio. HTTP/2 checks exercise the model request transport behind ACP; they do not redefine ACP as an HTTP/2 protocol. | `scripts/test-acp-http2.py`, `scripts/test-acp-http2-retry.py` |

## ACP v2 preview (`GRAFF_ACP_V2=1`)

| Surface | v2 behavior | Coverage |
| --- | --- | --- |
| Initialization | `protocolVersion: 2`, `info`, and object-marker `capabilities.session` (`prompt.image`/`embeddedContext`, `mcp.stdio`/`http`); graff extensions in `capabilities._meta`. `authMethods` uses `methodId`, and the terminal login is listed only when the client sends `capabilities.auth.terminal`. | `src/acp_v2.zig`, `scripts/test-acp-v2.py` |
| Prompt lifecycle | `session/prompt` is answered with `{messageId}` once the user message is inserted, before the turn runs. Then `user_message` (same ID), `state_update` `running`, the turn's updates, and `state_update` `idle` with `stopReason`. A turn that fails after acceptance idles with `stopReason: "error"`, a JSON-RPC `error` and `_meta["graff/error"]`. Agent-started turns (peer mail) use the same updates with no request. | `src/acp_v2_prompt.zig`, `scripts/test-acp-v2.py` |
| Prompt retries | In the CLI, send an optional `idempotencyKey` (1–255 characters) on `session/prompt`. A recorded retry in the same session returns the original `messageId`, including after resume, without another model call. Use a new key for a new submission. Don't combine with Graff's receipt IDs. Omitted or null means unkeyed. | `src/acp_v2_prompt.zig`, `scripts/test-acp-v2.py` |
| Messages | Every chunk has a `messageId`. A new ID starts when output switches between thought and text or after a tool event, so later text never appends above an earlier tool row. | `src/acp_v2.zig` |
| Tool calls | No `tool_call`: the first `tool_call_update` for an ID creates the row. Child tools and text are scoped to the child's session, not appended to the parent tool row. | `src/acp_stream.zig`, `src/acp_child_stream.zig` |
| Live subagents | A parent `subagent_update` announces each direct worker before its own updates. Delegation, delivered feedback, accepted early findings and successful reports use `session_message` on both sessions, with linked message IDs. A first-ready handoff links the producing worker to the consumer and includes only the selected result field. A client can send `session/cancel` for a worker advertising `capabilities.cancel`; that does not cancel the parent or siblings. No v1 `subagents` capability or vendor notification is required. | `scripts/test-acp-v2-workers.py` |
| Background workers | Root `state_update.background` lists detached worker session IDs, including when the root is idle. A terminal child state precedes its removal from the list. An empty list clears the worker display; it does not complete another foreground turn. This integration covers workers, not shell terminals. | `src/acp_v2_activity.zig`, `scripts/test-acp-v2-workers.py` |
| Permissions | `state_update` `requires_action` while a `session/request_permission` is pending, `running` once it is answered. | `src/acp_permission.zig` |
| Usage | `usage_update` `{used, size}` replaces `gui_context_meter`. Graff-only session updates are `_`-prefixed (`_gui_ask_user`). | `src/acp_engine.zig` |
| Sessions | `session/close` cancels any running turn and answers `{}`. `session/resume` restores a saved session without replay, and replays root history only for `replayFrom: {type: "start"}`. A successful replay ends with one root `replay_complete` update before the response; failed or no-replay resumes have no barrier. Every successful resume sends the current foreground state and live background list before the response, after any replay barrier. A fresh process reports idle with no live children; it does not reconstruct child-session histories. | `src/acp_session_load.zig`, `scripts/test-acp-v2.py` |

Not yet: stable message IDs across replay (replayed messages get fresh IDs),
`auth/login` / `auth/logout`, `plan_update`, structured diffs,
terminal updates and replay of child-session history after a
process restart. Live v2 child updates do not change the default v1 wire.

## Client acceptance checklist

A replacement client should be exercised against the release binary for
initialization, new and loaded sessions, prompt streaming, cancellation,
permission allow/reject/cancel, tool completion and effort configuration.
It must scope every response and notification to the correct session, reject
stale updates after a session is replaced, and retain unknown usage as unknown.
A displayed effort control must track `config_option_update`, including changes
that did not originate from a slash command.

These checks describe the supported contract and its regression coverage.
They are not a claim of exhaustive upstream conformance or support for every
optional capability. Release acceptance also requires the client's own build,
packaging and platform tests; protocol compatibility alone does not validate
a desktop distribution.
