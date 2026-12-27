# 0426. Overlap MCP startup with boot and recognize v2 prompt retries

Status: accepted. Updates [0221](0221-chatgpt-new-sign-in.md) and the
[0206](0206-acp-v2-preview-behind-a-gate.md) preview contract.

## First model request

The first request gives a cached MCP server a chance to join before sending
the tool catalog. Starting that timer when the user presses Send charged the
whole restore window again after boot, ACP setup and time spent composing.
Count from each deferred start's enqueue time instead. Cap the wait at the
largest outstanding remainder at entry. A late handshake still joins a later
request; the connection is never cancelled or duplicated. This is shared by
all model routes and frontends. It does not initiate speculative network work.

## ACP preview

A v2 client may not know whether its prompt was inserted if the transport
failed. A retry must not spend another model call. In the CLI, a non-null
`idempotencyKey` names one insertion per session. Compute the message ID from
the session and key, and claim it by exclusively creating an empty marker in
the session's private ACP directory before acknowledging. No prompt text or
raw key is written there. On completion only the stop reason is saved.
A duplicate returns the same ID without another user message or turn;
`_meta["graff/turnOutcome"]` carries the recorded stop reason or `_unknown`
when the marker has no complete result. An active retry can read the current ID while
the inbox holds the steer target; other keyed submissions wait in order.
The independent Graff lifecycle receipt protocol retains its own ID rules.

This costs one directory entry per keyed insertion, retained with the session.
It records insertion, not successful execution: a crash after insertion does
not authorize repeating a tool. A post-insertion failure ends in the draft's
standard idle `error` state with a JSON-RPC error, preserving recovery metadata.
The preview gate and v1 completion contract do not change.
