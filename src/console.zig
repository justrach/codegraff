//! The line REPL's terminal: one stdout cursor, its line state, and a queue
//! that lets other threads put chrome on the terminal without touching the
//! root agent's writer (ADR 0388).
//!
//! The root's stdout writer (`main.g_out`, the root agent's `out`) keeps its
//! buffer and is written only by the thread running the root's turn. What it
//! hands to the file goes through `Stdout.drain`, which writes under `term`,
//! the one lock around the file. Every other writer of the terminal reaches it
//! only through this module:
//!
//! - **Notices** (`line`): pool-thread pulses, MCP progress, retry chrome.
//!   Queued, never written by the caller. They land between whole lines: the
//!   drainer or the root's next write puts them on the terminal at a line
//!   boundary, and never while the cursor is mid-row.
//! - **Raw bytes** (`raw`): the steering echo and `/debug` live bash output.
//!   Queued, then written in order as soon as the terminal is free.
//! - **Spinner frames** (`lockTerm`): written under `term` by the spinner task.
//!
//! A producer takes `pending`, a spin lock around a memcpy, and nothing else:
//! it cannot block on the terminal, so Esc, cancel and steering stay live when
//! stdout stops draining. `term` is a parking lock held for one write to the
//! file at a time, never across an await, join, sleep or subprocess wait, and
//! nothing but `pending` is taken while it is held, so it cannot join a cycle.
//! A dedicated drainer thread delivers queued output while the root is idle.

const std = @import("std");
const Io = std.Io;
const checked = @import("checked.zig");

/// Queued notice lines. A notice is one dim line well under `line_bytes`.
pub const line_slots = 64;
pub const line_bytes = 256;
/// Queued raw bytes (echo keystrokes, /debug chunks split into slots).
pub const raw_slots = 128;
pub const raw_bytes = 256;

/// What a raw item says about the live steering row once it is on screen.
pub const Row = enum(u2) { keep, on, off };

pub fn Ring(comptime slots: usize, comptime bytes: usize) type {
    return struct {
        data: [slots][bytes]u8 = undefined,
        lens: [slots]u16 = @splat(0),
        rows: [slots]Row = @splat(.keep),
        head: usize = 0,
        count: usize = 0,
        /// Items pushed out by a full ring since the last `takeDropped`.
        dropped: u32 = 0,

        const Self = @This();
        pub const Item = struct { len: usize, row: Row };

        /// Copies `text` (at most `bytes` of it) in; a full ring drops its
        /// oldest item and counts it.
        pub fn push(self: *Self, text: []const u8, row: Row) void {
            if (self.count == slots) {
                self.head = (self.head + 1) % slots;
                self.count -= 1;
                self.dropped +|= 1;
            }
            const i = (self.head + self.count) % slots;
            const n = @min(text.len, bytes);
            @memcpy(self.data[i][0..n], text[0..n]);
            self.lens[i] = @intCast(n);
            self.rows[i] = row;
            self.count += 1;
        }

        /// Moves the oldest item into `out`.
        pub fn pop(self: *Self, out: *[bytes]u8) ?Item {
            if (self.count == 0) return null;
            const n = self.lens[self.head];
            @memcpy(out[0..n], self.data[self.head][0..n]);
            const item: Item = .{ .len = n, .row = self.rows[self.head] };
            self.head = (self.head + 1) % slots;
            self.count -= 1;
            return item;
        }

        pub fn takeDropped(self: *Self) u32 {
            defer self.dropped = 0;
            return self.dropped;
        }
    };
}

const Pending = struct {
    lines: Ring(line_slots, line_bytes) = .{},
    raw: Ring(raw_slots, raw_bytes) = .{},
};

/// The file and what is known about the cursor. Reached only under `term`.
pub const Term = struct {
    /// Zero-length buffer: every byte given to it goes straight to the file,
    /// so its mode and position are the terminal's one cursor.
    file: Io.File.Writer,
    /// The last byte that reached the file ended a line.
    at_bol: bool = true,
    /// The live steering row is on screen (the spinner draws above it).
    steer_row: bool = false,
    /// A spinner frame occupies the current row.
    spinner_row: bool = false,

    /// Writes all of `bytes` and records whether they ended a line.
    pub fn writeAll(t: *Term, bytes: []const u8) Io.Writer.Error!void {
        try t.writeTransient(bytes);
        if (bytes.len != 0) {
            t.at_bol = bytes[bytes.len - 1] == '\n';
            t.spinner_row = false;
        }
    }

    /// Writes all of `bytes` without changing the line state.
    pub fn writeTransient(t: *Term, bytes: []const u8) Io.Writer.Error!void {
        var rest = bytes;
        while (rest.len != 0) {
            const n = try Io.File.Writer.drain(&t.file.interface, &.{rest}, 1);
            rest = rest[n..];
        }
    }
};

pub const DrainerState = enum(u8) { idle, running, failed, stopped };

