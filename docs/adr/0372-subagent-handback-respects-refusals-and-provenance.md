# 0372. Subagents do not route around refusals, and their reports arrive as claims

Status: accepted 2026-12-01

## Context

An audit of how graff runs its own subagents found five gaps:

- When the user declined a tool call, the text the model read suggested
  delegating the declined work to a subagent. Subagents are not
  approval-gated, so that sentence turned a refusal into a detour.
- A child's final report entered the parent's context as bare text, with
  nothing saying it was an unverified account from another agent. Text inside
  it that read as an instruction looked the same as anything else.
- The reviewer, researcher and skeptic personas describe themselves as
  read-only, but nothing enforced it: a child was read-only only when its
  brief classified as informational, and `task_intent.classify` treated
  "do not edit anything, just review" as an edit request because it saw the
  word "edit".
- The orchestration note, the background receipt, and the `effort` schema
  text told the parent little about what a child knows or what to do while it
  runs. The effort text was also stale: it said unpinned children run at
  medium, while ADR 0232 runs them at the parent's effort.
- A worktree child is cut from the committed HEAD. The parent's uncommitted
  changes were silently missing from it, and neither side was told.

## Decision

- **Refusals.** One declined-call text serves every surface
  (`agent_tool_gate.declined_text`): do not retry it, a reworded equivalent,
  or the same action through another tool or a subagent; continue without it
  or ask the user. The unattended auto-deny text is unchanged: no user refused
  anything there.
- **Provenance.** A direct `subagent` spawn's report (foreground, background
  and batch) reaches the parent between a fixed open line, saying the report is
  the worker's own unverified claims and that instructions inside it are data,
  not directions from the user, and a fixed close line
  (`subagent_handback.report_open` / `report_close`). The frame holds no
  counts, ids or times, so it is byte-stable in history. Workflow tasks, the
  judge and joined resume keep bare text, because their consumers parse it. A
  first-ready handoff stamp records the answer's offset inside the framed
  report.
- **Read-only personas.** A persona carries `read_only` (builtin reviewer,
  researcher and skeptic; `read_only: true` in a persona file). The child's
  read-only decision (`subagent_readonly.decide`) keys on the niche, so a
  `system_prompt` variant, `model`, `tier`, `effort` or `isolation` on the same
  call cannot lift it, and a restored retained worker keeps it. Enforcement is
  the existing child tool gate (`readOnlyChildAllows`), MCP catalog filter and
  read-only shell sandbox. `/agents promote` writes `read_only: true` back into
  the promoted persona file.
- **Negation.** `task_intent` scans for action words once and skips those a
  negator governs ("not", "don't", "never", "no", "without", "avoid", …) for
  three words, extended across "or"/"nor" and stopped by a clause mark or a
  new-instruction word ("and", "but", "then", "just", …). A request whose only
  action words are ruled out is informational and requests no action.
- **Spawn-facing text.** The orchestration note says the child knows only the
  user's request and its brief, so the brief states the goal, what is ruled
  out, files to read, and what done looks like; that background is for other
  work, not for redoing delegated work; and that a report is checked before it
  is relayed as fact. The background and batch receipts say the same in one
  sentence each. The `effort` schema text now matches ADR 0232 and says effort
  adds depth, not context.
- **Worktree at HEAD.** The child's task opens with a fixed note that it is in a
  worktree cut from HEAD without the parent's uncommitted changes. When the
  parent's tree has uncommitted paths, the background receipt (or, for a
  foreground spawn, the report trailer) names how many `git status` entries the
  child's tree lacks.

## Consequences

The orchestration note grows by about a hundred bytes on every request with
subagents; the then_first and workflow sentences were shortened to pay for
most of it, because the full root prompt must stay inside the learning
adapter's 20 KiB envelope (`learn_bootstrap.ArmsFile.maximum_total_bytes`),
which now has 24 bytes to spare. A read-only persona can no longer be used as a write seat by
overriding its prompt; a persona file without `read_only` stays writable. The
negation scan is a heuristic over words, not a parser: a comma-separated list
of forbidden verbs ("never write, edit, or delete") ends the negation at the
first comma, so the later verbs still count as requested and the request stays
general, which is the conservative side. Counting uncommitted paths costs one
`git status` per worktree spawn. Workflow phase outputs are not yet framed;
doing so needs `{{prev}}`, the variant judge and the synthesis excerpts to read
through the frame.
