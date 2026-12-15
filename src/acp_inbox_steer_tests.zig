//! A steer or graff/agents request copies the live turn's output lock out of
//! the inbox and uses it after releasing the inbox mutex. The lock lives on
//! the turn's stack, so the turn must not return while a pump thread is
//! between that copy and its use.
const std = @import("std");
const Io = std.Io;
const Inbox = @import("acp_inbox.zig").Inbox;
const proto = @import("acp_protocol.zig");

const Agent = @import("agent.zig").Agent;
const cancel_source = @import("cancel_source.zig");
const acp_ask = @import("acp_ask.zig");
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

test "ACP cancel interrupts active turn and does not cancel its successor" {
    var reader: Io.Reader = .fixed("");
    var inbox: Inbox = .{ .gpa = std.testing.allocator, .io = std.testing.io, .reader = &reader };
    defer inbox.deinit();
    defer Agent.esc_cancel.store(false, .release);
    try inbox.accept("{\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"s\"}}");
    Agent.esc_cancel.store(false, .release);
    inbox.begin();
    try inbox.accept("{\"method\":\"session/cancel\",\"params\":{\"sessionId\":\"other\"}}");
    try std.testing.expect(!Agent.esc_cancel.load(.acquire));
    try inbox.accept("{\"method\":\"session/cancel\",\"params\":{\"sessionId\":\"s\"}}");
    try std.testing.expect(Agent.esc_cancel.load(.acquire));
    inbox.end();
    Agent.esc_cancel.store(false, .release);
    try inbox.accept("{\"method\":\"session/cancel\"}");
    inbox.begin();
    try std.testing.expect(!Agent.esc_cancel.load(.acquire));
}

test "#1611 ACP lifecycle close and explicit Stop retain different cancellation sources" {
    var reader: Io.Reader = .fixed("");
    var inbox: Inbox = .{ .gpa = std.testing.allocator, .io = std.testing.io, .reader = &reader };
    defer inbox.deinit();
    defer cancel_source.clear();
    try inbox.accept("{\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"s\"}}");
    inbox.begin();
    try inbox.accept("{\"id\":9,\"method\":\"session/close\",\"params\":{\"sessionId\":\"s\"}}");
    try std.testing.expect(Agent.esc_cancel.load(.acquire));
    try std.testing.expectEqual(cancel_source.Source.acp_client, cancel_source.take(null));
    inbox.end();

    cancel_source.clear();
    try inbox.accept("{\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"s\"}}");
    inbox.begin();
    try inbox.accept("{\"method\":\"session/cancel\",\"params\":{\"sessionId\":\"s\",\"_meta\":{\"graff/cancelSource\":\"user\"}}}");
    try std.testing.expect(Agent.esc_cancel.load(.acquire));
    try std.testing.expectEqual(cancel_source.Source.acp_cancel, cancel_source.take(null));
}

test "session/answer fills the ask mailbox without queueing a line" {
    acp_ask.attach(std.testing.io, std.testing.allocator);
    defer acp_ask.detach();
    var reader: Io.Reader = .fixed("");
    var inbox: Inbox = .{ .gpa = std.testing.allocator, .io = std.testing.io, .reader = &reader };
    defer inbox.deinit();
    try inbox.accept("{\"method\":\"session/answer\",\"params\":{\"text\":\"pill\",\"cancelled\":false}}");
    try std.testing.expectEqual(@as(usize, 0), inbox.lines.items.len);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const got = try acp_ask.wait(arena_state.allocator());
    try std.testing.expectEqualStrings("pill", got.text);
}

test "session/answer ignores an empty non-cancelled reply" {
    acp_ask.attach(std.testing.io, std.testing.allocator);
    defer acp_ask.detach();
    var reader: Io.Reader = .fixed("");
    var inbox: Inbox = .{ .gpa = std.testing.allocator, .io = std.testing.io, .reader = &reader };
    defer inbox.deinit();
    try inbox.accept("{\"method\":\"session/answer\",\"params\":{\"text\":\"\",\"cancelled\":false}}");
    try std.testing.expect(acp_ask.reply("kept", false));
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const got = try acp_ask.wait(arena_state.allocator());
    try std.testing.expectEqualStrings("kept", got.text);
}

test "ACP cancellation before turn setup survives the reset" {
    var reader: Io.Reader = .fixed("");
    var inbox: Inbox = .{ .gpa = std.testing.allocator, .io = std.testing.io, .reader = &reader };
    defer inbox.deinit();
    defer Agent.esc_cancel.store(false, .release);
    try inbox.accept("{\"method\":\"session/prompt\"}");
    try inbox.accept("{\"method\":\"session/cancel\"}");
    Agent.esc_cancel.store(false, .release);
    inbox.begin();
    try std.testing.expect(Agent.esc_cancel.load(.acquire));
}

test "#1007 wait prefers a queued line over a poll tick" {
    var reader: Io.Reader = .fixed("");
    var inbox: Inbox = .{ .gpa = std.testing.allocator, .io = std.testing.io, .reader = &reader };
    defer inbox.deinit();
    inbox.tick = true;
    try inbox.accept("{\"method\":\"session/prompt\"}");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ev = (try inbox.wait(arena.allocator())) orelse return error.ExpectedLine;
    try std.testing.expect(ev == .line);
}

test "#1007 wait returns a tick when idle" {
    var reader: Io.Reader = .fixed("");
    var inbox: Inbox = .{ .gpa = std.testing.allocator, .io = std.testing.io, .reader = &reader };
    defer inbox.deinit();
    inbox.tick = true;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ev = (try inbox.wait(arena.allocator())) orelse return error.ExpectedTick;
    try std.testing.expect(ev == .tick);
}
