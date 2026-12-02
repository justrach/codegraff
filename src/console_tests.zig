//! console.zig (ADR 0388): the root's writer and other threads share one
//! terminal without sharing a writer; nothing that must stay responsive
//! waits on a terminal that stopped draining.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;
const console = @import("console.zig");
const Console = console.Console;
const main_mod = @import("main.zig");

const io = std.testing.io;
const gpa = std.testing.allocator;

const Pipe = struct {
    read_fd: posix.fd_t,
    write_fd: posix.fd_t,

    fn open() !Pipe {
        const fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
        return .{ .read_fd = fds[0], .write_fd = fds[1] };
    }

    fn file(p: Pipe) Io.File {
        return .{ .handle = p.write_fd, .flags = .{ .nonblocking = false } };
    }

    fn closeWrite(p: *Pipe) void {
        if (p.write_fd < 0) return;
        _ = posix.system.close(p.write_fd);
        p.write_fd = -1;
    }

    fn closeRead(p: *Pipe) void {
        if (p.read_fd < 0) return;
        _ = posix.system.close(p.read_fd);
        p.read_fd = -1;
    }

    /// Fills the pipe until a write would block, so the next blocking write
    /// to it waits until someone reads. Returns how many bytes it took.
    fn fill(p: Pipe) !usize {
        const fl = posix.system.fcntl(p.write_fd, posix.F.GETFL, @as(usize, 0));
        if (posix.errno(fl) != .SUCCESS) return error.Fcntl;
        const nonblock: usize = 1 << @bitOffsetOf(posix.O, "NONBLOCK");
        if (posix.errno(posix.system.fcntl(p.write_fd, posix.F.SETFL, @as(usize, @intCast(fl)) | nonblock)) != .SUCCESS) return error.Fcntl;
        defer _ = posix.system.fcntl(p.write_fd, posix.F.SETFL, @as(usize, @intCast(fl)));
        const block: [4096]u8 = @splat('#');
        var total: usize = 0;
        while (true) {
            const rc = posix.system.write(p.write_fd, &block, block.len);
            switch (posix.errno(rc)) {
                .SUCCESS => total += @intCast(rc),
                .AGAIN => return total,
                .INTR => continue,
                else => return error.Write,
            }
        }
    }
};

/// Reads a pipe to EOF on its own thread.
const Collector = struct {
    fd: posix.fd_t,
    bytes: std.ArrayList(u8) = .empty,
    thread: ?std.Thread = null,

    fn start(self: *Collector) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *Collector) void {
        var buf: [4096]u8 = undefined;
        while (true) {
            const rc = posix.system.read(self.fd, &buf, buf.len);
            switch (posix.errno(rc)) {
                .SUCCESS => {
                    const n: usize = @intCast(rc);
                    if (n == 0) return;
                    self.bytes.appendSlice(gpa, buf[0..n]) catch return;
                },
                .INTR => continue,
                else => return,
            }
        }
    }

    fn join(self: *Collector) void {
        if (self.thread) |t| t.join();
        self.thread = null;
    }

    fn deinit(self: *Collector) void {
        self.bytes.deinit(gpa);
    }
};

fn nowMs() i64 {
    return Io.Timestamp.now(io, .awake).toMilliseconds();
}

fn sleepMs(ms: u64) void {
    io.sleep(.fromMilliseconds(@intCast(ms)), .awake) catch {};
}

/// Builds `n` lines "· tag-i\n" one at a time into a notice.
fn noticeLine(buf: []u8, tag: usize, i: usize) []const u8 {
    return std.fmt.bufPrint(buf, "· notice {d}-{d}\n", .{ tag, i }) catch unreachable;
}

const producers = 8;
const per_producer = 8; // producers * per_producer == line_slots: no drops even if the root never ends a row

fn produce(c: *Console, tag: usize) void {
    var buf: [64]u8 = undefined;
    for (0..per_producer) |i| {
        c.line(noticeLine(&buf, tag, i));
        std.Thread.yield() catch {};
    }
}

