//! Break A/B retry cycles without guessing from time, natural language,
//! changing errors or unrelated failures inside a parallel batch.
const std = @import("std");
const tools = @import("tools.zig");
const shell = @import("shell_tool.zig");
const Call = tools.ToolCall;
const Result = tools.ExecResult;
const Allocator = std.mem.Allocator;

pub const refused = "Retry withheld: these two steps already failed twice in alternation. Neither was rerun. Inspect a prerequisite or read fresh evidence, then change the approach. If blocked, report what is missing.";
pub const stopped = "Stopped: both failing steps were proposed again without a different action. No further retries ran. Check the prerequisites before continuing.";

// Unlike the ordinary repeat nudge, changing even a timeout counts as a new
// strategy here. No arguments, commands or result bytes survive the batch.
fn inputKey(a: Allocator, call: Call) !?u64 {
    if (shell.isJobControl(call)) return null;
    const eq = std.mem.eql;
    if (!shell.isFamily(call.name) and !eq(u8, call.name, "read_file") and !eq(u8, call.name, "codedb") and
        !eq(u8, call.name, "write_file") and !eq(u8, call.name, "edit_file")) return null;
    const input = try std.json.Stringify.valueAlloc(a, call.input, .{});
    defer a.free(input);
    return std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, call.name), input);
}

const Failure = struct { input: u64, result: u64 };

pub const State = struct {
    recent: [2]Failure = @splat(.{ .input = 0, .result = 0 }),
    count: u8 = 0,
    withheld: u8 = 0,

    pub fn armed(s: State) bool {
        return s.count >= 4 and s.recent[0].input != s.recent[1].input;
    }

    pub fn reject(s: *State, a: Allocator, call: Call) !bool {
        if (!s.armed()) return false;
        const key = try inputKey(a, call) orelse return false;
        if (key != s.recent[0].input and key != s.recent[1].input) return false;
        s.withheld +|= 1;
        return true;
    }

    pub fn observe(s: *State, a: Allocator, calls: []const Call, results: []const Result, batch: ?u64) !void {
        if (results.len == 1 and results[0].not_started and results[0].text.ptr == refused.ptr) return;
        if (calls.len == 1 and batch != null and results[0].is_error and !results[0].not_started) {
            if (try inputKey(a, calls[0])) |key| {
                const next: Failure = .{ .input = key, .result = batch.? };
                s.count = if (s.count < 2 or std.meta.eql(s.recent[0], next)) s.count +| 1 else 2;
                s.recent = .{ s.recent[1], next };
                s.withheld = 0;
                return;
            }
        }
        s.* = .{};
    }
};

test "failure cycle: only exact terminal A/B failures arm, a fresh action unlocks" {
    const a = std.testing.allocator;
    const x: Call = .{ .name = "edit_file", .id = "x", .input = .{ .object = .empty } };
    const y: Call = .{ .name = "shell", .id = "y", .input = .{ .object = .empty } };
    const failed: Result = .{ .text = "failed", .is_error = true };
    var s: State = .{};
    for (0..4) |_| try s.observe(a, &.{x}, &.{failed}, 1);
    try std.testing.expect(!s.armed());
    try s.observe(a, &.{y}, &.{failed}, 2);
    try s.observe(a, &.{x}, &.{failed}, 3);
    try s.observe(a, &.{y}, &.{failed}, 2);
    try std.testing.expect(!s.armed());
    try s.observe(a, &.{x}, &.{failed}, 3);
    try std.testing.expect(try s.reject(a, x));
    try s.observe(a, &.{x}, &.{.{ .text = refused, .not_started = true, .is_error = true }}, 7);
    try std.testing.expect(try s.reject(a, y));
    try std.testing.expectEqual(2, s.withheld);
    var different = y;
    different.input = .{ .integer = 1 };
    try std.testing.expect(!try s.reject(a, different));
    try s.observe(a, &.{different}, &.{.{ .text = "pending", .pending = true, .is_error = true }}, null);
    try std.testing.expect(!try s.reject(a, x));
}
