//! Cooperative gate for the one live root turn. The model/approval/tool stays
//! on its original stack. Only a root execution boundary may park that stack;
//! a reader only sets intent, and cancellation always uses the ordinary latch.
const std = @import("std");
const Io = std.Io;
const Agent = @import("agent.zig").Agent;
const cancel = @import("cancel_source.zig");
const repl = @import("repl_glue.zig");
const proto = @import("acp_protocol.zig");
const journal = @import("operation_journal.zig");
const Recovery = @import("repl_checkpoint.zig").Control;
const Ctx = @import("mainloop.zig").Ctx;

pub const State = enum(u8) { idle, running, pause_requested, paused, cancelling };
pub const Snapshot = struct {
    state: State,
    active: bool,
    pauseRequested: bool,
    paused: bool,
    cancelled: bool,
    turn: u32,
    boundary: u32,
    pauses: u32,
};

var state: std.atomic.Value(State) = .init(.idle);
var turns: std.atomic.Value(u32) = .init(0);
var boundaries: std.atomic.Value(u32) = .init(0);
var pauses: std.atomic.Value(u32) = .init(0);
var last_cancelled: std.atomic.Value(bool) = .init(false);
var terminal: std.atomic.Value(bool) = .init(false);
var inspect_pending: std.atomic.Value(bool) = .init(false);

pub fn begin(surface: enum { terminal, acp }) void {
    last_cancelled.store(false, .release);
    terminal.store(surface == .terminal, .release);
    inspect_pending.store(false, .release);
    boundaries.store(0, .release);
    pauses.store(0, .release);
    _ = turns.fetchAdd(1, .acq_rel);
    state.store(.running, .release);
}

pub fn end() void {
    if (Agent.esc_cancel.load(.acquire)) last_cancelled.store(true, .release);
    state.store(.idle, .release);
    terminal.store(false, .release);
    flushInspect();
}

pub fn snapshot() Snapshot {
    const current = state.load(.acquire);
    const active = current != .idle;
    const cancelled = if (active) Agent.esc_cancel.load(.acquire) else last_cancelled.load(.acquire);
    const status: State = if (active and cancelled) .cancelling else current;
    return .{
        .state = status,
        .active = active,
        .pauseRequested = status == .pause_requested or status == .paused,
        .paused = status == .paused,
        .cancelled = cancelled,
        .turn = turns.load(.acquire),
        .boundary = boundaries.load(.acquire),
        .pauses = pauses.load(.acquire),
    };
}

fn pause() void {
    if (!Agent.esc_cancel.load(.acquire))
        _ = state.cmpxchgStrong(.running, .pause_requested, .acq_rel, .acquire);
}

fn unpause() void {
    // A request can reach its boundary concurrently with the resume.
    if (state.cmpxchgStrong(.pause_requested, .running, .acq_rel, .acquire) == .paused)
        _ = state.cmpxchgStrong(.paused, .running, .acq_rel, .acquire);
}

/// Callers must check Agent.esc_cancel **after** returning, even
/// for the very first tool in a batch. Do not hold an output or input lock.
pub fn boundary(io: std.Io) void {
    if (state.load(.acquire) == .idle) return;
    _ = boundaries.fetchAdd(1, .acq_rel);
    flushInspect();
    if (!snapshot().pauseRequested) return;
    const tty = terminal.load(.acquire);
    // While joining a tool batch the existing Esc watcher owns raw stdin.
    // Elsewhere the stream reader has stopped; take over only while parked.
    const read = tty and Agent.esc_watch_done.load(.acquire);
    const orig = if (read) Agent.rawNonblockStdin() orelse return cancel.cancelIfIdle(.none) else null;
    defer if (orig) |saved| Agent.restoreStdin(saved);
    while (!Agent.esc_cancel.load(.acquire) and state.cmpxchgStrong(.pause_requested, .paused, .acq_rel, .acquire) == null) {
        _ = pauses.fetchAdd(1, .acq_rel);
        journal.signal(io, .paused);
        if (tty) repl.steerEcho("\nPaused · Ctrl-P to resume · Esc to cancel · /checkpoint to inspect\n");
        while (state.load(.acquire) == .paused and !Agent.esc_cancel.load(.acquire)) {
            if (read and Agent.escPressed(true)) cancel.cancelFromStdin();
            flushInspect();
            if (!snapshot().paused) break;
            io.sleep(.fromMilliseconds(20), .awake) catch {
                cancel.cancelIfIdle(.none);
                break;
            };
        }
        if (Agent.esc_cancel.load(.acquire)) {
            last_cancelled.store(true, .release);
            journal.signal(io, .cancelled);
            return;
        }
        journal.signal(io, .resumed);
        if (tty) repl.steerEcho("\nResumed\n");
    }
}

