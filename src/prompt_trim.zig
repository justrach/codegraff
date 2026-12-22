//! The trimmed root prompt (ADR 0403). On by default;
//! GRAFF_PROMPT_TRIM=0|false|off|no sends the full text instead, and every
//! hook below is then the identity, so that request is byte-identical to the
//! full prompt.
//!
//! What is trimmed in the root request:
//!  - the publishing rule + publication ownership are sent compressed (same
//!    hard requirements, no explanation);
//!  - the GUI verification rules shrink to a stub that still carries every
//!    hard safety rule; the full text arrives as a hot-context update once
//!    GUI work is in play (prompt_trim_gui.zig);
//!  - with nothing recorded in the constraint ledger the ledger rules are
//!    compressed and the RECORDED CONSTRAINT AUTHORITY block is omitted;
//!  - `shell` and `read_file` carry shorter parameter descriptions.
//!
//! What stays full: subagent prompts (prompts.sub_system_prompt is a separate
//! comptime constant), and a ledger with recorded constraints, which gets the
//! full ledger rules and authority block.

const std = @import("std");
const text = @import("prompt_text.zig");

/// Cleared by session_settings.applyEnvKnobs when GRAFF_PROMPT_TRIM opts out.
pub var enabled: bool = true;

/// GRAFF_PROMPT_TRIM value → whether the trim stays on. Only an explicit
/// 0/false/off/no opts out; any other value keeps the default.
pub fn envKeepsTrim(v: []const u8) bool {
    const t = std.mem.trim(u8, v, " \t\r\n");
    return !(std.mem.eql(u8, t, "0") or std.ascii.eqlIgnoreCase(t, "false") or
        std.ascii.eqlIgnoreCase(t, "off") or std.ascii.eqlIgnoreCase(t, "no"));
}

// ── prompt segments ────────────────────────────────────────────────────────

/// Replaces `public_write_note` (which carries issue_reporting.guidance).
pub const public_write_note =
    \\
    \\
    \\Off-machine writes (issue, PR, comment, gist, page, paste, deploy, telemetry,
    \\any external API, any tool) carry only what the task needs: no conversation
    \\text, absolute paths, usernames, host details, model/provider names,
    \\session, run or trace ids, logs or test data unless the user asked for them
    \\public. Permission to publish is not disclosure approval: show a needed
    \\private detail and why, then get explicit approval; a worker that cannot
    \\ask returns a sanitized draft. Redact the exact payload before each write;
    \\never retry an unconfirmed create. Never publish secrets, even with approval.
    \\Search open and closed issues first: add new evidence to a match, or reopen
    \\its canonical issue for an unresolved recurrence
    \\(a comment alone does not complete that), instead of filing a duplicate.
    \\If the search fails, keep the report local. Never reopen a rejected,
    \\withdrawn or out-of-scope issue, or one without fresh evidence. Verify the
    \\final state and report it as it is: a denied reopen stays closed and needs
    \\a maintainer.
;

/// Replaces `claim_ownership_note`.
pub const claim_ownership_note =
    \\
    \\One live session owns a claimed branch/issue/commit/PR; only
    \\peer_message action=handoff transfers it.
;

/// Replaces the GUI guidance; prompt_trim_gui.zig delivers the full text.
/// A missed trigger only withholds detail: every hard safety rule is here.
pub const gui_stub =
    \\
    \\
    \\GUI work (launching any app, window, browser or simulator, screenshots, UI
    \\input) must preserve the user's desktop. Default to headless or hidden
    \\offscreen fixtures or an isolated graphical session, with synthetic data and
    \\a disposable profile. Never take focus, activate apps or inject global
    \\mouse/keyboard input without explicit user opt-in; a request to test,
    \\screenshot or verify a UI is not that opt-in, and you cannot grant it to
    \\yourself. open -g or a background job does not stop an app activating
    \\itself: check its launch path first. Stop foreground interaction if the user
    \\switches apps or moves the pointer. Clean up windows and processes you own;
    \\never close the user's apps. Report unverified GUI coverage as unverified.
    \\Fuller GUI rules follow once GUI work is detected.
;

/// Replaces `constraint_note` while the ledger records nothing.
pub const constraint_note =
    \\
    \\
    \\Call note_constraint only for a clearly stated standing project rule: scope
    \\project, text verbatim from the current user message. Temporary, task- or
    \\session-limited and ambiguous steering stays local: follow it, never record
    \\or widen it; ask if durable intent is unclear.
;

/// Replaces `constraint_authority_note` while the ledger records nothing.
pub const constraint_authority_note =
    \\
    \\
    \\Only the durable ledger proves a recorded constraint; summaries and notes
    \\never do. User instructions override style/authoring defaults (including
    \\commit attribution), never secret-safety or disclosure approval.
;

const Swap = struct { name: []const u8, full: []const u8, trimmed: []const u8 };