pub const Console = struct {
    io: Io,
    term: checked.Locked(Term),
    pending: checked.Mutex(Pending),
    /// Bumped on every enqueue; the drainer sleeps on it as a futex word.
    wake: std.atomic.Value(u32) = .init(0),
    drainer_state: std.atomic.Value(DrainerState) = .init(.idle),
    stop_requested: std.atomic.Value(bool) = .init(false),
    /// Set by the thread that started the drainer; read only by `stop`.
    drainer: ?std.Thread = null,
    mode: Mode,

    pub const Mode = enum {
        /// The process console: the drainer lives as long as the process.
        detached,
        /// Tests: `stop` joins the drainer.
        joinable,
        /// Tests: no drainer; output moves only on the root's writes and
        /// `drainNow`.
        manual,
    };

    pub fn init(io: Io, file: Io.File, mode: Mode) Console {
        return .{
            .io = io,
            .term = .init(.{ .file = file.writer(io, &.{}) }),
            .pending = .init(.{}),
            .drainer_state = .init(if (mode == .manual) .failed else .idle),
            .mode = mode,
        };
    }

    /// Queues one whole notice line (it should end in '\n').
    pub fn line(self: *Console, bytes: []const u8) void {
        if (bytes.len == 0) return;
        const p = self.pending.lock();
        p.get().lines.push(bytes, .keep);
        p.release();
        self.kick();
    }

    /// Queues raw bytes, split into slots, in order. `row` applies once the
    /// last of them is on screen; an empty `bytes` still carries it.
    pub fn raw(self: *Console, bytes: []const u8, row: Row) void {
        var rest = bytes;
        const p = self.pending.lock();
        while (true) {
            const n = @min(rest.len, raw_bytes);
            p.get().raw.push(rest[0..n], if (n == rest.len) row else .keep);
            rest = rest[n..];
            if (rest.len == 0) break;
        }
        p.release();
        self.kick();
    }

    fn kick(self: *Console) void {
        _ = self.wake.fetchAdd(1, .release);
        if (self.drainer_state.load(.acquire) == .idle) self.startDrainer();
        self.io.futexWake(u32, &self.wake.raw, 1);
    }

    pub fn startDrainer(self: *Console) void {
        if (self.drainer_state.cmpxchgStrong(.idle, .running, .acq_rel, .acquire) != null) return;
        const t = std.Thread.spawn(.{}, drainerMain, .{self}) catch {
            // The root's own writes still deliver what is queued.
            self.drainer_state.store(.failed, .release);
            return;
        };
        if (self.mode == .detached) t.detach() else self.drainer = t;
    }

    fn drainerMain(self: *Console) void {
        while (!self.stop_requested.load(.acquire)) {
            const seen = self.wake.load(.acquire);
            const g = self.term.lock(self.io);
            self.flushPendingLocked(g.get());
            g.release(self.io);
            if (self.stop_requested.load(.acquire)) break;
            self.io.futexWaitUncancelable(u32, &self.wake.raw, seen);
        }
        self.drainer_state.store(.stopped, .release);
    }

    /// Stops and joins a non-detached drainer (tests).
    pub fn stop(self: *Console) void {
        self.stop_requested.store(true, .release);
        _ = self.wake.fetchAdd(1, .release);
        self.io.futexWake(u32, &self.wake.raw, 1);
        if (self.drainer) |t| t.join();
        self.drainer = null;
    }

    /// Writes whatever can be written now on the calling thread.
    pub fn drainNow(self: *Console) void {
        const g = self.term.lock(self.io);
        defer g.release(self.io);
        self.flushPendingLocked(g.get());
    }

    fn hasLines(self: *Console) bool {
        const p = self.pending.lock();
        defer p.release();
        return p.get().lines.count != 0 or p.get().lines.dropped != 0;
    }

    /// Raw bytes first (they carry their own row handling), then notice lines
    /// while the cursor is at the start of a row. Write errors drop the item:
    /// a closed or failing stdout must not wedge the queue.
    pub fn flushPendingLocked(self: *Console, t: *Term) void {
        var buf: [raw_bytes]u8 = undefined;
        while (true) {
            const p = self.pending.lock();
            const item = p.get().raw.pop(&buf);
            _ = p.get().raw.takeDropped();
            p.release();
            const it = item orelse break;
            t.writeAll(buf[0..it.len]) catch {};
            switch (it.row) {
                .keep => {},
                .on => t.steer_row = true,
                .off => t.steer_row = false,
            }
        }
        self.flushLinesLocked(t);
    }

    fn flushLinesLocked(self: *Console, t: *Term) void {
        var buf: [line_bytes]u8 = undefined;
        while (t.at_bol) {
            const p = self.pending.lock();
            const dropped = p.get().lines.takeDropped();
            const item = if (dropped == 0) p.get().lines.pop(&buf) else null;
            p.release();
            const len = if (dropped != 0)
                (std.fmt.bufPrint(&buf, "{s}· {d} earlier notice(s) dropped{s}\n", .{ style.dim, dropped, style.reset }) catch break).len
            else if (item) |it| it.len else break;
            // A spinner frame on this row: clear it, so the notice owns the
            // row and the next frame draws on the row below.
            if (t.spinner_row) t.writeTransient("\r\x1b[2K") catch {};
            t.writeAll(buf[0..len]) catch {};
        }
    }

    /// Root-side write of `bytes`: queued notices go in at the last line
    /// boundary inside them, never mid-row.
    fn writeSplitting(self: *Console, t: *Term, bytes: []const u8) Io.Writer.Error!void {
        if (bytes.len == 0) return;
        if (std.mem.lastIndexOfScalar(u8, bytes, '\n')) |nl| if (nl + 1 < bytes.len and self.hasLines()) {
            try t.writeAll(bytes[0 .. nl + 1]);
            self.flushLinesLocked(t);
            return t.writeAll(bytes[nl + 1 ..]);
        };
        try t.writeAll(bytes);
        self.flushLinesLocked(t);
    }

    fn writeSplat(self: *Console, t: *Term, pattern: []const u8, splat: usize) Io.Writer.Error!void {
        if (pattern.len == 0 or splat == 0) return;
        if (pattern.len > 128) {
            for (0..splat) |_| try self.writeSplitting(t, pattern);
            return;
        }
        var chunk: [512]u8 = undefined;
        const per = chunk.len / pattern.len;
        for (0..per) |k| @memcpy(chunk[k * pattern.len ..][0..pattern.len], pattern);
        var left = splat;
        while (left != 0) {
            const k = @min(left, per);
            try self.writeSplitting(t, chunk[0 .. k * pattern.len]);
            left -= k;
        }
    }

    /// The spinner's access to the terminal: one frame per hold.
    pub fn lockTerm(self: *Console) TermGuard {
        return .{ .console = self, .guard = self.term.lock(self.io) };
    }
};