/// Scanner holds steerLock. Pool-thread scans never touch the terminal writer.
pub fn ctrlP(echo: bool) void {
    if (!terminal.load(.acquire)) return;
    switch (snapshot().state) {
        .running => {
            pause();
            if (echo) repl.steerEchoUnlocked("\nPause requested · waiting for the next execution boundary\n");
        },
        .paused => unpause(),
        .pause_requested => {
            unpause();
            if (echo) repl.steerEchoUnlocked("\nPause request withdrawn\n");
        },
        else => {},
    }
}

fn describe(buf: []u8) []const u8 {
    const s = snapshot();
    return std.fmt.bufPrint(buf, "Checkpoint: {t} · turn {d} · boundary {d} · pauses {d}{s}\n", .{
        s.state, s.turn, s.boundary, s.pauses,
        if (s.cancelled) " · cancelled" else "",
    }) catch unreachable;
}

pub fn inspectInput(line: []const u8, echo: bool) bool {
    if (!terminal.load(.acquire)) return false;
    var words = std.mem.tokenizeAny(u8, line, " \t");
    if (!std.mem.eql(u8, words.next() orelse "", "/checkpoint")) return false;
    if (!std.mem.eql(u8, words.next() orelse "status", "status") or words.next() != null) return false;
    if (echo) {
        var buf: [160]u8 = undefined;
        repl.steerEchoUnlocked("\n");
        repl.steerEchoUnlocked(describe(&buf));
    } else inspect_pending.store(true, .release);
    return true;
}

fn flushInspect() void {
    if (!inspect_pending.swap(false, .acq_rel)) return;
    var buf: [160]u8 = undefined;
    repl.steerEcho(describe(&buf));
}

/// Recovery owns parsing, validation, saved-state inspection and the only opt-in.
/// A failed journal open must not enable Ctrl-P independently of checkpoints.
pub fn command(recovery: *Recovery, ctx: *Ctx, line: []const u8) !bool {
    if (!try recovery.command(ctx, line)) return false;
    try ctx.out.writeAll(if (recovery.enabled) "Ctrl-P on · pause/resume at the next execution boundary · Esc cancels\n" else "Ctrl-P off · /checkpoint on to enable pause/resume\n");
    try ctx.out.flush();
    return true;
}

pub fn runTerminal(recovery: *Recovery, ctx: *Ctx, text: []const u8) anyerror![]const u8 {
    const gated = recovery.enabled and ctx.interactive and !@import("main.zig").json_mode;
    if (gated) begin(.terminal);
    defer if (gated) end();
    return recovery.runTurn(ctx, text);
}

pub fn isControl(method: []const u8) bool {
    return std.mem.eql(u8, method, "graff/pause") or std.mem.eql(u8, method, "graff/resume") or std.mem.eql(u8, method, "graff/checkpoint");
}

