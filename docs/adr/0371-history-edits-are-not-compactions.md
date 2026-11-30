# 0371. History edits are not compactions, and retiring orchestrator directives never rewrites sent history

Status: accepted 2026-11-30

## Context

`Agent.history_rewrites` was one counter for every in-place change to built
history. Compaction, emergency trim and opaque-state restore bumped it, but so
did two edits that compact nothing: retiring orchestrator phase directives at
the end of a turn (#1908, ADR 0347) and stripping hosted tool-search items off
another Responses route (#1907).

Most readers of the counter mean "a compaction happened":

- the compaction backoff (#1686) holds the next compaction when the history
  was rewritten this step or the one before and the context is still over the
  line;
- claude-agent (ADR 0309) restarts its process with "history was compacted or
  trimmed";
- the pre-compaction note (#391) writes once per compaction generation;
- the run checklist re-carries its pasted copy (#318);
- the playbook treats an un-rewritten history as never compacted.

With the orchestrator at its default (`auto`), every orchestrated turn ended
by removing or rewriting its directive, so every turn looked like a
compaction. The first step over the line in the next turn started a hold
("the last compaction left the context over the line") although no
compaction had run, and the hold lasted until the context grew by a twentieth
of the window. On a 1M window that is a whole compaction threshold's worth of
growth. claude-agent restarted its process every turn.

The edit itself also cost a full re-send. Retirement rewrote messages that
every wire had already sent. The Responses chain could not send a delta.
claude-agent had to replay the history into a fresh process, because Claude
Code cannot edit a conversation it already holds. Every prompt cache missed
from the directive onward. All of this happened once per turn.

## Decision

1. **Two counters, one module (`src/history_gen.zig`).**
   - `history_rewrites` is the compaction generation: compaction, trim, the
     deterministic tool-result prune, or restoring opaque compaction state.
   - `history_edits` counts in-place edits that compact nothing.
   - Writers name their cause with `history_gen.note(self, .compaction | .edit)`.
   - Readers that mean "a compaction happened" keep reading
     `history_rewrites`: the backoff, the claude-agent compaction restart, the
     pre-compaction note, the checklist re-carry and the playbook.
   - A reader that only asks whether any byte already sent may have changed
     reads `history_gen.generation` (both counters). That is the
     `previous_response_id` chain.
   - claude-agent detects edits to what its process holds with its existing
     message hash. It reports them as "earlier history changed", never as a
     compaction.
2. **Orchestrator directives are retired by appending, not by editing.**
   - `retireDirectives` leaves every directive byte-identical.
   - When the newest orchestrator notice since the last compaction item is a
     live directive (`[orchestrator mode …]` or `[plan review]`), it appends
     one `[orchestrator history — retired]` notice. That notice says the
     directives above belonged to an earlier turn and no longer apply.
   - It is idempotent. It runs when the next turn starts and before each
     request outside a baton, and always in a child. It never runs when a turn
     ends, so the marker follows the new prompt instead of sitting between the
     last turn's tool result and that prompt, and history between turns still
     ends on the turn's own answer.
   - It never runs inside a compaction side call (`compaction_request`): there
     the last message is the side call's own instruction.
   - Planning mode and the handoff tools stay gated by state, as before. The
     marker only tells the model.
   - Compaction's model side calls, the note to self (#391) and the handoff
     summary, read history through one builder (`compaction_input.zig`).
     That builder leaves orchestrator notices out: directives, reviews and
     markers. They are turn-scoped, so a note or summary has nothing to carry
     from them.
   - A cache fork (ADR 0220) keeps them byte-identical so the history is
     still read from the cache. Both instructions then ask the model to leave
     them out.

## Consequences

- An orchestrated turn no longer starts a compaction hold, restarts
  claude-agent, breaks the Responses delta chain, or misses the prompt cache.
  The next turn sends a delta: the marker, the new prompt and the new phase
  notice.
- History keeps each turn's directive text plus a short marker, about a
  hundred tokens per orchestrated turn, until the next compaction summarizes
  them. The old behaviour removed or shortened them, at the price of the full
  re-send.
- The #1908 guarantee changes form: no live directive is left without a
  retirement marker after it, and no planning tool is offered outside a
  baton. It no longer means that the directive text is absent from the
  request.
- A compaction that bought no room still holds the next one (#1686).
- Revisit if models are seen acting on a retired directive despite the
  marker. Rewriting such a directive in place is still possible, but only at
  a point where the history is re-sent anyway, such as a compaction or a seat
  switch.

## Addendum: a compaction that got under the line holds nothing

The backoff learns of a compaction at the first step after it ran. A step
under the line after a compaction reset its step count instead of proving the
compaction worked. The next step over the line, typically after one large
tool batch, then read as "compacted the step before and still over". It held
until the context grew by a twentieth of the window, which on a large window
is more than the whole compaction threshold.

A step under the line now ends any hold and marks the last compaction as one
that bought room, so the next crossing compacts. A compaction the pre-send gate
runs is also recorded at that step, with whether it got under the line, so a
prune or cut followed at once by a large tool batch is not mistaken for one
that bought nothing. A compaction that leaves the context over the line still
holds the next one (#1686).

## Addendum: compactions without a model call are reported when they happen

Two compactions ran without a model call and without a report at the time:

- an in-stream server compaction on the Responses wire. The compaction item
  arrives inside an ordinary reply, and graff only cuts local history to it
  at the next safe point.
- the deterministic tool-result prune that alone gets back under the line.

These are now reported at the point they take effect, through the existing
`compact` trace note and the ACP `compaction_update`. The update is
`completed`, and its summary text carries the context before and after. A
child's own compaction is traced but never reported over ACP, and it never
displaces the root's record of which item it already reported. The
wire shape does not change. The later cut to the server's item does not
report the same compaction again. A cut after a reload, in a process that
never saw the item arrive, reports as it did before.

The in-stream report's "after" figure is the size once local history is cut
to the item, so it says so: the meter keeps the uncut figure until the cut.
Compaction ids (`compaction-N`) count per process. They used to count per
live turn, which reused `compaction-1` for every turn's compaction.

## Addendum: the same on ACP v2

Everything above holds on an ACP v2 connection (ADR 0206). There, compaction
updates go to every client, with no v1 capability needed.

- **Same shape.** The no-model-call reports use the same `compaction_update`
  shape, with `in_progress` and then `completed`.
- **Inside the turn.** They are sent before the turn's `idle`.
- **No duplicate.** The later cut does not report the arrival again.
- **Message boundary.** A compaction ends the current v2 message, as a tool
  row does, so text after it starts a new message below it.
- **Unique ids across reloads.** Compaction ids carry a per-process seed
  (`compaction-<seed>-<n>`). v2 requires a `compactionId` to be unique within
  a session, and a reloaded session would otherwise restart at the first id
  and patch an earlier compaction.
- **Workers (ADR 0370).** A worker's own compaction is traced but not
  reported on any session. That is how every worker compaction has always
  behaved, and it never displaces the root's record.
- **Replay and listings.** Retired-directive markers and phase notices are
  harness notices, so session/load replay (v1 and v2) and the user-message
  listings skip them.
