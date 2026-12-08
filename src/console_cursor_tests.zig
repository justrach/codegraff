//! console.zig (ADR 0388), review follow-ups: the row start survives escape
//! sequences, raw floods keep row markers and report drops, the steering row
//! and relative-cursor regions hold notices, short writes are consumed
//! exactly, other modes keep a plain writer, and exit drains the queue.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const console = @import("console.zig");
const Console = console.Console;
const main_mod = @import("main.zig");
const pipe_util = @import("console_test_pipe.zig");
const Pipe = pipe_util.Pipe;
const Collector = pipe_util.Collector;
const nowMs = pipe_util.nowMs;
const sleepMs = pipe_util.sleepMs;

const io = std.testing.io;
const gpa = std.testing.allocator;

test "a pulse during a turn that opens with a tool call reaches the terminal (row start survives escapes)" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest; // pipes, fcntl, /bin/sh
    var pipe = try Pipe.open();
    defer pipe.closeRead();
    defer pipe.closeWrite();
    var c: Console = .init(io, pipe.file(), .joinable);
    c.startDrainer();
    var buf: [256]u8 = undefined;
    var stdout: console.Stdout = .over(&c, &buf);
    const w = &stdout.file.interface;
    // The turn shape: the submitted prompt, readline's trailing restore
    // sequence flushed on its own by the empty stream tail, then a tool runs
    // with nothing else written.
    try w.writeAll("› run the build\r\n\r\n");
    try w.flush();
    try w.writeAll("\x1b[>4;0m");
    try w.flush();
    c.line("· bash still running · 15s\n"); // from the tool's thread
    sleepMs(300); // the drainer has had ample time; the root writes nothing
    c.stop();
    pipe.closeWrite();
    var collector: Collector = .{ .fd = pipe.read_fd };
    defer collector.finish(&pipe);
    try collector.start();
    collector.join();
    try std.testing.expectEqualStrings("› run the build\r\n\r\n\x1b[>4;0m· bash still running · 15s\n", collector.bytes.items);
}

test "a raw flood keeps the steering-row marker, reports the dropped bytes, and never splits a character" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest; // pipes, fcntl, /bin/sh
    var pipe = try Pipe.open();
    defer pipe.closeRead();
    defer pipe.closeWrite();
    var collector: Collector = .{ .fd = pipe.read_fd };
    defer collector.finish(&pipe);
    try collector.start();
    var c: Console = .init(io, pipe.file(), .manual);
    c.raw("\n↳ steer › ", .on); // the oldest item: dropped by the flood below
    var big: [console.raw_slots * console.raw_bytes]u8 = undefined;
    var i: usize = 0;
    while (i + 2 <= big.len) : (i += 2) @memcpy(big[i..][0..2], "é");
    c.raw(&big, .keep);
    c.drainNow();
    {
        const g = c.lockTerm();
        defer g.release();
        try std.testing.expect(g.steerRow()); // the marker's change survived its bytes
    }
    c.raw("\n", .off);
    c.drainNow();
    pipe.closeWrite();
    collector.join();
    const got = collector.bytes.items;
    try std.testing.expect(std.unicode.utf8ValidateSlice(got));
    try std.testing.expect(std.mem.indexOf(u8, got, "byte(s) of terminal output dropped") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "↳ steer") == null);
}

test "a notice never lands inside the steering row, and the row opens as one item" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest; // pipes, fcntl, /bin/sh
    var pipe = try Pipe.open();
    defer pipe.closeRead();
    defer pipe.closeWrite();
    var collector: Collector = .{ .fd = pipe.read_fd };
    defer collector.finish(&pipe);
    try collector.start();
    var c: Console = .init(io, pipe.file(), .manual);
    c.raw("\n", .on); // a row break that opens the steering row
    c.line("· held\n");
    c.drainNow();
    c.raw("↳ steer › hi  [queued · 1 waiting]\n", .off);
    c.drainNow();

    // startEcho queues the row break and its label as one item.
    const prev = console.setInstalledForTest(&c);
    defer _ = console.setInstalledForTest(prev);
    const repl_glue = @import("repl_glue.zig");
    repl_glue.resetSteerPartial();
    defer repl_glue.resetSteerPartial();
    c.drainNow();
    const Input = struct {
        bytes: []const u8,
        pub fn read(self: *@This(), b: []u8) usize {
            const n = @min(b.len, self.bytes.len);
            @memcpy(b[0..n], self.bytes[0..n]);
            self.bytes = self.bytes[n..];
            return n;
        }
        pub fn poll(_: *@This(), _: i32) bool {
            return false;
        }
    };
    var input: Input = .{ .bytes = "a" };
    _ = @import("agent_interrupt.zig").escPressedFrom(&input, true);
    {
        const p = c.pending.lock();
        defer p.release();
        try std.testing.expectEqual(@as(usize, 2), p.get().raw.count); // "\n↳ steer › " + "a"
    }
    pipe.closeWrite();
    collector.join();
    try std.testing.expectEqualStrings("\n↳ steer › hi  [queued · 1 waiting]\n· held\n", collector.bytes.items);
}

