//! A steer or graff/agents request copies the live turn's output lock out of
//! the inbox and uses it after releasing the inbox mutex. The lock lives on
//! the turn's stack, so the turn must not return while a pump thread is
//! between that copy and its use.
const std = @import("std");
const Io = std.Io;
const Inbox = @import("acp_inbox.zig").Inbox;
const proto = @import("acp_protocol.zig");

const io = std.testing.io;

/// The turn's side of the test. `output_lock` stands in for LiveTurn.run's
/// stack local; it stays mapped after `returned` so a late use is recorded
/// rather than undefined.
const Turn = struct {
    inbox: *Inbox,
    out: *Io.Writer,
    output_lock: Io.Mutex = .init,
    in_window: std.atomic.Value(bool) = .init(false),
    ending: std.atomic.Value(bool) = .init(false),
    returned: std.atomic.Value(bool) = .init(false),
    late_use: std.atomic.Value(u32) = .init(0),
    steered: std.atomic.Value(u32) = .init(0),

    fn run(self: *Turn, wait_for_window: bool) void {
        self.inbox.setSteer(steer, self, self.out, &self.output_lock);
        self.inbox.begin();
        if (wait_for_window) {
            while (!self.in_window.load(.acquire)) sleepMs(1);
        }
        self.ending.store(true, .release);
        // LiveTurn.run's defers, in their order: end, then clear the target.
        self.inbox.end();
        self.inbox.clearSteer();
        self.returned.store(true, .release);
    }

    fn steer(ctx: *anyopaque, _: std.mem.Allocator, out: *Io.Writer, output_lock: *Io.Mutex, _: proto.Request, _: []const u8) bool {
        const self: *Turn = @ptrCast(@alignCast(ctx));
        if (self.returned.load(.acquire)) _ = self.late_use.fetchAdd(1, .acq_rel);
        output_lock.lockUncancelable(io);
        defer output_lock.unlock(io);
        out.writeAll("steered\n") catch return false;
        _ = self.steered.fetchAdd(1, .acq_rel);
        return true;
    }
};

var g_turn: ?*Turn = null;

/// Between the pump's copy and its use: let the turn start ending, then give
/// it time to return. A turn that can return here is the bug.
fn windowHook(_: *Inbox) void {
    const turn = g_turn.?;
    turn.in_window.store(true, .release);
    while (!turn.ending.load(.acquire)) sleepMs(1);
    var waited: u32 = 0;
    while (waited < 300 and !turn.returned.load(.acquire)) : (waited += 1) sleepMs(1);
    if (turn.returned.load(.acquire)) _ = turn.late_use.fetchAdd(1, .acq_rel);
}

fn sleepMs(ms: i64) void {
    io.sleep(.fromMilliseconds(ms), .awake) catch {};
}

const prompt_line = "{\"id\":7,\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"s\",\"prompt\":\"also run tests\"}}";
const agents_line = "{\"id\":8,\"method\":\"graff/agents\",\"params\":{\"action\":\"steer\",\"child\":\"999999\",\"text\":\"hurry\"}}";

fn forcedWindow(line: []const u8) !void {
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var reader: Io.Reader = .fixed("");
    var inbox: Inbox = .{ .gpa = std.testing.allocator, .io = io, .reader = &reader };
    defer inbox.deinit();
    var turn: Turn = .{ .inbox = &inbox, .out = &aw.writer };
    g_turn = &turn;
    defer g_turn = null;
    inbox.window_hook = windowHook;
    const thread = try std.Thread.spawn(.{}, Turn.run, .{ &turn, true });
    // Wait until the turn is live, then play the pump.
    while (true) {
        inbox.mutex.lockUncancelable(io);
        const live = inbox.active;
        inbox.mutex.unlock(io);
        if (live) break;
        sleepMs(1);
    }
    try inbox.accept(line);
    thread.join();
    try std.testing.expectEqual(@as(u32, 0), turn.late_use.load(.acquire));
    try std.testing.expect(turn.returned.load(.acquire));
    // The request was answered on the live path, not queued.
    try std.testing.expectEqual(@as(usize, 0), inbox.lines.items.len);
    try std.testing.expect(aw.written().len > 0);
}

