//! Tool-batch policy for the eval-driven predict -> verify -> repair loop.

const std = @import("std");
const ToolCall = @import("tools.zig").ToolCall;
const isMetaName = @import("schema.zig").isMetaName;
const companionReadOnly = @import("skills.zig").companionReadOnly;

pub const verifier_boundary =
    "eval is a verifier boundary and must run alone; this tool was not executed";
pub const verifier_hard_stop =
    "VERIFIER RED: the committed plan was dropped. Start a repair turn, make one focused repair, then rerun eval before completion.";

/// How many RED continuations one session may consume before the turn gives
/// up and surfaces verifier_hard_stop as its final text. Each grant is one
/// repair attempt plus its eval rerun; any green eval resets the budget
/// (runEval), so progress loops stay alive while a permanently-red eval
/// still terminates.
pub const max_repair_grants: u8 = 5;

pub fn evalCallIndex(calls: []const ToolCall) ?usize {
    for (calls, 0..) |call, index| {
        if (std.mem.eql(u8, call.name, "eval")) return index;
    }
    return null;
}

pub fn shouldStopAfterBatch(calls: []const ToolCall, repair_pending: bool) bool {
    return repair_pending and evalCallIndex(calls) != null;
}

/// The original eval is still authoritative outside a fingerprintable repo.
/// Once bound, loss of that evidence must never fall back to a floating pass.
/// This probe only revokes proof; it never starts a verifier or grants one.
pub fn checkFreshness(self: *@import("agent.zig").Agent) void {
    const cmd = self.eval_cmd orelse return;
    if (!self.eval_verified or self.eval_repair_pending) return;
    const expected = self.eval_fp orelse return;
    if (@import("verify_fingerprint.zig").capture(self.gpa, self.io, cmd)) |actual| {
        if (std.mem.eql(u8, &expected, &actual)) return;
    }
    self.eval_verified = false;
    if (self.tracer) |tr| tr.note("verification", "workspace evidence stale or unavailable");
}

pub fn toolInvalidatesEval(call: ToolCall) bool {
    if (std.mem.eql(u8, call.name, "workspace")) {
        const action = @import("tools.zig").strField(call.input, "action") orelse return false;
        return std.mem.eql(u8, action, "use") or std.mem.eql(u8, action, "create");
    }
    if (isMetaName(call.name)) return false;
    if (std.mem.eql(u8, call.name, "read_file") or
        std.mem.eql(u8, call.name, "codedb") or
        std.mem.eql(u8, call.name, "bash_output") or
        std.mem.eql(u8, call.name, "bash_kill") or
        @import("shell_tool.zig").isJobControl(call))
    {
        return false;
    }
    if (std.mem.startsWith(u8, call.name, "mcp__")) return !companionReadOnly(call.name, call.input);
    return true;
}

/// edit/write/rlm/subagent in the same batch as attempt_completion still
/// refuse immediately: those calls change the tree the claim is about and
/// may fail. bash/read/codedb are verify/read — they run first, then
/// completion is accepted only if none failed (ADR 0024 turn tax vs grok).
pub fn batchBlocksCompletion(calls: []const ToolCall) bool {
    return batchBlocksCompletionFor(calls, false);
}

/// `writes_complete` (ADR 0256): edit_file and write_file are held to the
/// verify rule instead — they run first and completion follows only if they
/// succeeded. rlm, subagent and mutating MCP calls still refuse.
pub fn batchBlocksCompletionFor(calls: []const ToolCall, writes_complete: bool) bool {
    for (calls) |call| {
        if ((isMetaName(call.name) and toolInvalidatesEval(call)) or
            (!writes_complete and (std.mem.eql(u8, call.name, "edit_file") or
                std.mem.eql(u8, call.name, "write_file"))) or
            @import("python_repl.zig").isTool(call.name) or
            std.mem.eql(u8, call.name, "rlm") or
            std.mem.eql(u8, call.name, "subagent")) return true;
        if (std.mem.startsWith(u8, call.name, "mcp__") and !companionReadOnly(call.name, call.input)) return true;
    }
    return false;
}

pub fn completionIndex(calls: []const ToolCall) ?usize {
    for (calls, 0..) |call, index| {
        if (std.mem.eql(u8, call.name, "attempt_completion")) return index;
    }
    return null;
}

/// True when attempt_completion shares the batch with a verify/read tool
/// and no workspace mutation. runTools executes those tools first, then
/// accepts completion only if none failed.
pub fn shouldDeferCompletion(calls: []const ToolCall) bool {
    return shouldDeferCompletionFor(calls, false);
}

pub fn shouldDeferCompletionFor(calls: []const ToolCall, writes_complete: bool) bool {
    if (completionIndex(calls) == null) return false;
    if (batchBlocksCompletionFor(calls, writes_complete)) return false;
    for (calls) |call| {
        if (!isMetaName(call.name)) return true;
    }
    return false;
}

pub const completion_with_mutation =
    "attempt_completion must be a separate post-verification action; this batch also contains a workspace-changing tool";

pub const completion_verify_failed =
    "attempt_completion was not accepted: a verify tool in this batch failed or is still pending. Resolve that result, then complete.";