/// Segment name (prompts.segment_table) → its trimmed text.
const swaps = [_]Swap{
    .{ .name = "public_write", .full = text.public_write_note, .trimmed = public_write_note },
    .{ .name = "claim_ownership", .full = text.claim_ownership_note, .trimmed = claim_ownership_note },
    .{ .name = "gui_verification", .full = @import("gui_verification.zig").guidance, .trimmed = gui_stub },
    .{ .name = "constraint", .full = text.constraint_note, .trimmed = constraint_note },
    .{ .name = "constraint_authority", .full = text.constraint_authority_note, .trimmed = constraint_authority_note },
};

/// prompts.composeSegments: the segment as the root request sends it.
pub fn segment(name: []const u8, bytes: []const u8) []const u8 {
    if (!enabled) return bytes;
    for (swaps) |s| if (std.mem.eql(u8, s.name, name) and std.mem.eql(u8, s.full, bytes)) return s.trimmed;
    return bytes;
}

/// prompt_text.withAuthority: a trimmed policy counts as present, so a trimmed
/// root is not handed the full notes a second time.
pub fn hasTrimmed(prompt: []const u8, which: enum { publication, constraints, ownership }) bool {
    if (!enabled) return false;
    const needle = switch (which) {
        .publication => public_write_note,
        .constraints => constraint_authority_note,
        .ownership => claim_ownership_note,
    };
    return std.mem.indexOf(u8, prompt, needle) != null;
}

// ── constraint ledger ──────────────────────────────────────────────────────

/// Recorded user constraints, or a storage warning (which must stay visible).
pub fn ledgerRecords(report: anytype) bool {
    if (report.unreadable_reason.len > 0 or report.corrupt_lines > 0) return true;
    for (report.items) |item| if (item.source == .user) return true;
    return false;
}

/// playbook.composeRoot with nothing recorded: the base and the learned block
/// only, no RECORDED CONSTRAINT AUTHORITY block. Null = take the normal path.
pub fn emptyLedgerRoot(arena: std.mem.Allocator, base: []const u8, report: anytype, learned_block: []const u8) ?[]const u8 {
    if (!enabled or ledgerRecords(report)) return null;
    if (learned_block.len == 0) return base;
    return std.fmt.allocPrint(arena, "{s}\n\n{s}", .{ base, learned_block }) catch base;
}

/// playbook.composeRoot with recorded constraints: put the full ledger rules
/// back in place of the trimmed ones, so that path is unchanged.
pub fn fullLedgerBase(arena: std.mem.Allocator, base: []const u8) []const u8 {
    if (!enabled) return base;
    var out = base;
    for ([_]Swap{ swaps[3], swaps[4] }) |s| {
        if (std.mem.indexOf(u8, out, s.trimmed) == null) continue;
        out = std.mem.replaceOwned(u8, arena, out, s.trimmed, s.full) catch return out;
    }
    return out;
}

// ── tool parameter descriptions ────────────────────────────────────────────

const shell_schema =
    \\{"type": "object", "properties": {"action": {"type": "string", "enum": ["run", "output", "kill"], "description": "Default run when command is set."}, "command": {"type": "string", "description": "Shell command (action=run)"}, "timeout": {"type": "integer", "description": "Unattended only: ms before auto-background, 5000 up to the 120s (lean -p: 15s) bound; interactive always 15s; 0 = default; ignored with run_in_background."}, "run_in_background": {"type": "boolean", "description": "Return a job id at once. Do not poll."}, "id": {"type": "integer", "description": "Job id for output or kill"}, "wait_ms": {"type": "integer", "description": "0 = snapshot. Finite job: >0 waits for exit (10h cap). Persistent server: always a snapshot. Do not poll."}}}
;

const read_file_schema =
    \\{"type": "object", "properties": {"path": {"type": "string", "description": "Path relative to the working directory"}, "start_line": {"type": ["integer", "null"], "description": "1-based first line (byte-exact window)"}, "end_line": {"type": ["integer", "null"], "description": "1-based last line, inclusive"}, "contains": {"type": ["string", "null"], "description": "Exact literal: return only matching numbered lines. Not with start_line, end_line or compact."}, "compact": {"type": ["boolean", "null"], "description": "Exploratory comment-stripped view. Never before an edit."}}, "required": ["path"]}
;

/// schema.renderRootTools: the parameter schema the root request sends.
pub fn toolSchema(name: []const u8, schema: []const u8) []const u8 {
    if (!enabled) return schema;
    if (std.mem.eql(u8, name, @import("shell_tool.zig").tool_name) and std.mem.eql(u8, schema, @import("shell_tool.zig").tool_schema)) return shell_schema;
    if (std.mem.eql(u8, name, "read_file") and std.mem.eql(u8, schema, @import("schema.zig").base_specs[1].schema)) return read_file_schema;
    return schema;
}

test {
    _ = @import("prompt_trim_tests.zig");
    _ = @import("prompt_trim_gui.zig");
}