test "a steer in flight keeps the turn from returning until it is done" {
    try forcedWindow(prompt_line);
}

test "a graff/agents request in flight keeps the turn from returning until it is done" {
    try forcedWindow(agents_line);
}

test "a steer that arrives after the turn cleared its target is queued for the next turn" {
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var reader: Io.Reader = .fixed("");
    var inbox: Inbox = .{ .gpa = std.testing.allocator, .io = io, .reader = &reader };
    defer inbox.deinit();
    var turn: Turn = .{ .inbox = &inbox, .out = &aw.writer };
    turn.run(false);
    try inbox.accept(prompt_line);
    try std.testing.expectEqual(@as(u32, 0), turn.steered.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), inbox.lines.items.len);
}

test "#2044: a pending steer prevents settlement; later prompts queue after the final" {
    // The prompt queued after sealing interrupts background waits. This test
    // has no next root turn to consume that process-wide signal.
    const pending = &@import("job_wait.zig").followup_pending;
    const saved = pending.load(.acquire);
    defer pending.store(saved, .release);
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var reader: Io.Reader = .fixed("");
    var inbox: Inbox = .{ .gpa = std.testing.allocator, .io = io, .reader = &reader };
    defer inbox.deinit();
    var turn: Turn = .{ .inbox = &inbox, .out = &aw.writer };
    inbox.setSteer(Turn.steer, &turn, &aw.writer, &turn.output_lock);
    defer inbox.clearSteer();
    inbox.begin();
    defer inbox.end();
    try std.testing.expect(@import("steer_now.zig").send("finish this too"));
    try std.testing.expect(!try inbox.tryFinishSteering());
    try inbox.accept(prompt_line);
    try std.testing.expectEqual(@as(u32, 1), turn.steered.load(.acquire));
    const entry = @import("turn_inbox.zig").popSteerSoft().?;
    defer std.heap.page_allocator.free(entry.text);
    try std.testing.expectEqualStrings("finish this too", entry.text);
    try std.testing.expect(try inbox.tryFinishSteering());
    try inbox.accept(prompt_line);
    try std.testing.expectEqual(@as(u32, 1), turn.steered.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), inbox.lines.items.len);
}

test "steers racing turn ends from several threads are each delivered or queued once" {
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var reader: Io.Reader = .fixed("");
    var inbox: Inbox = .{ .gpa = std.testing.allocator, .io = io, .reader = &reader };
    defer inbox.deinit();
    var turn: Turn = .{ .inbox = &inbox, .out = &aw.writer };
    const rounds = 200;
    const Pump = struct {
        fn run(in: *Inbox, sent: *std.atomic.Value(u32), stop: *std.atomic.Value(bool)) void {
            while (!stop.load(.acquire)) {
                in.accept(prompt_line) catch return;
                in.accept(agents_line) catch return;
                _ = sent.fetchAdd(1, .acq_rel);
            }
        }
    };
    var sent: std.atomic.Value(u32) = .init(0);
    var stop: std.atomic.Value(bool) = .init(false);
    const pumps = [_]std.Thread{
        try std.Thread.spawn(.{}, Pump.run, .{ &inbox, &sent, &stop }),
        try std.Thread.spawn(.{}, Pump.run, .{ &inbox, &sent, &stop }),
    };
    var i: usize = 0;
    while (i < rounds) : (i += 1) {
        turn.returned.store(false, .release);
        turn.run(false);
    }
    stop.store(true, .release);
    for (pumps) |t| t.join();
    try std.testing.expectEqual(@as(u32, 0), turn.late_use.load(.acquire));
    // Every prompt either steered a live turn or waits in the queue.
    var queued_prompts: u32 = 0;
    for (inbox.lines.items) |line| {
        if (std.mem.indexOf(u8, line, "session/prompt") != null) queued_prompts += 1;
    }
    try std.testing.expectEqual(sent.load(.acquire), turn.steered.load(.acquire) + queued_prompts);
}