test "notices from many threads arrive whole, in order and exactly once while the root streams" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest; // pipes, fcntl, /bin/sh
    comptime std.debug.assert(producers * per_producer <= console.line_slots);
    var pipe = try Pipe.open();
    defer pipe.closeRead();
    defer pipe.closeWrite();
    var collector: Collector = .{ .fd = pipe.read_fd };
    defer collector.deinit();
    try collector.start();

    var c: Console = .init(io, pipe.file(), .joinable);
    c.startDrainer();
    var buf: [4096]u8 = undefined;
    var stdout: console.Stdout = .over(&c, &buf);
    const w = &stdout.interface;

    var expected_root: std.ArrayList(u8) = .empty;
    defer expected_root.deinit(gpa);
    const rounds = 12;
    for (0..rounds) |round| {
        var threads: [producers]std.Thread = undefined;
        for (&threads, 0..) |*t, k| t.* = try std.Thread.spawn(.{}, produce, .{ &c, round * producers + k });
        // The root streams words, wrapping the way the markdown renderer
        // does: the newline rides at the front of the next flushed piece.
        for (0..60) |i| {
            var piece: [32]u8 = undefined;
            const text = std.fmt.bufPrint(&piece, "{s}r{d}w{d} ", .{ if (i % 7 == 6) "\n" else "", round, i }) catch unreachable;
            try w.writeAll(text);
            try expected_root.appendSlice(gpa, text);
            if (i % 3 == 0) try w.flush();
        }
        for (threads) |t| t.join();
        try w.writeAll("\n");
        try expected_root.append(gpa, '\n');
        try w.flush(); // at a row start: everything still queued goes out now
    }
    c.stop();
    c.drainNow();
    pipe.closeWrite();
    collector.join();

    // Split the terminal into rows: each is either one whole notice or a
    // root row; the root rows alone are exactly what the root wrote.
    var seen: [rounds * producers]usize = @splat(0);
    var root_rows: std.ArrayList(u8) = .empty;
    defer root_rows.deinit(gpa);
    var rows = std.mem.splitScalar(u8, collector.bytes.items, '\n');
    while (rows.next()) |row| {
        if (rows.peek() == null and row.len == 0) break;
        if (std.mem.startsWith(u8, row, "· notice ")) {
            var parts = std.mem.splitScalar(u8, row["· notice ".len..], '-');
            const tag = try std.fmt.parseInt(usize, parts.next().?, 10);
            const i = try std.fmt.parseInt(usize, parts.next().?, 10);
            try std.testing.expectEqual(seen[tag], i); // per producer, in order
            seen[tag] += 1;
            continue;
        }
        try std.testing.expect(std.mem.indexOf(u8, row, "notice") == null); // never mid-row
        try root_rows.appendSlice(gpa, row);
        try root_rows.append(gpa, '\n');
    }
    for (seen) |n| try std.testing.expectEqual(@as(usize, per_producer), n);
    try std.testing.expectEqualStrings(expected_root.items, root_rows.items);
}

test "single-threaded output through the console is byte-identical to the writes" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest; // pipes, fcntl, /bin/sh
    var pipe = try Pipe.open();
    defer pipe.closeRead();
    defer pipe.closeWrite();
    var collector: Collector = .{ .fd = pipe.read_fd };
    defer collector.deinit();
    try collector.start();
    var c: Console = .init(io, pipe.file(), .manual);
    var buf: [64]u8 = undefined; // small, so writes overflow and drain with data
    var stdout: console.Stdout = .over(&c, &buf);
    const w = &stdout.interface;
    var want: Io.Writer.Allocating = .init(gpa);
    defer want.deinit();
    for ([_]*Io.Writer{ w, &want.writer }) |out| {
        try out.writeAll("banner\n");
        try out.print("{s} {d} {x}\n", .{ "fmt", 42, 255 });
        try out.splatByteAll('-', 300);
        try out.writeAll("\n");
        try out.splatByteAll('x', 200);
        try out.flush();
        try out.writeVecAll(@constCast(&[_][]const u8{ "a", "", "bc\n", "d" }));
        try out.splatBytesAll("ab\n", 50);
        try out.writeAll("tail");
        try out.flush();
    }
    pipe.closeWrite();
    collector.join();
    try std.testing.expectEqualStrings(want.written(), collector.bytes.items);
}

test "a notice waits for the end of the row and goes in at the last line boundary" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest; // pipes, fcntl, /bin/sh
    var pipe = try Pipe.open();
    defer pipe.closeRead();
    defer pipe.closeWrite();
    var collector: Collector = .{ .fd = pipe.read_fd };
    defer collector.deinit();
    try collector.start();
    var c: Console = .init(io, pipe.file(), .manual);
    var buf: [256]u8 = undefined;
    var stdout: console.Stdout = .over(&c, &buf);
    const w = &stdout.interface;

    try w.writeAll("abc");
    try w.flush();
    c.line("· one\n");
    c.drainNow(); // mid-row: held
    try w.writeAll("def\nghi");
    try w.flush(); // goes in after "def\n", before "ghi"
    c.line("· two\n");
    try w.writeAll("\n");
    try w.flush();
    // A spinner frame on the row: the notice clears it first.
    const g = c.lockTerm();
    try std.testing.expect(g.frame("[spin]"));
    g.release();
    c.line("· three\n");
    c.drainNow();
    pipe.closeWrite();
    collector.join();
    try std.testing.expectEqualStrings("abcdef\n· one\nghi\n· two\n[spin]\r\x1b[2K· three\n", collector.bytes.items);
}

