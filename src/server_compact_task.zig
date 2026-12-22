//! Keep the live human request visible when the server replaces its prefix.
//! A notice is not the request, and a completed answer ends the search.
const std = @import("std");
const Value = std.json.Value;
const cut = @import("compact_cut.zig");
const messages = @import("messages.zig");
const wake = @import("session_wake.zig");

/// Index in the old history, if the replacement needs a verbatim task.
/// A later user message already in the surviving tail wins. Don't cross a
/// completed answer and revive a previous task on a later compaction.
pub fn opening(items: []const Value) ?usize {
    var i = items.len;
    while (i != 0) {
        i -= 1;
        const m = items[i];
        if (m != .object or wake.isNotice(m)) continue;
        if (cut.cleanUserTurn(m)) return i;
        const role = m.object.get("role") orelse continue;
        if (role != .string or !std.mem.eql(u8, role.string, "assistant")) continue;
        if (m.object.get("phase")) |phase| {
            if (phase == .string and std.mem.eql(u8, phase.string, "commentary")) continue;
        }
        return null;
    }
    return null;
}

/// Standalone compaction can already include the prompt in its canonical
/// window. Never reorder that window or add a second copy of the prompt.
pub fn carry(before: []const Value, fresh: *std.json.Array) !void {
    const prompt = before[opening(before) orelse return];
    const text = messages.userPromptText(prompt) orelse return;
    for (fresh.items) |item| {
        const retained = messages.userPromptText(item) orelse continue;
        if (std.mem.eql(u8, retained, text)) return;
    }
    try fresh.append(prompt);
}

pub fn installed(self: *@import("agent.zig").Agent) void {
    @import("history_gen.zig").note(self, .compaction);
    @import("compact_backoff.zig").serverCompacted(&self.compact_backoff, self.history_rewrites, self.provider.compactAt(), self.provider.context, self.last_context_tokens);
    self.last_context_tokens = 0;
    self.context_local_tokens = 0;
    self.last_usage_includes_output = false;
    self.goal_note_fp = 0;
}

pub fn paired(gpa: std.mem.Allocator, items: []const Value) bool {
    // Collect the call_ids that survive, then reject if any surviving output
    // references a pruned call.
    var surviving: std.ArrayList([]const u8) = .empty;
    defer surviving.deinit(gpa);
    for (items) |m| {
        if (m != .object) continue;
        const t = m.object.get("type") orelse continue;
        if (t != .string or !std.mem.eql(u8, t.string, "function_call")) continue;
        const cid = m.object.get("call_id") orelse continue;
        if (cid == .string) surviving.append(gpa, cid.string) catch return false;
    }
    for (items) |m| {
        if (m != .object) continue;
        const t = m.object.get("type") orelse continue;
        if (t != .string or !std.mem.eql(u8, t.string, "function_call_output")) continue;
        const cid = m.object.get("call_id") orelse continue;
        if (cid != .string) continue;
        for (surviving.items) |sid| {
            if (std.mem.eql(u8, sid, cid.string)) break;
        } else return false; // orphaned output — not safe to prune
    }
    return true;
}
