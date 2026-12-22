# 0403. The root prompt is sent trimmed; GUI rules arrive when GUI work starts

Status: accepted 2026-12-09

## Context

Every root request re-sends the full system prompt and tool catalog. Several
sections of it carry long explanations around a few hard requirements: the
publishing rule (with the issue-lifecycle guidance), the claim-ownership
note, the GUI verification rules, and the two constraint-ledger notes plus a
RECORDED CONSTRAINT AUTHORITY block that is empty in most sessions. The
`shell` and `read_file` parameter descriptions repeat detail the tool
descriptions already give.

A trimmed variant was evaluated against the full prompt behind an opt-in
flag: it produced a smaller request with no observed loss in task success.

The same experiment also folded more native tools (`rlm`, `jev_effort`,
and for a while `codedb`) behind `load_tool_schemas`. That cost extra
round trips (the model loaded the tools it needed anyway) and saved nothing
overall, so it was dropped.

## Decision

- The root request is trimmed by default (`src/prompt_trim.zig`):
  - the publishing rule and claim-ownership note are sent compressed with the
    same hard requirements (scope of outbound writes, what never goes out,
    disclosure approval, pre-write redaction, never secrets, searching for
    and reopening an existing issue instead of filing a duplicate, the
    [0298](0298-recurrence-reports-update-issue-state.md) limits on doing so,
    handoff as the only ownership transfer);
  - the GUI verification rules shrink to a stub that still states every hard
    safety rule: preserve the user's desktop, headless or hidden offscreen
    fixtures or an isolated session by default, never take focus, activate
    apps or inject global input without explicit user opt-in (a request to
    test or screenshot is not that opt-in), check launch paths for
    activation, stop on user input, clean up owned windows only;
  - with nothing recorded in the constraint ledger, the ledger rules are
    compressed and the empty authority block is omitted;
  - `shell` and `read_file` carry shorter parameter descriptions with the
    same parameters, types and requirements.
- What stays full:
  - subagent prompts (`prompts.sub_system_prompt` is unchanged);
  - a ledger with recorded user constraints (or a storage warning) gets the
    full ledger rules and authority block, exactly as before;
  - the full GUI verification rules reach the root as a keyed hot-context
    update (`src/prompt_trim_gui.zig`), so the cached prefix is never
    rewritten. The trigger is sticky for the process and biased toward
    firing: any human prompt naming GUI work, a GUI-named tool (computer use,
    browser, simulator, screenshot, web QA), or a command or code input of any
    tool that launches or scripts a GUI. Compaction re-delivers it.
- `GRAFF_PROMPT_TRIM=0|false|off|no` opts out: the root prompt and tool
  schemas are then byte-identical to the full text.
- Native tool folding is not part of this decision; the folded set is
  unchanged.

## Consequences

Root requests are smaller in every session. Sessions that do GUI work pay
for the full GUI rules once, as before.

A tool trigger can only arm after the call that launched a GUI, and a plain
binary or build-run launch (`./zig-out/bin/demo`, `cargo run`) is not
recognisable as GUI work. The stub is what keeps those cases safe, so any
hard GUI rule added to `gui_verification.guidance` must also be added to the
stub. The same applies to the compressed publishing and ledger text: a new
hard requirement goes into both versions.

Amended 2026-12-22: the first trim dropped four ADR 0298 rules from the root:
keep the report local when the search fails, never reopen a rejected,
withdrawn or out-of-scope issue, require fresh evidence, and report the
verified final state, including a denied reopen. They are back in compressed
form, and each `issue-recurrence-*` Tier 2 case checks for the rule it needs.

Revisit if a trimmed section is shown to change behavior, or if folding
becomes cheaper than the round trips it adds.