test "a flood past the queue drops the oldest notices and says how many" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest; // pipes, fcntl, /bin/sh
    var pipe = try Pipe.open();
    defer pipe.closeRead();
    defer pipe.closeWrite();
    var collector: Collector = .{ .fd = pipe.read_fd };
    defer collector.deinit();
    try collector.start();
    var c: Console = .init(io, pipe.file(), .manual);
    var buf: [256]u8 = undefined;
    var stdout: console.Stdout = .over(&c, &buf);
    try stdout.interface.writeAll("mid-row");
    try stdout.interface.flush();
    var line: [64]u8 = undefined;
    for (0..console.line_slots + 6) |i| c.line(noticeLine(&line, 0, i));
    try stdout.interface.writeAll("\n");
    try stdout.interface.flush();
    pipe.closeWrite();
    collector.join();
    const got = collector.bytes.items;
    try std.testing.expect(std.mem.startsWith(u8, got, "mid-row\n· 6 earlier notice(s) dropped\n· notice 0-6\n"));
    try std.testing.expect(std.mem.endsWith(u8, got, "· notice 0-69\n"));
    try std.testing.expectEqual(@as(usize, console.line_slots + 2), std.mem.count(u8, got, "\n"));
}

test "echo bytes keep their order and carry the steering row state" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest; // pipes, fcntl, /bin/sh
    var pipe = try Pipe.open();
    defer pipe.closeRead();
    defer pipe.closeWrite();
    var collector: Collector = .{ .fd = pipe.read_fd };
    defer collector.deinit();
    try collector.start();
    var c: Console = .init(io, pipe.file(), .manual);
    c.raw("\n", .on);
    c.raw("↳ steer › ", .keep);
    c.line("· held while the steering row is open\n");
    c.drainNow();
    {
        const g = c.lockTerm();
        defer g.release();
        try std.testing.expect(g.steerRow());
    }
    c.raw("hi  [queued · 1 waiting]\n", .keep);
    c.raw("", .off);
    c.drainNow();
    {
        const g = c.lockTerm();
        defer g.release();
        try std.testing.expect(!g.steerRow());
    }
    var big: [console.raw_bytes * 3 + 5]u8 = undefined;
    @memset(&big, 'z');
    c.raw(&big, .keep);
    c.drainNow();
    pipe.closeWrite();
    collector.join();
    const head = "\n↳ steer › hi  [queued · 1 waiting]\n· held while the steering row is open\n";
    try std.testing.expectEqualStrings(head, collector.bytes.items[0..head.len]);
    try std.testing.expectEqualStrings(&big, collector.bytes.items[head.len..]);
}

/// Holds the terminal blocked: the pipe is full and nobody reads it, and the
/// drainer is stuck writing a notice into it, holding the terminal lock.
const Blocked = struct {
    pipe: Pipe,
    console: Console,

    fn begin(self: *Blocked) !void {
        self.pipe = try Pipe.open();
        _ = try self.pipe.fill();
        self.console = .init(io, self.pipe.file(), .joinable);
        self.console.line("· the drainer blocks writing this\n");
        // Wait until the drainer is inside the write, holding the lock.
        const deadline = nowMs() + 5000;
        while (nowMs() < deadline) {
            if (self.console.term.tryLockNow()) |g| {
                g.release(io);
                sleepMs(1);
                continue;
            }
            return;
        }
        return error.DrainerNeverBlocked;
    }

    /// Unblocks the pipe and joins the drainer.
    fn end(self: *Blocked) void {
        var collector: Collector = .{ .fd = self.pipe.read_fd };
        defer collector.deinit();
        collector.start() catch {};
        self.console.stop();
        self.pipe.closeWrite();
        collector.join();
        self.pipe.closeRead();
    }
};

fn expectQuick(start_ms: i64) !void {
    try std.testing.expect(nowMs() - start_ms < 2000);
}