/// The inbox holds its turn lock while processing a live request. A request
/// received while idle is read-only; never arm a pause for a successor.
pub fn rpc(out: *Io.Writer, req: proto.Request, session: ?[]const u8, live: bool, turn_id: ?[]const u8) !void {
    const field = @import("util.zig").strFieldObj;
    const params: std.json.Value = req.params orelse .null;
    const sid = if (params == .object) field(params.object, "sessionId") else null;
    if (sid == null) {
        if (req.id != null) try proto.writeError(out, req.id, -32602, "Invalid session ID");
        return;
    }
    if (session == null or !std.mem.eql(u8, sid.?, session.?)) return proto.writeUnknownSession(out, req.id, sid.?);
    if (params.object.contains("expectedTurnId") and
        (turn_id == null or !std.mem.eql(u8, field(params.object, "expectedTurnId") orelse "", turn_id.?)))
    {
        if (req.id != null) try proto.writeError(out, req.id, -32602, "StaleTurn");
        return;
    }
    if (live) {
        if (std.mem.eql(u8, req.method, "graff/pause")) pause();
        if (std.mem.eql(u8, req.method, "graff/resume")) unpause();
    }
    if (req.id != null) try proto.writeResult(out, req.id, snapshot());
}

test "live control opt-in follows the execution journal, including a failed open" {
    var out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var root: Agent = undefined;
    root.session_name = "invalid/name"; // rejected before any filesystem access
    var ctx: Ctx = undefined;
    ctx.root = &root;
    ctx.gpa = std.testing.allocator;
    ctx.io = std.testing.io;
    ctx.out = &out.writer;
    var recovery: Recovery = .{ .enabled = true };
    try std.testing.expect(try command(&recovery, &ctx, "/checkpoint off"));
    try std.testing.expect(!recovery.enabled);
    try std.testing.expect(try command(&recovery, &ctx, "/checkpoint on"));
    try std.testing.expect(!recovery.enabled);
    try std.testing.expect(try command(&recovery, &ctx, "/checkpoint"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.written(), "Checkpoint unavailable: InvalidSessionName"));
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, out.written(), "Ctrl-P off"));
}

test "live control idle requests never arm a future turn" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out: Io.Writer.Allocating = .init(arena.allocator());
    for ([_][]const u8{ "graff/pause", "graff/resume", "graff/checkpoint" }) |method| {
        var req = proto.parseRequest(arena.allocator(), "{\"id\":1,\"method\":\"\",\"params\":{\"sessionId\":\"s\"}}").?;
        req.method = method;
        try rpc(&out.writer, req, "s", false, null);
    }
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, out.written(), "\"state\":\"idle\""));
    cancel.clear();
    begin(.acp);
    defer end();
    try std.testing.expectEqual(State.running, snapshot().state);
}

test "live control Ctrl-P pauses once, resumes or cancels without starting the pending step" {
    const Probe = struct {
        stop: bool,
        waits: usize = 0,
        fn sleep(ctx: ?*anyopaque, _: Io.Timeout) Io.Cancelable!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.waits += 1;
            std.debug.assert(snapshot().paused);
            if (!inspectInput("/checkpoint status", true)) unreachable;
            if (self.stop or self.waits > 1) cancel.cancel(.esc_key) else ctrlP(false);
        }
    };
    const main = @import("main.zig");
    const prior_out = main.g_out;
    defer main.g_out = prior_out;
    const prior_watch = Agent.esc_watch_done.swap(false, .acq_rel);
    defer Agent.esc_watch_done.store(prior_watch, .release);
    defer cancel.clear();
    var table = std.testing.io.vtable.*;
    table.sleep = Probe.sleep;
    for ([_]bool{ false, true }) |stop| {
        var probe: Probe = .{ .stop = stop };
        var out: Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        main.g_out = &out.writer;
        cancel.clear();
        ctrlP(false);
        try std.testing.expect(!snapshot().pauseRequested);
        begin(.terminal);
        defer end();
        ctrlP(false);
        try std.testing.expectEqual(State.pause_requested, snapshot().state);
        boundary(.{ .userdata = &probe, .vtable = &table });
        try std.testing.expectEqual(@as(usize, 1), probe.waits);
        try std.testing.expectEqual(stop, Agent.esc_cancel.load(.acquire));
        if (stop) boundary(std.testing.io);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "Paused ·"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "Checkpoint: paused"));
        try std.testing.expectEqual(!stop, std.mem.indexOf(u8, out.written(), "Resumed") != null);
    }
}
