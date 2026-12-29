//! One parser-proven recovery, not a log of tool arguments. Only the owner
//! may promote a fixed hint, after the entire correcting script succeeds.
const std = @import("std");
const tools = @import("tools.zig");

pub const hint = "For RLM line ranges use read_file(path, start_line, end_line) with two inclusive integer bounds.";

fn key(path: []const u8, start: i64) u64 {
    return std.hash.Wyhash.hash(@bitCast(start), path);
}

pub const Evidence = union(enum) {
    none,
    missing_end: u64,
    complete: u64,

    pub fn missingEnd(self: *Evidence, path: []const u8, start: i64) void {
        if (start > 0 and path.len != 0) self.* = .{ .missing_end = key(path, start) };
    }

    pub fn window(self: *Evidence, obj: std.json.ObjectMap) void {
        const path = obj.get("path") orelse return;
        const start = obj.get("start_line") orelse return;
        const end = obj.get("end_line") orelse return;
        if (path != .string or start != .integer or end != .integer) return;
        if (start.integer > 0 and end.integer >= start.integer)
            self.* = .{ .complete = key(path.string, start.integer) };
    }
};

pub const Tracker = struct {
    pending: ?u64 = null,
    request: u64 = 0,

    fn consume(self: *Tracker, request: u64, output: tools.ToolOutput) bool {
        const prev = self.*;
        self.* = .{};
        if (output.pending or output.cancelled or output.not_started) return false;
        switch (output.read_lesson) {
            .none => {},
            .missing_end => |id| if (output.is_error) {
                self.* = .{ .pending = id, .request = request };
            },
            .complete => |id| return !output.is_error and prev.pending == id and request == prev.request +| 1,
        }
        return false;
    }
};

pub fn observe(self: *@import("agent.zig").Agent, output: tools.ToolOutput) void {
    if (self.read_only or self.agent_cwd != null or @import("main.zig").plan_mode or @import("trace.zig").g_traj == null) {
        self.read_lesson = .{};
        return;
    }
    if (!self.read_lesson.consume(self.model_calls_this_turn, output)) return;
    var arena = std.heap.ArenaAllocator.init(self.gpa);
    defer arena.deinit();
    const added = @import("playbook_fence.zig").admit(self.io, arena.allocator(), hint, "rlm:read-window");
    if (added.ok) self.say("  playbook: learned the RLM line-range syntax\n", .{}) catch {};
}

test "RLM read lesson needs a matching successful retry in the next request" {
    const ptc = @import("spec_ptc.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var miss: Evidence = .none;
    try std.testing.expect(try ptc.extractChecked(a, "x = read_file('a', 2)", &.{}, &miss) == null);
    try std.testing.expect(miss == .missing_end);
    const failed: tools.ToolOutput = .{ .is_error = true, .read_lesson = miss };
    var state: Tracker = .{};
    for ([_][]const u8{ "read_file('b', 2, 3)", "read_file('a', 1, 3)", "read_file('a')" }) |code| {
        var other: Evidence = .none;
        _ = try ptc.extractChecked(a, code, &.{}, &other);
        try std.testing.expect(!state.consume(1, failed));
        try std.testing.expect(!state.consume(2, .{ .read_lesson = other }));
    }
    var ok: Evidence = .none;
    _ = try ptc.extractChecked(a, "read_file(path='a', start_line=2, end_line=3)", &.{}, &ok);
    for ([_]tools.ToolOutput{ .{ .is_error = true }, .{ .pending = true }, .{ .cancelled = true }, .{ .not_started = true } }) |out| {
        var stopped = out;
        stopped.read_lesson = ok;
        _ = state.consume(1, failed);
        try std.testing.expect(!state.consume(2, stopped));
    }
    _ = state.consume(1, failed);
    try std.testing.expect(!state.consume(1, .{ .read_lesson = ok }));
    _ = state.consume(1, failed);
    try std.testing.expect(state.consume(2, .{ .read_lesson = ok }));
    try std.testing.expect(!state.consume(3, .{ .read_lesson = ok }));
}