pub const TermGuard = struct {
    console: *Console,
    guard: checked.Locked(Term).Guard,

    pub fn steerRow(self: TermGuard) bool {
        return self.guard.get().steer_row;
    }

    /// A spinner frame: transient, so it leaves the line state alone.
    pub fn frame(self: TermGuard, bytes: []const u8) bool {
        const t = self.guard.get();
        t.writeTransient(bytes) catch return false;
        t.spinner_row = true;
        return true;
    }

    /// The sequence that clears the spinner's row.
    pub fn clearFrame(self: TermGuard, bytes: []const u8) void {
        const t = self.guard.get();
        t.writeTransient(bytes) catch {};
        t.spinner_row = false;
    }

    pub fn release(self: TermGuard) void {
        self.guard.release(self.console.io);
    }
};

/// The root's stdout writer: a buffered `Io.Writer` whose bytes reach the
/// file only through the console, under `term`.
pub const Stdout = struct {
    interface: Io.Writer,
    console: *Console,

    const vtable: Io.Writer.VTable = .{ .drain = drain };

    /// Installs the process console on stdout (once) and returns the root's
    /// writer over `buffer`.
    pub fn init(io: Io, buffer: []u8) Stdout {
        return over(install(io), buffer);
    }

    pub fn over(console: *Console, buffer: []u8) Stdout {
        return .{ .console = console, .interface = .{ .vtable = &vtable, .buffer = buffer } };
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *Stdout = @alignCast(@fieldParentPtr("interface", w));
        const c = self.console;
        const g = c.term.lock(c.io);
        defer g.release(c.io);
        const t = g.get();
        c.flushPendingLocked(t);
        try c.writeSplitting(t, w.buffered());
        _ = w.consumeAll();
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try c.writeSplitting(t, bytes);
            n += bytes.len;
        }
        const last = data[data.len - 1];
        try c.writeSplat(t, last, splat);
        return n + last.len * splat;
    }
};

const style = &@import("ansi.zig").style;

var process_console: Console = undefined;
var installed_console: std.atomic.Value(?*Console) = .init(null);

/// Sets up the process console on stdout. Idempotent.
pub fn install(io: Io) *Console {
    if (installed_console.load(.acquire)) |c| return c;
    process_console = .init(io, Io.File.stdout(), .detached);
    installed_console.store(&process_console, .release);
    return &process_console;
}

/// The process console once main has installed it on stdout. Unit tests that
/// capture output through a writer of their own leave it unset.
pub fn installed() ?*Console {
    return installed_console.load(.acquire);
}

/// Test hook: point the process console at another console (or none).
pub fn setInstalledForTest(c: ?*Console) ?*Console {
    return installed_console.swap(c, .acq_rel);
}

/// A notice line from any thread. Without an installed console (unit tests
/// capturing `main.g_out` directly) it is written to `g_out` in place.
pub fn notice(bytes: []const u8) void {
    if (installed()) |c| return c.line(bytes);
    fallback(bytes);
}

/// Raw terminal bytes from any thread (steering echo, /debug bash output).
pub fn rawBytes(bytes: []const u8, row: Row) void {
    if (installed()) |c| return c.raw(bytes, row);
    fallback(bytes);
}

fn fallback(bytes: []const u8) void {
    if (bytes.len == 0) return;
    const w = @import("main.zig").g_out orelse return;
    w.writeAll(bytes) catch return;
    w.flush() catch {};
}

test {
    _ = @import("console_tests.zig");
}
