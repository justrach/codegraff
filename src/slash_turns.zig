//! Slash lines that ARE a model turn and run as a fixed brief plus the
//! user's words: `/issue <report>` and `/swarm [-n N] <goal>`. The line REPL
//! and ACP both expand them here, so the two surfaces run the same turn.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const issue_cmd = @import("issue_cmd.zig");
const swarm_cmd = @import("swarm_cmd.zig");

pub const Turn = struct {
    text: []const u8,
    swarm: ?swarm_cmd.Request = null,
};

/// The turn `line` expands to, or null for anything else. Called once per
/// turn input, so it also arms this turn's swarm cap, or disarms a previous
/// one. `notices` (the line REPL) gets the one-line swarm notice.
pub fn expand(arena: Allocator, line: []const u8, notices: ?*Io.Writer) !?Turn {
    const swarm: ?swarm_cmd.Request = if (swarm_cmd.parse(line)) |parsed| switch (parsed) {
        .run => |req| req,
        .usage, .invalid => null,
    } else null;
    swarm_cmd.arm(swarm);
    if (swarm) |req| {
        swarm_cmd.preload();
        if (notices) |out| {
            try out.print("⚡ {s}\n", .{try swarm_cmd.notice(arena, req, true)});
            try out.flush();
        }
        return .{ .text = try swarm_cmd.userText(arena, req), .swarm = req };
    }
    if (issue_cmd.promptFromLine(line)) |report| return .{ .text = try issue_cmd.userText(arena, report) };
    return null;
}

/// The ACP slash hook hands these lines to the turn instead of the command table.
pub fn startsTurn(line: []const u8) bool {
    return issue_cmd.promptFromLine(line) != null or swarm_cmd.runsTurn(line);
}