const PartialFile = struct {
    captured: [256]u8 = undefined,
    len: usize = 0,
    calls: usize = 0,

    var instance: PartialFile = .{};

    fn write(_: ?*anyopaque, _: Io.File, header: []const u8, data: []const []const u8, splat: usize, _: u64) Io.File.WritePositionalError!usize {
        const self = &instance;
        self.calls += 1;
        if (self.calls == 2) return error.InputOutput; // after a short first write
        const budget: usize = if (self.calls == 1) 5 else std.math.maxInt(usize);
        var n: usize = 0;
        n += take(self, header, budget - n);
        for (data, 0..) |b, k| {
            const reps = if (k == data.len - 1) splat else 1;
            for (0..reps) |_| n += take(self, b, budget - n);
        }
        return n;
    }

    fn take(self: *PartialFile, b: []const u8, room: usize) usize {
        const n = @min(b.len, room);
        @memcpy(self.captured[self.len..][0..n], b[0..n]);
        self.len += n;
        return n;
    }
};

test "a write that fails after a short write is not repeated: drain consumes what reached the file" {
    PartialFile.instance = .{};
    var vtable = io.vtable.*;
    vtable.fileWritePositional = PartialFile.write;
    const fake: Io = .{ .userdata = io.userdata, .vtable = &vtable };
    var c: Console = .init(io, Io.File.stdout(), .manual);
    c.term.unprotected.file.io = fake; // only the file writes are faked
    var buf: [64]u8 = undefined;
    var stdout: console.Stdout = .over(&c, &buf);
    const w = &stdout.file.interface;
    try w.writeAll("hello world\n");
    w.flush() catch {};
    w.flush() catch {};
    try std.testing.expectEqualStrings("hello world\n", PartialFile.instance.captured[0..PartialFile.instance.len]);
}

test "--json and ACP keep a plain writer: no console, no drainer, nothing queued or written" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest; // pipes, fcntl, /bin/sh
    var pipe = try Pipe.open();
    defer pipe.closeRead();
    defer pipe.closeWrite();
    var collector: Collector = .{ .fd = pipe.read_fd };
    defer collector.finish(&pipe);
    try collector.start();
    var buf: [64]u8 = undefined;
    var stdout: console.Stdout = .{ .file = pipe.file().writer(io, &buf) };
    const prev_stdout = console.setStdoutForTest(null);
    defer _ = console.setStdoutForTest(prev_stdout);
    const out = stdout.register();
    const prev_installed = console.setInstalledForTest(null);
    defer _ = console.setInstalledForTest(prev_installed);
    const saved = .{ main_mod.json_mode, main_mod.unattended };
    defer main_mod.json_mode, main_mod.unattended = saved;
    for ([_][2]bool{ .{ true, false }, .{ true, true }, .{ false, true } }) |mode| {
        main_mod.json_mode = mode[0]; // ACP sets json_mode; -p sets unattended
        main_mod.unattended = mode[1];
        console.activateLineRepl(io);
        try std.testing.expect(console.installed() == null);
        console.notice("· stray notice\n");
        console.rawBytes("stray echo", .on);
        @import("repl_glue.zig").resetSteerPartial(); // the --json mainloop calls this every turn
        try std.testing.expect(console.installed() == null);
    }
    try out.writeAll("{\"type\":\"done\"}\n");
    try out.flush();
    try std.testing.expect(stdout.console == null);
    pipe.closeWrite();
    collector.join();
    try std.testing.expectEqualStrings("{\"type\":\"done\"}\n", collector.bytes.items);
}