test "with the terminal blocked, notice and echo producers return at once (helpers, MCP progress, pulses)" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest; // pipes, fcntl, /bin/sh
    var b: Blocked = undefined;
    try b.begin();
    defer b.end();
    const prev = console.setInstalledForTest(&b.console);
    defer _ = console.setInstalledForTest(prev);
    const saved = .{ main_mod.json_mode, main_mod.unattended };
    defer main_mod.json_mode, main_mod.unattended = saved;
    main_mod.json_mode = false;
    main_mod.unattended = false;

    const t0 = nowMs();
    // Far more than the queue holds: producers drop, never wait.
    for (0..10 * console.line_slots) |i| @import("tool_pulse.zig").emitNotice(io, "· pulse {d}", .{i});
    for (0..10 * console.raw_slots) |_| @import("repl_glue.zig").steerEchoUnlocked("k");
    // MCP progress arrives on the reply reader while the server's lock is held.
    var sink: @import("mcp_notify.zig").Sink = .{ .server = "slow" };
    const progress = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":1,\"progress\":1,\"message\":\"tick\"}}";
    for (0..200) |_| try std.testing.expectEqual(@import("mcp_notify.zig").Kind.progress, @import("mcp_notify.zig").observe(&sink, io, progress));
    try expectQuick(t0);
}

test "with the terminal blocked, a writerless helper agent's events never touch it" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest; // pipes, fcntl, /bin/sh
    var b: Blocked = undefined;
    try b.begin();
    defer b.end();
    const prev = console.setInstalledForTest(&b.console);
    defer _ = console.setInstalledForTest(prev);
    const Agent = @import("agent.zig").Agent;
    var helper: Agent = .{
        .gpa = gpa,
        .arena = gpa,
        .io = io,
        .client = undefined,
        .provider = undefined,
        .messages = undefined,
        .sub = true,
        .label = "title",
        .out = null,
    };
    const sink = @import("engine_sink.zig").forAgent(&helper);
    const t0 = nowMs();
    for (0..200) |i| {
        sink.emit(io, .{ .job_completed = .{ .id = i, .exit_code = 0 } });
        sink.emit(io, .{ .stream_aborted = .stalled });
        sink.emit(io, .{ .stream_finished = {} });
    }
    try expectQuick(t0);
}

test "with the terminal blocked, Esc still kills a foreground command that is pulsing" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest; // pipes, fcntl, /bin/sh
    var b: Blocked = undefined;
    try b.begin();
    defer b.end();
    const prev = console.setInstalledForTest(&b.console);
    defer _ = console.setInstalledForTest(prev);
    const saved = .{ main_mod.json_mode, main_mod.unattended };
    defer main_mod.json_mode, main_mod.unattended = saved;
    main_mod.json_mode = false;
    main_mod.unattended = false;
    const Agent = @import("agent.zig").Agent;
    const was = Agent.esc_cancel.swap(false, .acq_rel);
    defer Agent.esc_cancel.store(was, .release);

    const Esc = struct {
        fn later() void {
            sleepMs(400);
            Agent.esc_cancel.store(true, .release);
        }
    };
    const presser = try std.Thread.spawn(.{}, Esc.later, .{});
    defer presser.join();
    var stream: @import("exec_bash_stream.zig").Ctx = .{ .io = io };
    var opts: @import("jobs.zig").CappedRunOptions = .{ .kill_process_tree = true, .pulse_first_ms = 20, .pulse_interval_ms = 20 };
    @import("exec_bash_stream.zig").attach(&opts, true, &stream);
    const t0 = nowMs();
    const run = try @import("process_runner.zig").runCappedWithOptions(gpa, io, &.{ "/bin/sh", "-c", "sleep 30" }, 1024, 1024, 0, opts);
    defer {
        gpa.free(run.stdout);
        gpa.free(run.stderr);
    }
    try std.testing.expect(run.cancelled);
    try std.testing.expect(nowMs() - t0 < 5000);
}

