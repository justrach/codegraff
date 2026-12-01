//! What compaction's model side calls read from history (ADR 0371). The
//! note to self (#391) and the handoff summary both build their input here,
//! so the two cannot drift apart per provider.
//!
//! Orchestrator notices (phase directives, plan reviews, retirement markers)
//! are turn-scoped harness bookkeeping. A side call leaves them out, so a
//! note or a summary never plants their wording into the next context.
//!
//! A cache fork (ADR 0220) is the exception. It must send the conversation
//! byte-identical to read it from the provider's cache, and dropping a
//! notice from turn one would miss the cache for the whole history. It keeps
//! them, and both instructions ask the model to leave them out
//! (`leave_out`).

const std = @import("std");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const peer_context = @import("peer_context.zig");
const orchestrator_turn = @import("orchestrator_turn.zig");

/// Ends both compaction instructions (compact_handoff_note, compact_note).
pub const leave_out =
    \\Leave out harness notices about orchestrator phases ("[orchestrator mode ...]",
    \\"[plan review]", "[orchestrator history ...]"): each applied only to its own turn.
;

/// Kept out of a side call's input. `verbatim`: a cache fork.
pub fn dropped(item: Value, verbatim: bool) bool {
    return !verbatim and orchestrator_turn.isOrchestratorNotice(item);
}

/// What summaryInput leaves out outside a cache fork. Hosted compaction's
/// transcripts read the same rule (ADR 0373).
pub fn summaryDrops(item: Value) bool {
    return peer_context.isPeerInject(item) or dropped(item, false);
}

fn cloneKept(arena: Allocator, items: []const Value, verbatim: bool, drop_peer: bool) Allocator.Error!std.json.Array {
    var out = std.json.Array.init(arena);
    try out.ensureTotalCapacity(items.len);
    for (items) |item| {
        if (drop_peer and peer_context.isPeerInject(item)) continue; // ADR 0004: the summarizer does not hoard the room
        if (dropped(item, verbatim)) continue;
        out.appendAssumeCapacity(try @import("agent_compact.zig").cloneJsonValue(arena, item));
    }
    return out;
}

/// The handoff summary's input.
pub fn summaryInput(arena: Allocator, items: []const Value, verbatim: bool) Allocator.Error!std.json.Array {
    return cloneKept(arena, items, verbatim, true);
}

/// The note to self's input.
pub fn noteInput(arena: Allocator, items: []const Value, verbatim: bool) Allocator.Error!std.json.Array {
    return cloneKept(arena, items, verbatim, false);
}

test "neither compaction side call reads orchestrator notices, except a cache fork verbatim" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const named_work = @import("named_work.zig");
    const messages = @import("messages.zig");
    var history = std.json.Array.init(a);
    try history.append(try messages.textMessage(a, "user", "refactor the parser"));
    for ([_][]const u8{ "[orchestrator mode — phase 1: plan]\nCall exit_plan_mode before editing.", orchestrator_turn.retired_marker }) |text| {
        var notice = try named_work.userNudge(a, .anthropic, text);
        try notice.object.put(a, @import("session_wake.zig").origin_key, .{ .string = "notification" });
        try history.append(notice);
        try history.append(try messages.textMessage(a, "assistant", "done"));
    }
    for ([_]*const fn (Allocator, []const Value, bool) Allocator.Error!std.json.Array{ summaryInput, noteInput }) |build| {
        const input = try build(a, history.items, false);
        const text = try std.json.Stringify.valueAlloc(a, Value{ .array = input }, .{});
        try std.testing.expect(std.mem.indexOf(u8, text, "orchestrator") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "exit_plan_mode") == null);
        try std.testing.expectEqual(@as(usize, 3), input.items.len);
        // A cache fork keeps every message byte-identical.
        const fork = try build(a, history.items, true);
        try std.testing.expectEqual(history.items.len, fork.items.len);
    }
    const prompts = @import("prompts.zig");
    try std.testing.expect(std.mem.endsWith(u8, prompts.compact_instruction, leave_out));
    try std.testing.expect(std.mem.indexOf(u8, @import("compact_note.zig").instruction, leave_out) != null);
}
