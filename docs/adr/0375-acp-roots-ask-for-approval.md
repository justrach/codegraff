# 0375. ACP roots ask for approval; "unattended" means no terminal

Status: accepted 2026-12-01

## Context

`graff acp` binds `acp_permission.Bridge` to `root.permission`, so a root
call that reaches the approval gate (`agent_tool_gate.zig`) sends
`session/request_permission` and waits for the client's answer. The system
prompt said the opposite. `main.zig` appended `prompts.unattended_note`
whenever stdin was not a terminal and `--yolo` was off, and an ACP client
talks over a pipe. The note tells the root that bash, edit_file, write_file
and unapproved MCP calls are auto-denied and to delegate to a subagent. The
model believed it and delegated; the subagent's shell refuses commands that
are not pre-approved (`exec_bash.zig`), so the session stalled without ever
asking the user.

`main_mod.unattended`, which `runAcpCommand` sets, was not the input to that
note, but its comment ("no human to prompt; unapproved tool calls are
denied") described the same conflation. Its readers mostly mean "there is no
terminal": no line prompt, no stdout paint, no idle yield.

## Decision

- Whether the root is told its approval-gated tools are auto-denied is one
  pure decision, `prompts.unattendedNoteWanted`: never under `--yolo`, never
  on `graff acp`; otherwise on `-p` or a non-terminal stdin.
- `main_mod.unattended` stays `true` on ACP and now means "no terminal"
  (one-shot and ACP). Whether approvals can be asked is whether
  `root.permission` is bound; "is a human watching" stays
  `ask_user.g_no_human` (ADR 0232), already false on ACP. No terminal prompt
  becomes reachable over ACP.
- Readers of `unattended`, per reader, on ACP:
  - unchanged, terminal-only: ChatGPT re-auth prompt (`chatgpt_reauth`),
    tool and turn pulse (`tool_pulse`, `turn_chrome`), one-shot stdout paint
    and stderr progress (`agent_stream`, `agent_model_loop`,
    `agent_observability`), the parked-shell yield (`subagent_interactive.armYield`:
    ACP has no line prompt to hand back; exits wake through `acp_idle`);
  - unchanged, one-shot policy that ACP has had since it shipped: exploration
    probes (`escalation`), cache TTL upgrade (`cache_ttl`), auto-learn
    (`session_run`), room tail seek on restore (`presence`, `session_peer`),
    unfinished-stop and empty-completion bounces. None of them asks for or
    denies approval; changing them is separate work;
  - shell wait: unchanged. The ACP root has `interactive_children`, so
    `exec_bash.rootWaitMsFor` already uses ADR 0154's 15 s foreground wait
    and parks the job (it keeps running and wakes the session on exit). The
    120 s / lean branch keyed on `unattended` is only reached by
    non-interactive roots.
- Subagents keep their allowlist gate; their approvals are not routed to the
  client. Their refusal says to report back what needs running, and the ACP
  root can now run it itself through the bridge, so the two agree.
- No wire change: the permission request, its options and its outcomes are
  the same frames as before.

## Consequences

ACP clients see permission cards for the root's gated calls instead of a
delegation detour. A client that never answers `session/request_permission`
now holds the turn at the first gated call until `session/cancel`, the
cancel path `scripts/test-acp-permissions.py` already covers; answering
permission requests is a required ACP client method. `--yolo` ACP sessions
are unchanged. `scripts/test-acp-permissions.py` also asserts the ACP root
prompt never carries the auto-denied note. `--json` sessions still derive the
note from stdin; whether their gate can be answered in band is not settled
here. Routing subagent approvals to the client, or making the one-shot
policies above attended on ACP, would revisit this.