test "with the terminal blocked, a steer typed mid-turn is still read and queued" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest; // pipes, fcntl, /bin/sh
    var b: Blocked = undefined;
    try b.begin();
    defer b.end();
    const prev = console.setInstalledForTest(&b.console);
    defer _ = console.setInstalledForTest(prev);
    const repl_glue = @import("repl_glue.zig");
    const page = std.heap.page_allocator;
    defer {
        repl_glue.steerLock();
        for (main_mod.g_steer_queue.items) |e| page.free(e.text);
        main_mod.g_steer_queue.clearRetainingCapacity();
        repl_glue.steerUnlock();
        repl_glue.resetSteerPartial();
    }
    repl_glue.resetSteerPartial();
    const Input = struct {
        bytes: []const u8,
        pub fn read(self: *@This(), buf: []u8) usize {
            const n = @min(buf.len, self.bytes.len);
            @memcpy(buf[0..n], self.bytes[0..n]);
            self.bytes = self.bytes[n..];
            return n;
        }
        pub fn poll(_: *@This(), _: i32) bool {
            return false;
        }
    };
    const t0 = nowMs();
    var input: Input = .{ .bytes = "also run the tests\r" };
    try std.testing.expect(!@import("agent_interrupt.zig").escPressedFrom(&input, true)); // echo on
    var esc: Input = .{ .bytes = "\x1b" };
    try std.testing.expect(@import("agent_interrupt.zig").escPressedFrom(&esc, true));
    try expectQuick(t0);
    repl_glue.steerLock();
    defer repl_glue.steerUnlock();
    try std.testing.expectEqual(@as(usize, 1), main_mod.g_steer_queue.items.len);
    try std.testing.expectEqualStrings("also run the tests", main_mod.g_steer_queue.items[0].text);
}

test "a spinner stuck on a blocked terminal stalls neither producers nor the steer scanner" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest; // pipes, fcntl, /bin/sh
    var pipe = try Pipe.open();
    defer pipe.closeRead();
    defer pipe.closeWrite();
    _ = try pipe.fill();
    var c: Console = .init(io, pipe.file(), .joinable);
    const prev = console.setInstalledForTest(&c);
    defer _ = console.setInstalledForTest(prev);
    const Agent = @import("agent.zig").Agent;
    const was_stop = Agent.g_spin_stop.swap(false, .acq_rel);
    defer Agent.g_spin_stop.store(was_stop, .release);
    const spinner = try std.Thread.spawn(.{}, @import("agent_stream_render.zig").spinnerTask, .{io});
    // The spinner's first frame blocks inside the terminal lock.
    const deadline = nowMs() + 5000;
    while (nowMs() < deadline) {
        const g = c.term.tryLockNow() orelse break;
        g.release(io);
        sleepMs(1);
    }
    try std.testing.expect(c.term.tryLockNow() == null);

    const t0 = nowMs();
    for (0..1000) |i| {
        var line: [64]u8 = undefined;
        c.line(noticeLine(&line, 1, i));
        @import("repl_glue.zig").steerEcho("k"); // takes steerLock: the spinner no longer holds it
    }
    try expectQuick(t0);

    Agent.g_spin_stop.store(true, .release);
    var collector: Collector = .{ .fd = pipe.read_fd };
    defer collector.deinit();
    try collector.start();
    spinner.join();
    c.stop();
    pipe.closeWrite();
    collector.join();
    @import("repl_glue.zig").resetSteerPartial();
}

test "pool-thread producers never reach the root's writer" {
    // Source guard for the writers that used to share `main.g_out` across
    // threads: they hand bytes to the console instead.
    const files = .{
        .{ "tool_pulse.zig", @embedFile("tool_pulse.zig") },
        .{ "steer_input.zig", @embedFile("steer_input.zig") },
        .{ "agent_stream_render.zig", @embedFile("agent_stream_render.zig") },
    };
    inline for (files) |f| {
        const body = f[1][0 .. std.mem.indexOf(u8, f[1], "\ntest ") orelse f[1].len];
        if (std.mem.indexOf(u8, body, "_mod.g_out") != null or std.mem.indexOf(u8, body, "main.g_out") != null) {
            std.debug.print("{s} reaches main.g_out\n", .{f[0]});
            return error.TestUnexpectedResult;
        }
    }
    const glue = @embedFile("repl_glue.zig");
    const echo_at = std.mem.indexOf(u8, glue, "pub fn steerEchoUnlocked").?;
    const echo_body = glue[echo_at..][0..std.mem.indexOf(u8, glue[echo_at..], "\n}\n").?];
    try std.testing.expect(std.mem.indexOf(u8, echo_body, "g_out") == null);
    const bash = @embedFile("exec_bash_stream.zig");
    const line_repl_at = std.mem.indexOf(u8, bash, "// Line REPL: live bytes").?;
    const line_repl = bash[line_repl_at..][0..std.mem.indexOf(u8, bash[line_repl_at..], "\n}\n").?];
    try std.testing.expect(std.mem.indexOf(u8, line_repl, "g_out") == null);
}
