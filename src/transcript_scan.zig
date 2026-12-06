//! Bounded reads of transcript files (#441). A transcript line is a whole
//! provider message, so neither a line nor a generation has a size a reader can
//! assume: generations from older builds exceed the cap, and single messages
//! run to megabytes. Every reader therefore goes through `scan`, which walks a
//! file through ONE fixed `chunk_bytes` buffer and reports each line's number,
//! offset, length and digest without ever holding the line. A caller that must
//! parse a line reads just that line with `readLine`, up to
//! `max_parse_line_bytes`, and gets a named error past it.
//!
//! The digest is the writer's (`transcript_writer.digest`), computed
//! incrementally: Wyhash's streaming form equals its one-shot form, and the
//! trailing '\r' a CRLF editor would add is held back and dropped exactly as
//! the one-shot path's trimEnd does.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// The one read buffer a scan uses, on the stack. The whole memory cost of a
/// pass, however long the file or its lines.
pub const chunk_bytes = 64 * 1024;

/// The longest line a reader will load to PARSE it (crash-tail recovery, ACP
/// replay). Longer lines are still counted, hashed and indexed by `scan`;
/// only loading one is refused, with `error.LineTooLong`. `pub var` so a test
/// can shrink it.
pub var max_parse_line_bytes: usize = 16 * 1024 * 1024;

pub const digest_seed: u64 = 0x441;

/// Why a file could not be scanned. Distinct, so "missing" (a session with no
/// transcript yet) never reads like "unreadable".
pub const ScanError = error{ Missing, Unreadable };

pub const Line = struct {
    /// 1-based among complete lines; a torn tail gets the next number.
    number: usize,
    offset: u64,
    /// Bytes before the '\n' (a '\r' included, as the index has always counted).
    len: u64,
    /// The writer's digest of the line with trailing '\r' removed.
    digest: u64,
    /// Nothing but '\r' (or nothing at all): the writer never produces one.
    empty: bool,
    /// Ended with '\n'. False only for a torn final line.
    complete: bool,
};

pub const Summary = struct { size: u64 = 0, lines: usize = 0, torn: bool = false };

/// Call `visit(ctx, line)` for every line from byte `start` (a line start) to
/// the end of `path`, numbering from `first_number`.
pub fn scan(io: Io, base: Io.Dir, path: []const u8, start: u64, first_number: usize, ctx: anytype, comptime visit: fn (@TypeOf(ctx), Line) void) ScanError!Summary {
    const f = base.openFile(io, path, .{}) catch |err| return if (err == error.FileNotFound) error.Missing else error.Unreadable;
    defer f.close(io);
    const stat = f.stat(io) catch return error.Unreadable;
    // Windows opens a directory as a file and reports it empty.
    if (stat.kind == .directory) return error.Unreadable;
    const size = stat.size;
    var buf: [chunk_bytes]u8 = undefined;
    var st: LineState = .{ .offset = start, .number = first_number };
    var pos: u64 = start;
    var out: Summary = .{ .size = size };
    while (pos < size) {
        const want: usize = @intCast(@min(buf.len, size - pos));
        const n = f.readPositionalAll(io, buf[0..want], pos) catch return error.Unreadable;
        if (n == 0) break; // shrank under us: stop at what was there
        var rest = buf[0..n];
        while (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
            st.feed(rest[0..nl]);
            visit(ctx, st.finish(true));
            out.lines += 1;
            rest = rest[nl + 1 ..];
        }
        st.feed(rest);
        pos += n;
    }
    if (st.len > 0) {
        out.torn = true;
        visit(ctx, st.finish(false));
    }
    return out;
}

const LineState = struct {
    hasher: std.hash.Wyhash = .init(digest_seed),
    offset: u64,
    number: usize,
    len: u64 = 0,
    pending_cr: u64 = 0, // trailing '\r's not yet hashed: dropped if the line ends here

    fn feed(self: *LineState, seg: []const u8) void {
        if (seg.len == 0) return;
        self.len += seg.len;
        const kept = std.mem.trimEnd(u8, seg, "\r");
        if (kept.len == 0) {
            self.pending_cr += seg.len;
            return;
        }
        const crs: [64]u8 = @splat(13); // "\r" x 64
        while (self.pending_cr > 0) {
            const k: usize = @intCast(@min(self.pending_cr, crs.len));
            self.hasher.update(crs[0..k]);
            self.pending_cr -= k;
        }
        self.hasher.update(kept);
        self.pending_cr = seg.len - kept.len;
    }

    fn finish(self: *LineState, complete: bool) Line {
        const line: Line = .{
            .number = self.number,
            .offset = self.offset,
            .len = self.len,
            .digest = self.hasher.final(),
            .empty = self.len == self.pending_cr,
            .complete = complete,
        };
        self.* = .{ .offset = self.offset + self.len + 1, .number = self.number + 1 };
        return line;
    }
};

pub const ReadLineError = error{ Missing, Unreadable, LineTooLong, OutOfMemory };

/// The bytes of one line, located by a scan. Refuses past `max_parse_line_bytes`.
pub fn readLine(io: Io, base: Io.Dir, gpa: Allocator, path: []const u8, line: Line) ReadLineError![]u8 {
    if (line.len > max_parse_line_bytes) return error.LineTooLong;
    const f = base.openFile(io, path, .{}) catch |err| return if (err == error.FileNotFound) error.Missing else error.Unreadable;
    defer f.close(io);
    const out = try gpa.alloc(u8, @intCast(line.len));
    errdefer gpa.free(out);
    const n = f.readPositionalAll(io, out, line.offset) catch return error.Unreadable;
    if (n != out.len) return error.Unreadable;
    return out;
}

/// The writer's digest of `m` serialized, without materializing the line: the
/// serializer writes into a small buffer that drains into the hash.
pub fn digestValue(m: std.json.Value) ?u64 {
    var buf: [1024]u8 = undefined;
    var h: Io.Writer.Hashing(std.hash.Wyhash) = .initHasher(.init(digest_seed), &buf);
    var s: std.json.Stringify = .{ .writer = &h.writer };
    s.write(m) catch return null;
    h.writer.flush() catch return null;
    return h.hasher.final();
}
