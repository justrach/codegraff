//! The interactive line REPL's terminal: one stdout cursor, what is known
//! about it, and a queue that lets other threads put chrome on the terminal
//! without touching the root agent's writer (ADR 0388).
//!
//! The root's stdout writer (`main.g_out`, the root agent's `out`) keeps its
//! buffer and is written only by the root's turn. Once the line REPL starts
//! (`activateLineRepl`), what it hands to the file goes through `Stdout`'s
//! drain, which writes under `term`, the one lock around the file. In every
//! other mode (`--json`, ACP, `-p`) the writer stays a plain file writer and
//! this module writes nothing. Every other writer of the terminal reaches it
//! only through this module:
//!
//! - **Notices** (`notice`): pool-thread pulses, MCP progress, retry chrome.
//!   Queued, never written by the caller. Written only at the start of a row,
//!   never while the steering row is open or while the prompt editor or the
//!   live Thinking block owns the rows below the cursor (`setHold`). At an
//!   idle, empty prompt the editor prints them above a fresh prompt.
//! - **Raw bytes** (`rawBytes`): the steering echo and `/debug` bash output.
//!   Queued, then written in order as soon as the terminal is free.
//! - **Spinner frames** (`lockTerm`): written under `term` by the spinner task.
//!
//! A producer takes `pending`, a spin lock around a memcpy, and nothing else:
//! it cannot block on the terminal, so Esc, cancel and steering stay live when
//! stdout stops draining. When a ring is full the oldest item is dropped and
//! the drop is reported on the terminal; a dropped echo item's steering-row
//! change is kept. `term` is a parking lock held for one write to the file at
//! a time, never across an await, join, sleep or subprocess wait, and nothing
//! but `pending` is taken while it is held, so it cannot join a cycle.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const checked = @import("checked.zig");
const bytes_mod = @import("console_bytes.zig");
const style = &@import("ansi.zig").style;

pub const Row = bytes_mod.Row;
pub const RowTracker = bytes_mod.RowTracker;

/// Queued notice lines. A notice is one dim line well under `line_bytes`.
pub const line_slots = 64;
pub const line_bytes = 256;
/// Queued raw bytes (echo keystrokes, /debug chunks split into slots).
pub const raw_slots = 128;
pub const raw_bytes = 256;

/// Who owns the rows below the cursor and draws them by relative moves.
pub const Hold = enum { prompt, thinking };

const Pending = struct {
    lines: bytes_mod.Ring(line_slots, line_bytes) = .{},
    raw: bytes_mod.Ring(raw_slots, raw_bytes) = .{},
};

/// The file and what is known about the cursor. Reached only under `term`.
pub const Term = struct {
    /// Zero-length buffer: every byte given to it goes straight to the file,
    /// so its mode and position are the terminal's one cursor.
    file: Io.File.Writer,
    row: RowTracker = .{},
    /// The live steering row is on screen (the spinner draws above it).
    steer_row: bool = false,
    /// A spinner frame occupies the current row.
    spinner_row: bool = false,

    /// Writes as much of `bytes` as the file takes and tracks the row. An
    /// error after some bytes went out is a short count, so the caller
    /// consumes exactly what reached the file; the next write reports it.
    pub fn write(t: *Term, bytes: []const u8) Io.Writer.Error!usize {
        var done: usize = 0;
        while (done < bytes.len) {
            done += Io.File.Writer.drain(&t.file.interface, &.{bytes[done..]}, 1) catch |err| {
                if (done == 0) return err;
                break;
            };
        }
        t.row.feed(bytes[0..done]);
        if (done != 0) t.spinner_row = false;
        return done;
    }

    pub fn writeAll(t: *Term, bytes: []const u8) Io.Writer.Error!void {
        if (try t.write(bytes) != bytes.len) return error.WriteFailed;
    }

    /// Writes all of `bytes` without changing the row state (spinner frames).
    pub fn writeTransient(t: *Term, bytes: []const u8) Io.Writer.Error!void {
        var rest = bytes;
        while (rest.len != 0) {
            const n = try Io.File.Writer.drain(&t.file.interface, &.{rest}, 1);
            rest = rest[n..];
        }
    }
};

pub const DrainerState = enum(u8) { idle, starting, running, failed, stopped };

