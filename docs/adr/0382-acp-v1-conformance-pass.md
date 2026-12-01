# 0382. ACP v1 conformance pass: JSON-RPC errors, session lifecycle, faithful history

Status: accepted 2026-12-01

## Context

An audit of `graff acp` against the upstream ACP v1 schema (schema 1.35.0,
2026-11-23) found gaps a client could see:

- A line that was not JSON, a batch array, or an object with neither
  `method` nor `result`/`error` was dropped without an answer. A client that
  sent one with an `id` waited forever.
- A request naming a session that is not active got `-32602`. ACP says
  `-32002` (Resource not found) with `data.sessionId`.
- `session/list`, `session/resume` and `session/close` are stable v1 methods.
  graff answered none of them on v1, and a v1 `session/close` still cancelled
  the running turn (the inbox treats close like cancel) before replying
  `-32601`.
- A turn the client cancelled saved only the cancel marker as the assistant
  reply. The line REPL saves the text that had streamed, then the marker, so
  the model's next turn and a `session/load` lost what the user had already
  read on ACP.
- `session/load` replayed every tool call as its bare tool name with kind
  `other`, no input, no locations and no diff, and replaced an edit's diff
  with its one-line result text. The live turn drew the same calls with
  their path or command as title, their kind, locations, `rawInput` and
  `diff` content.
- A turn that ended on a stalled or dropped stream answered with the bare
  error name (`StreamStalled`, `StreamDropped`). The request layer had
  already worded why.
- `available_commands_update` sent each command's full usage line as its
  `input.hint` (`/swarm [-n N] <goal>`), which a client shows after the
  command the user already typed.

## Decision

- **JSON-RPC errors.** `acp_protocol.classify` sorts every incoming line:
  a request or notification is dispatched; a response to one of graff's own
  requests and a blank line are ignored; malformed JSON gets `-32700` with
  `id: null`; any other value (a batch, a scalar, an object without
  `method`, `result` or `error`) gets `-32600` with its `id` when it had one.
  Batches stay unsupported. The pre-auth handler does the same.
- **Unknown sessions.** `session/prompt`, `session/set_config_option`,
  `_session/steering`, a request-form `session/cancel`, and a `session/load`
  or `session/resume` of a save that does not exist answer `-32002` with
  `data: {sessionId}`. Malformed parameters (a missing or invalid ID) keep
  `-32602`. `session/fork` is unchanged.
- **Session lifecycle (v1, live CLI).** `sessionCapabilities` advertises
  `list`, `resume` and `close` beside `fork`; an embed without saves still
  sends `{}`.
  - `session/list` returns the saves `session/load` would accept from the
    requested `cwd` (default: the process cwd), newest first: `sessionId`,
    `cwd`, `title` and `updatedAt` from each save's header, and
    `_meta["graff/parent"]` for a fork. Saves recording another workspace
    are left out. Pages hold 100; `nextCursor` is an opaque offset and a
    cursor that is not one gets `-32602`.
  - `session/resume` is `session/load` without the replay.
  - `session/close` saves the session and makes it inactive: later requests
    naming it get `-32002`, and `session/new` stays refused in that process
    (a new session would reuse the closed one's save). `session/load` or
    `session/resume` reopens it. Closing a session that is not active
    succeeds. The inbox already cancels a running turn on close, so the
    prompt is answered `cancelled` first.
  - v2 keeps its own `session/close` and `session/resume`.
- **Cancelled replies keep their text.** `cancel_source.interruptedText` is
  the one saved row for an interrupted reply (streamed text, a blank line,
  the marker), used by the line REPL and ACP alike.
- **Replay draws live rows.** A saved call with its input (Anthropic
  `tool_use.input`, Chat and Responses `arguments`) replays through the same
  tool view as the live announcement: title, kind, locations, `rawInput`,
  `diff` content and `_meta["graff/toolName"]`. A successful `edit_file` or
  `write_file` result completes with status only, as live, so the diff
  stays. Calls saved without input keep the old minimal row.
- **Tool calls name their tool.** A v1 `tool_call` and a permission
  request's `toolCall` carry the stable `name` field (`read_file`,
  `edit_file`, …) beside the existing `_meta["graff/toolName"]`.
- **Stream failures say why.** A turn ending on `StreamStalled` or
  `StreamDropped` answers with the request layer's message (or a plain
  sentence when there is none) instead of the error name.
- **Command hints carry arguments only.** `input.hint` drops the leading
  command name: `/swarm` hints `[-n N] <goal>`. Every command keeps an
  `input`, since several without a usage line still take arguments.

## Not done

Changes that alter a shape an existing client may rely on, or need a client
change, are recorded rather than made:

- a `plan` update from `todo_write` (Harness already draws the tool row as a
  checklist and would show two);
- `$/cancel_request` for an in-flight or queued prompt;
- refusing requests before `initialize` with `-32600`;
- dropping the non-standard `agentImplementation` root field and the
  unprefixed `_meta.steering` key from the initialize result;
- `max_tokens` and `refusal` stop reasons in place of the current `-32603`;
- an `id`-bearing error for an input line over the 64 MiB limit.

## Consequences

A client that sends a stray line now sees an error instead of silence, can
browse and reopen saves without a vendor method, and reloads a session that
looks like the one it watched. Clients that matched `-32602` for an unknown
session must accept `-32002`; the shipped offline tests and Harness do not
depend on it. Coverage: `src/acp_protocol.zig`, `src/acp_session_list.zig`,
`src/acp_engine_test.zig`, `src/acp_replay.zig`, `src/cancel_source.zig`,
`scripts/test-acp-conformance.py`.