test "the prompt editor and the Thinking block hold notices; an idle empty prompt prints them above a fresh prompt" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest; // pipes, fcntl, /bin/sh
    var pipe = try Pipe.open();
    defer pipe.closeRead();
    defer pipe.closeWrite();
    var collector: Collector = .{ .fd = pipe.read_fd };
    defer collector.finish(&pipe);
    try collector.start();
    var c: Console = .init(io, pipe.file(), .manual);
    const prev = console.setInstalledForTest(&c);
    defer _ = console.setInstalledForTest(prev);
    var buf: [256]u8 = undefined;
    var stdout: console.Stdout = .over(&c, &buf);
    const w = &stdout.file.interface;

    // Thinking: the collapse rewinds these rows, so nothing goes in between.
    console.setHold(.thinking, true);
    c.line("· one\n");
    try w.writeAll("▼ Thinking\nreasoning row\n");
    try w.flush();
    c.drainNow();
    try w.writeAll("\x1b[2F\x1b[0J✓ Thought\n\n");
    try w.flush();
    console.setHold(.thinking, false);
    c.drainNow(); // now it may land

    // The prompt: a redraw moves by relative rows; notices wait for the
    // editor, which prints them above a fresh prompt while the input is empty.
    console.setHold(.prompt, true);
    try w.writeAll("› ");
    try w.flush();
    c.line("· job 3 idle 30m00s (npm run dev) · stops after 1h00m idle · /jobs keep 3 pins it\n");
    c.drainNow();
    const Agent = @import("agent.zig").Agent;
    var root: Agent = .{ .gpa = gpa, .arena = gpa, .io = io, .client = undefined, .provider = undefined, .messages = undefined, .sub = false, .label = "root", .out = w };
    var rstate: @import("input_util.zig").LineRender = .{ .rows = 2, .crow = 1 };
    var notices: @import("readline_prompt.zig").Notices = .{};
    notices.deliver(&root, w, "› ", false, &rstate);
    try std.testing.expectEqual(@as(usize, 1), rstate.rows);
    c.line("· later\n");
    notices.deliver(&root, w, "› ", false, &rstate); // within the gap: waits
    console.setHold(.prompt, false);
    try w.writeAll("go\r\n\r\n");
    try w.flush(); // Enter: the waiting notice lands after the submitted line
    pipe.closeWrite();
    collector.join();
    try std.testing.expectEqualStrings("▼ Thinking\nreasoning row\n\x1b[2F\x1b[0J✓ Thought\n\n· one\n› \r\x1b[2K· job 3 idle 30m00s (npm run dev) · stops after 1h00m idle · /jobs keep 3 pins it\n› go\r\n\r\n· later\n", collector.bytes.items);
}

test "quiesce stops the drainer and writes what is still queued" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest; // pipes, fcntl, /bin/sh
    var pipe = try Pipe.open();
    defer pipe.closeRead();
    defer pipe.closeWrite();
    var collector: Collector = .{ .fd = pipe.read_fd };
    defer collector.finish(&pipe);
    try collector.start();
    var c: Console = .init(io, pipe.file(), .joinable);
    const prev = console.setInstalledForTest(&c);
    defer _ = console.setInstalledForTest(prev);
    var buf: [64]u8 = undefined;
    var stdout: console.Stdout = .over(&c, &buf);
    try stdout.file.interface.writeAll("last row without a newline");
    try stdout.file.interface.flush();
    console.setHold(.prompt, true);
    c.line("· queued at exit\n");
    console.quiesce();
    try std.testing.expect(c.drainer_state.load(.acquire) != .running);
    pipe.closeWrite();
    collector.join();
    try std.testing.expectEqualStrings("last row without a newline\n· queued at exit\n", collector.bytes.items);
}

test "quiesce returns while a detached drainer is blocked on a full pipe" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    var pipe = try Pipe.open();
    defer pipe.closeWrite();
    defer pipe.closeRead();
    _ = try pipe.fill();
    var c: Console = .init(io, pipe.file(), .detached);
    const prev = console.setInstalledForTest(&c);
    defer _ = console.setInstalledForTest(prev);
    c.line("blocked\n");
    var spun: usize = 0;
    while (c.drainer_state.load(.acquire) != .running and spun < 100) : (spun += 1) sleepMs(5);
    sleepMs(30);
    const started = nowMs();
    console.quiesce();
    try std.testing.expect(nowMs() - started < 2000);
    pipe.closeRead();
    spun = 0;
    while (c.drainer_state.load(.acquire) == .running and spun < 100) : (spun += 1) sleepMs(5);
}

test "stop joins a drainer published during startup" {
    if (builtin.single_threaded or builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    var pipe = try Pipe.open();
    defer pipe.closeRead();
    defer pipe.closeWrite();
    var c: Console = .init(io, pipe.file(), .joinable);
    c.drainer_state.store(.starting, .release);
    var joined = std.atomic.Value(bool).init(false);
    const helper = try std.Thread.spawn(.{}, struct {
        fn run(target: *Console, flag: *std.atomic.Value(bool)) void {
            sleepMs(40);
            target.drainer = std.Thread.spawn(.{}, struct {
                fn body(f: *std.atomic.Value(bool)) void {
                    f.store(true, .release);
                }
            }.body, .{flag}) catch unreachable;
            target.drainer_state.store(.running, .release);
        }
    }.run, .{ &c, &joined });
    c.stop();
    helper.join();
    if (c.drainer) |t| t.join();
    try std.testing.expect(joined.load(.acquire));
    try std.testing.expect(c.drainer == null);
}