pub const Console = struct {
    io: Io,
    term: checked.Locked(Term),
    pending: checked.Mutex(Pending),
    /// Bumped on every enqueue; the drainer sleeps on it as a futex word.
    wake: std.atomic.Value(u32) = .init(0),
    drainer_state: std.atomic.Value(DrainerState) = .init(.idle),
    drainer_stopped: Io.Event = .unset,
    stop_requested: std.atomic.Value(bool) = .init(false),
    hold_prompt: std.atomic.Value(bool) = .init(false),
    hold_thinking: std.atomic.Value(bool) = .init(false),
    /// Set by the thread that started the drainer; read only by `stop`.
    drainer: ?std.Thread = null,
    mode: Mode,

    pub const Mode = enum {
        /// The process console: the drainer lives until `quiesce`.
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
            .drainer_state = .init(if (mode == .manual or builtin.single_threaded) .failed else .idle),
            .mode = mode,
        };
    }

    /// Queues one notice line. It always ends in a newline: an overlong one
    /// is cut at a character boundary and closed with a reset and '\n'.
    pub fn line(self: *Console, bytes: []const u8) void {
        if (bytes.len == 0) return;
        var buf: [line_bytes]u8 = undefined;
        var text = bytes;
        if (text.len > line_bytes or text[text.len - 1] != '\n') {
            const tail_len = style.reset.len + 1;
            const keep = bytes_mod.cutPoint(text, line_bytes - tail_len);
            @memcpy(buf[0..keep], text[0..keep]);
            @memcpy(buf[keep..][0..style.reset.len], style.reset);
            buf[keep + style.reset.len] = '\n';
            text = buf[0 .. keep + tail_len];
        }
        const p = self.pending.lock();
        p.get().lines.push(text, .keep);
        p.release();
        self.kick();
    }

    /// Queues raw bytes in order, in slots cut only between characters and
    /// escape sequences. `row` applies once the last of them is on screen;
    /// an empty `bytes` still carries it.
    pub fn raw(self: *Console, bytes: []const u8, row: Row) void {
        var rest = bytes;
        const p = self.pending.lock();
        while (true) {
            const n = bytes_mod.cutPoint(rest, raw_bytes);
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
        if (comptime builtin.single_threaded) return;
        // `.starting` until the handle is stored, so `stop` cannot observe
        // `.running` and then miss the thread.
        if (self.drainer_state.cmpxchgStrong(.idle, .starting, .acq_rel, .acquire) != null) return;
        const t = std.Thread.spawn(.{}, drainerMain, .{self}) catch {
            // The root's own writes still deliver what is queued.
            self.drainer_state.store(.failed, .release);
            return;
        };
        if (self.mode == .detached) t.detach() else self.drainer = t;
        self.drainer_state.store(.running, .release);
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
        self.drainer_stopped.set(self.io);
        self.drainer_state.store(.stopped, .release);
    }

    /// Stops the drainer: joins a joinable one, waits briefly for a detached
    /// one (it may be inside a write to a terminal that stopped draining).
    pub fn stop(self: *Console) void {
        self.stop_requested.store(true, .release);
        _ = self.wake.fetchAdd(1, .release);
        self.io.futexWake(u32, &self.wake.raw, 1);
        var waited: usize = 0;
        while (self.drainer_state.load(.acquire) == .starting and waited < 100) : (waited += 1)
            self.io.sleep(.fromMilliseconds(5), .awake) catch break;
        if (self.drainer) |t| {
            t.join();
            self.drainer = null;
        } else if (self.drainer_state.load(.acquire) == .running) {
            const woke = blk: {
                self.drainer_stopped.waitTimeout(self.io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(500) } }) catch break :blk false;
                break :blk true;
            };
            if (woke) {
                while (self.drainer_state.load(.acquire) == .running) std.Thread.yield() catch {};
            }
        }
    }

    /// Writes whatever can be written now on the calling thread.
    pub fn drainNow(self: *Console) void {
        const g = self.term.lock(self.io);
        defer g.release(self.io);
        self.flushPendingLocked(g.get());
    }

    pub fn setHold(self: *Console, which: Hold, on: bool) void {
        switch (which) {
            .prompt => {
                self.hold_prompt.store(on, .release);
                // A new prompt means no Thinking block is open any more.
                if (on) self.hold_thinking.store(false, .release);
            },
            .thinking => self.hold_thinking.store(on, .release),
        }
        if (!on) self.kick();
    }

    fn held(self: *Console) bool {
        return self.hold_prompt.load(.acquire) or self.hold_thinking.load(.acquire);
    }

    pub fn hasLines(self: *Console) bool {
        const p = self.pending.lock();
        defer p.release();
        const s = p.get();
        return s.lines.count != 0 or s.lines.dropped != 0 or s.raw.dropped_bytes != 0;
    }

    /// The next notice line or drop report into `buf`, if any.
    fn takeLine(self: *Console, buf: *[line_bytes]u8) ?[]const u8 {
        const p = self.pending.lock();
        defer p.release();
        const s = p.get();
        if (s.raw.dropped_bytes != 0) {
            defer s.raw.dropped_bytes = 0;
            return std.fmt.bufPrint(buf, "{s}· {d} byte(s) of terminal output dropped while stdout was not draining{s}\n", .{ style.dim, s.raw.dropped_bytes, style.reset }) catch null;
        }
        if (s.lines.dropped != 0) {
            defer s.lines.dropped = 0;
            return std.fmt.bufPrint(buf, "{s}· {d} earlier notice(s) dropped{s}\n", .{ style.dim, s.lines.dropped, style.reset }) catch null;
        }
        const it = s.lines.pop(buf) orelse return null;
        return buf[0..it.len];
    }

    /// Raw bytes first, coalesced into few writes (they carry their own row
    /// handling), then notice lines while the cursor may take one.
    pub fn flushPendingLocked(self: *Console, t: *Term) void {
        var buf: [4096]u8 = undefined;
        while (true) {
            var n: usize = 0;
            var row: Row = .keep;
            const p = self.pending.lock();
            const carried = p.get().raw.takeCarry();
            while (p.get().raw.peekLen()) |len| {
                if (n + len > buf.len) break;
                const it = p.get().raw.pop(buf[n..]).?;
                n += it.len;
                if (it.row != .keep) {
                    row = it.row;
                    break;
                }
            }
            p.release();
            applyRow(t, carried);
            if (n == 0 and row == .keep and carried == .keep) break;
            t.writeAll(buf[0..n]) catch {};
            applyRow(t, row);
        }
        self.flushLinesLocked(t);
    }

    fn applyRow(t: *Term, row: Row) void {
        switch (row) {
            .keep => {},
            .on => t.steer_row = true,
            .off => t.steer_row = false,
        }
    }

    fn flushLinesLocked(self: *Console, t: *Term) void {
        var buf: [line_bytes]u8 = undefined;
        while (t.row.at_bol and !t.steer_row and !self.held()) {
            const text = self.takeLine(&buf) orelse break;
            // A spinner frame on this row: clear it, so the notice owns the
            // row and the next frame draws on the row below.
            if (t.spinner_row) t.writeTransient("\r\x1b[2K") catch {};
            t.writeAll(text) catch {};
        }
    }

    /// Root-side write: queued notices go in at the last line boundary
    /// inside `bytes`, never mid-row. Returns how many bytes reached the file.
    fn writeSplitting(self: *Console, t: *Term, bytes: []const u8) Io.Writer.Error!usize {
        if (bytes.len == 0) return 0;
        if (std.mem.lastIndexOfScalar(u8, bytes, '\n')) |nl| if (nl + 1 < bytes.len and self.hasLines()) {
            const head = try t.write(bytes[0 .. nl + 1]);
            if (head < nl + 1) return head;
            self.flushLinesLocked(t);
            return head + (t.write(bytes[nl + 1 ..]) catch 0);
        };
        const n = try t.write(bytes);
        self.flushLinesLocked(t);
        return n;
    }

    fn writeSplat(self: *Console, t: *Term, pattern: []const u8, splat: usize) Io.Writer.Error!usize {
        if (pattern.len == 0 or splat == 0) return 0;
        var chunk: [512]u8 = undefined;
        const per = if (pattern.len > chunk.len) 1 else chunk.len / pattern.len;
        if (pattern.len <= chunk.len) for (0..per) |k| @memcpy(chunk[k * pattern.len ..][0..pattern.len], pattern);
        var done: usize = 0;
        var left = splat;
        while (left != 0) {
            const k = @min(left, per);
            const piece = if (pattern.len > chunk.len) pattern else chunk[0 .. k * pattern.len];
            const n = self.writeSplitting(t, piece) catch |err| {
                if (done == 0) return err;
                return done;
            };
            done += n;
            if (n < piece.len) return done;
            left -= k;
        }
        return done;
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

    /// A spinner frame: transient, so it leaves the row state alone.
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

/// The process's stdout writer. A plain buffered file writer until the line
/// REPL attaches the console; after that its bytes reach the file only
/// through the console, under `term`.
pub const Stdout = struct {
    file: Io.File.Writer,
    console: ?*Console = null,

    const console_vtable: Io.Writer.VTable = .{ .drain = drain };

    pub fn init(io: Io, buffer: []u8) Stdout {
        return .{ .file = Io.File.stdout().writer(io, buffer) };
    }

    /// The writer, registered as the one `activateLineRepl` attaches to.
    pub fn register(self: *Stdout) *Io.Writer {
        process_stdout = self;
        return &self.file.interface;
    }

    /// Tests: a writer already attached to `c`.
    pub fn over(c: *Console, buffer: []u8) Stdout {
        var s: Stdout = .init(c.io, buffer);
        s.console = c;
        s.file.interface.vtable = &console_vtable;
        return s;
    }

    fn attach(self: *Stdout, c: *Console) void {
        self.file.interface.flush() catch {};
        // One cursor: the console's writer continues where this one stopped.
        c.term.unprotected.file.mode = self.file.mode;
        c.term.unprotected.file.pos = self.file.pos;
        self.console = c;
        self.file.interface.vtable = &console_vtable;
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const fw: *Io.File.Writer = @alignCast(@fieldParentPtr("interface", w));
        const self: *Stdout = @alignCast(@fieldParentPtr("file", fw));
        const c = self.console.?;
        const g = c.term.lock(c.io);
        defer g.release(c.io);
        const t = g.get();
        c.flushPendingLocked(t);
        const header = w.buffered();
        if (header.len != 0) {
            const written = try c.writeSplitting(t, header);
            if (written < header.len) return w.consume(written);
            _ = w.consumeAll();
        }
        var n: usize = 0;
        for (data, 0..) |bytes, i| {
            const last = i == data.len - 1;
            const want = if (last) bytes.len * splat else bytes.len;
            const got = (if (last) c.writeSplat(t, bytes, splat) else c.writeSplitting(t, bytes)) catch |err| {
                if (n == 0 and header.len == 0) return err;
                return n;
            };
            n += got;
            if (got < want) return n;
        }
        return n;
    }
};

var process_console: Console = undefined;
var installed_console: std.atomic.Value(?*Console) = .init(null);
var process_stdout: ?*Stdout = null;

/// Attaches the console to the process stdout for the interactive line REPL.
/// Root thread, before the REPL loop. `--json`, ACP, `-p` and hosted
/// frontends keep the plain writer, and the queue then writes nothing.
pub fn activateLineRepl(io: Io) void {
    const main_mod = @import("main.zig");
    if (main_mod.json_mode or main_mod.unattended or @import("engine_sink.zig").hosted_frontend) return;
    const s = process_stdout orelse return;
    if (installed() != null) return;
    process_console = .init(io, s.file.file, .detached);
    s.attach(&process_console);
    installed_console.store(&process_console, .release);
}

/// End of the line REPL: stop the drainer and write what is still queued, so
/// nothing is lost and no thread writes after the process starts to exit.
pub fn quiesce() void {
    const c = installed() orelse return;
    c.stop();
    c.hold_prompt.store(false, .release);
    c.hold_thinking.store(false, .release);
    // A detached drainer blocked in a write still holds this lock. Waiting
    // here would hang shutdown after `stop` already gave up.
    const g = c.term.tryLockNow() orelse return;
    defer g.release(c.io);
    const t = g.get();
    c.flushPendingLocked(t);
    if (!t.row.at_bol and c.hasLines()) {
        t.writeAll("\n") catch {};
        t.steer_row = false;
        c.flushPendingLocked(t);
    }
}

/// The process console once the line REPL has attached it.
pub fn installed() ?*Console {
    return installed_console.load(.acquire);
}

/// Test hook: point the process console at another console (or none).
pub fn setInstalledForTest(c: ?*Console) ?*Console {
    return installed_console.swap(c, .acq_rel);
}

/// Test hook: the registered process stdout (or none).
pub fn setStdoutForTest(s: ?*Stdout) ?*Stdout {
    defer process_stdout = s;
    return process_stdout;
}

/// A notice line from any thread. Queued in the line REPL; dropped in modes
/// without one; written to `g_out` in place only in unit tests that capture
/// it directly (no process stdout registered).
pub fn notice(bytes: []const u8) void {
    if (installed()) |c| return c.line(bytes);
    if (process_stdout == null) fallback(bytes);
}

/// Raw terminal bytes from any thread (steering echo, /debug bash output).
pub fn rawBytes(bytes: []const u8, row: Row) void {
    if (installed()) |c| return c.raw(bytes, row);
    if (process_stdout == null) fallback(bytes);
}

/// The prompt editor or the live Thinking block takes (or gives back) the
/// rows below the cursor; queued notices wait while either holds them.
pub fn setHold(which: Hold, on: bool) void {
    if (installed()) |c| c.setHold(which, on);
}

/// Notices are waiting for a row.
pub fn hasPendingLines() bool {
    const c = installed() orelse return false;
    return c.hasLines();
}

/// The prompt editor prints queued notices itself, through the root's
/// writer, above the fresh prompt it is about to draw.
pub fn writePendingLines(out: *Io.Writer) void {
    const c = installed() orelse return;
    var buf: [line_bytes]u8 = undefined;
    while (c.takeLine(&buf)) |text| out.writeAll(text) catch return;
}

fn fallback(bytes: []const u8) void {
    if (bytes.len == 0) return;
    const w = @import("main.zig").g_out orelse return;
    w.writeAll(bytes) catch return;
    w.flush() catch {};
}

test {
    _ = @import("console_bytes.zig");
    _ = @import("console_tests.zig");
    _ = @import("console_cursor_tests.zig");
}
