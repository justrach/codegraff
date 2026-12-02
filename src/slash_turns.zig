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

pub const Options = struct {
    /// The line REPL's one-line swarm notice goes here.
    notices: ?*Io.Writer = null,
    /// A follow-up typed while the previous turn ran (the line REPL's steer
    /// queue). It continues that work, so it keeps a swarm cap (ADR 0383).
    steer: bool = false,
    tracer: ?*@import("trace.zig").Tracer = null,
};

/// Whether `line` is the user's own new ask, as opposed to a synthesised
/// idle wake (a parked worker finished, peer mail), a `&` side request, or an
/// `@agent` steer. Only a new ask may end a swarm turn's cap (ADR 0383).
pub fn userTurn(line: []const u8) bool {
    if (@import("subagent_interactive.zig").line_notice) return false;
    return !@import("side_steer.zig").isSideRequest(line) and !@import("subagent_steer.zig").isSubagentSteer(line);
}

/// The turn `line` expands to, or null for anything else. Called once per
/// turn input: a `/swarm` line arms its cap; any other genuine new user turn
/// disarms a previous one. Wakes, side requests and steers leave the cap as
/// it is, and a wake never expands (its text is not the user's).
pub fn expand(arena: Allocator, line: []const u8, opts: Options) !?Turn {
    if (@import("subagent_interactive.zig").line_notice) return null;
    const swarm: ?swarm_cmd.Request = if (swarm_cmd.parse(line)) |parsed| switch (parsed) {
        .run => |req| req,
        .usage, .invalid => null,
    } else null;
    if (swarm) |req| {
        swarm_cmd.arm(req);
        swarm_cmd.traceArm(opts.tracer, req);
        swarm_cmd.preload();
        if (opts.notices) |out| {
            try out.print("⚡ {s}\n", .{try swarm_cmd.notice(arena, req, true)});
            try out.flush();
        }
        return .{ .text = try swarm_cmd.userText(arena, req), .swarm = req };
    }
    if (!opts.steer and userTurn(line)) swarm_cmd.arm(null);
    if (issue_cmd.promptFromLine(line)) |report| return .{ .text = try issue_cmd.userText(arena, report) };
    return null;
}

/// The ACP slash hook hands these lines to the turn instead of the command table.
pub fn startsTurn(line: []const u8) bool {
    return issue_cmd.promptFromLine(line) != null or swarm_cmd.runsTurn(line);
}
