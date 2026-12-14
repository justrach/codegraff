# 0410. Address live turns and persist client input before acknowledging it

Status: accepted

## Context

A quiet transport, compaction, approval, retry and an idle worker can all look
like silence. A client reconnecting after a lost acknowledgement cannot tell
whether another identical line is a retry or a second intentional message.
Checking the last line of history also fails after compaction or restart.

## Decision

Use a session-scoped client message ID, a distinct random turn ID and ordered
phase updates for opted-in text prompts. Bind observation to the root executing
the turn; never infer phase from rendered output. Keep the existing ACP reply
shapes. Reject stale targets rather than silently converting a steer into a new
turn. Keep provider retry policy and send budgets independent of observations.

Record acceptance in a private, atomic session journal before acknowledging.
Serialize live admission and progress with the inbox output lock. On completion,
join the pump, checkpoint history synchronously, and publish a single terminal
snapshot for the batch. Answered entries retain a digest rather than prompt
text. A replay of an ID and its text only acknowledges the receipt. Reusing an
ID with different text is an error. Never discard IDs to make space.

## Consequences

This costs local synchronous writes for opted-in users. It deduplicates local
admission, not remote execution: a crash can separate a local checkpoint from
an external action. Orphaned entries are interrupted or uncertain; clients can
inspect pending text and choose a new action. Neither status nor resume replays
work. See [client contract](../acp-compatibility.md#opt-in-turn-lifecycle) and
[offline replay](../../scripts/test-acp-lifecycle.py).
