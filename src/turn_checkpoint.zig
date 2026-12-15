//! Mid-turn durability before and after an executed tool batch (#602).
//! `beforeToolBatch` flushes the accepted assistant tool-call proposal to the
//! append-only `.transcript.jsonl` before any tool executes (`CoveredBeforeDrive`).
//! Observed roots also bracket execution with a names-only proposal and a
//! confirmation that every result has reached the session snapshot.

const std = @import("std");
const Agent = @import("agent.zig").Agent;
const ToolCall = @import("tools.zig").ToolCall;
const lifecycle = @import("turn_lifecycle.zig");
const session = @import("session.zig");
const session_transcript = @import("session_transcript.zig");
const vision_queue = @import("vision_queue.zig");
const subagent_transcript = @import("subagent_transcript.zig");

pub fn beforeToolBatch(self: anytype) void {
    // #441: a registered subagent appends its own write-only transcript.
    if (self.sub) return subagent_transcript.record(self);
    if (self.session_name.len == 0) return;
    session_transcript.record(self, std.Io.Dir.cwd(), self.session_name);
}

/// All native wires converge here in runTools, before even the first inline
/// meta call or approval. The observer must own any names it keeps.
pub fn beforeExecution(self: *Agent, calls: []const ToolCall) !void {
    if (calls.len == 0 or self.sub or !lifecycle.observed(self)) return;
    const names = try self.gpa.alloc([]const u8, calls.len);
    defer self.gpa.free(names);
    for (calls, names) |call, *name| name.* = call.name;
    try lifecycle.beforeTools(self, names);
    // A cancellation can race the synchronous proposal write.
    if (@import("agent_interrupt.zig").foregroundInterrupted(self)) return error.Interrupted;
}

pub fn afterToolBatch(self: anytype) !void {
    try vision_queue.flushPending(self);
    if (self.sub) return subagent_transcript.record(self);
    if (lifecycle.observed(self)) {
        // saveSession silently skips empty drafts. Neither a skip nor a queued
        // autosave is evidence that the tool results are recoverable.
        if (self.session_name.len == 0 or !session.hasMeaningfulState(self)) return error.ToolHistoryUnavailable;
        try session.saveSession(self, self.arena, self.session_name);
        return lifecycle.afterTools(self);
    }
    if (self.session_name.len == 0) return;
    session.saveSessionAsync(self, self.arena, self.session_name) catch {};
}
