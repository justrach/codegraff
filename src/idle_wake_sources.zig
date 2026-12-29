//! Idle auto-turn sources shared by the line REPL and graff acp.
//! Poll order: interactive-subagent, job idle-stop (#199),
//! schedule, then channel-worker. `subagent_interactive.takeWake` is engine-side
//! (job registry + session owner) — it does not need a TTY. The TTY-only path is
//! `stealIdleLine`, which the line REPL already calls separately.

const std = @import("std");
const Io = std.Io;

const channel_worker = @import("channel_worker.zig");
const job_notify = @import("job_notify.zig");
const schedule = @import("schedule.zig");
const subagent_interactive = @import("subagent_interactive.zig");
const turn_idle = @import("turn_idle.zig");

/// Single-fire poll used by every surface's idle callback. Waiting-for-input
/// gating stays in `turn_idle.waitingForInput`; this helper unifies which
/// sources run and in which order.
pub fn takeIdleWake(io: Io, session_name: []const u8, buf: []u8) ?[]const u8 {
    if (turn_idle.waitingForInput()) return null; // retain notices for the next human prompt
    if (subagent_interactive.takeWake(io, session_name, buf)) |t| return t;
    if (job_notify.takeIdleWake(io, buf)) |t| return t; // idle-stop waits for a real step boundary (#199)
    if (schedule.takeWake(io, buf)) |t| return t;
    return channel_worker.takeWake(io, buf);
}

fn sourcePin(src: []const u8, needle: []const u8) !usize {
    return std.mem.indexOf(u8, src, needle) orelse return error.MissingPin;
}

fn expectBefore(src: []const u8, earlier: []const u8, later: []const u8) !void {
    const a = try sourcePin(src, earlier);
    const b = try sourcePin(src, later);
    try std.testing.expect(a < b);
}

fn helperBody() []const u8 {
    const src = @embedFile("idle_wake_sources.zig");
    const start = std.mem.indexOf(u8, src, "pub fn takeIdleWake").?;
    const rest = src[start..];
    const end = std.mem.indexOf(u8, rest, "\n}").?;
    return rest[0 .. end + 1];
}

test "idle wake helper polls sources in priority order" {
    const body = helperBody();
    try expectBefore(body, "subagent_interactive.takeWake", "job_notify.takeIdleWake");
    try expectBefore(body, "job_notify.takeIdleWake", "schedule.takeWake");
    try expectBefore(body, "schedule.takeWake", "channel_worker.takeWake");
}

test "REPL and ACP idle callbacks delegate to the shared helper" {
    const helper = "idle_wake_sources.zig";
    const repl = @embedFile("readline.zig");
    const acp = @embedFile("acp_idle.zig");
    try std.testing.expect(std.mem.indexOf(u8, repl, helper) != null);
    try std.testing.expect(std.mem.indexOf(u8, acp, helper) != null);
    try std.testing.expect(std.mem.indexOf(u8, repl, "takeIdleWake(") != null);
    try std.testing.expect(std.mem.indexOf(u8, acp, "takeIdleWake(") != null);
}

test "ACP frontend exit runs finalizeSession like REPL" {
    const src = @embedFile("session_run.zig");
    const fn_start = std.mem.indexOf(u8, src, "pub fn runFrontendCommands").?;
    const body = src[fn_start..];
    const acp = try sourcePin(body, "runAcpCommand");
    const after_acp = body[acp..];
    const finalize = try sourcePin(after_acp, "finalizeSession(");
    const ret = try sourcePin(after_acp, "return true;");
    try std.testing.expect(finalize < ret);
    try std.testing.expect(std.mem.indexOf(u8, body[0..acp], "finalizeSession(") != null);
}

test "job notify wakes idle roots when not waiting for input" {
    turn_idle.resetForTest();
    defer turn_idle.resetForTest();
    const io = std.testing.io;
    var buf: [512]u8 = undefined;
    while (job_notify.takeIdleWake(io, &buf)) |_| {}
    job_notify.record(io, 99, 0, false, "true", false);
    const first = takeIdleWake(io, "s", &buf) orelse return error.ExpectedJob;
    try std.testing.expect(std.mem.indexOf(u8, first, "[job 99") != null);
    try std.testing.expect(takeIdleWake(io, "s", &buf) == null);
}
