//! The sidecar index beside each transcript generation (#441): one row per
//! transcript line, `<owner>.transcript[.N].idx.jsonl`, appended right after
//! the line it describes and moved with it on rotation, rename and archive.
//!
//! A row: {"line":L,"offset":B,"bytes":N,"ts":ms,"head":sha,"branch":b,
//! "model":m,"trajectory":run_id}. `line` is 1-based within that generation,
//! `offset` is where the line starts and `bytes` its length without the
//! newline, so a reader can seek straight to it. Every key after `bytes` is
//! OPTIONAL: present only when it was known at write time. A row rebuilt from
//! the transcript alone (an older session, or a crash between the two appends)
//! carries `line`/`offset`/`bytes` and nothing else — never an invented time,
//! commit or model. Rows are self-describing, so a reader matches them to lines
//! by `line`, not by position, and a missing row only means missing metadata.
//!
//! The transcript itself is never touched here: the "one line = one provider
//! message, verbatim" rule is session_transcript.zig's and stays intact.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const files = @import("transcript_files.zig");
const scan = @import("transcript_scan.zig");

/// What a row may carry beyond its position. Null fields are left out.
pub const Meta = struct {
    ts_ms: ?i64 = null,
    head: ?[]const u8 = null,
    branch: ?[]const u8 = null,
    model: ?[]const u8 = null,
    trajectory: ?[]const u8 = null,
};

/// The metadata for rows written now: the clock, the checkout's HEAD under
/// `cwd_abs`, the model, and this run's trajectory id when trajectories are
/// being recorded (so the id always names a file that exists).
pub fn current(io: Io, arena: Allocator, model: []const u8, cwd_abs: ?[]const u8) Meta {
    var m: Meta = .{ .ts_ms = @import("util.zig").unixMs(io) };
    if (model.len > 0) m.model = model;
    if (cwd_abs) |abs| {
        const h = @import("git_head.zig").read(io, arena, abs);
        m.head = h.sha;
        m.branch = h.branch;
    }
    if (@import("trace.zig").g_traj != null) {
        const id: []const u8 = &@import("scoring.zig").g_run_id;
        for (id) |c| if (c != '0') {
            m.trajectory = arena.dupe(u8, id) catch null;
            break;
        };
    }
    return m;
}

/// Rows for consecutive lines of lengths `lens`, the first being line
/// `first_line` at byte `first_offset`.
pub fn rows(arena: Allocator, first_line: usize, first_offset: usize, lens: []const usize, meta: Meta) ![]const u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    var line = first_line;
    var offset = first_offset;
    for (lens) |len| {
        try writeRow(&aw.writer, line, offset, len, meta);
        line += 1;
        offset += len + 1;
    }
    return aw.toOwnedSlice();
}

/// One row and its newline.
pub fn writeRow(w: *Io.Writer, line: usize, offset: u64, len: u64, meta: Meta) Io.Writer.Error!void {
    var s: std.json.Stringify = .{ .writer = w };
    try s.beginObject();
    try s.objectField("line");
    try s.write(line);
    try s.objectField("offset");
    try s.write(offset);
    try s.objectField("bytes");
    try s.write(len);
    if (meta.ts_ms) |v| {
        try s.objectField("ts");
        try s.write(v);
    }
    inline for (.{ "head", "branch", "model", "trajectory" }) |key| {
        if (@field(meta, key)) |v| {
            try s.objectField(key);
            try s.write(v);
        }
    }
    try s.endObject();
    try w.writeByte('\n');
}

pub const Row = struct { line: usize, offset: usize, bytes: usize };

/// Position fields of one row; null when `text` is not a row.
pub fn parseRow(arena: Allocator, text: []const u8) ?Row {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return null;
    if (v != .object) return null;
    const get = struct {
        fn f(o: std.json.ObjectMap, k: []const u8) ?usize {
            const x = o.get(k) orelse return null;
            return if (x == .integer and x.integer >= 0) @intCast(x.integer) else null;
        }
    }.f;
    return .{
        .line = get(v.object, "line") orelse return null,
        .offset = get(v.object, "offset") orelse return null,
        .bytes = get(v.object, "bytes") orelse return null,
    };
}

/// What `repair` did. Every value is a normal result: the user's turn never
/// fails over the index, but each case is distinct so a test can assert it and
/// the caller can trace it.
pub const Outcome = enum {
    /// The index now reaches the end of the transcript's last complete line.
    ok,
    /// No transcript to index (a session that has not written yet).
    no_transcript,
    transcript_unreadable,
    /// The index exists but its tail could not be read or holds no row within
    /// `tail_window` bytes: left alone rather than duplicated from line 1.
    index_unreadable,
    /// The index claims bytes the transcript does not have.
    index_ahead,
    /// The index's last row does not end on a line boundary of the transcript.
    index_mismatch,
    /// Rows were computed but could not be appended.
    write_failed,
};

/// How much of an index's end `covered` reads to find its last row. Rows are
/// well under a kilobyte; a tail with no row in this window is unreadable.
pub const tail_window = 64 * 1024;
/// Rows are rendered into this fixed buffer and appended whenever it fills.
const row_buf_bytes = 64 * 1024;
/// A position-only row never exceeds this.
const max_bare_row = 96;

const Covered = struct { end: u64 = 0, next_line: usize = 1, torn: bool = false };

/// How far into the transcript the index reaches: the byte just past the last
/// indexed line's newline. Reads only the index's last `tail_window` bytes.
fn covered(io: Io, base: Io.Dir, idx_path: []const u8) ?Covered {
    const f = base.openFile(io, idx_path, .{}) catch |err| return if (err == error.FileNotFound) .{} else null;
    defer f.close(io);
    const size = (f.stat(io) catch return null).size;
    if (size == 0) return .{};
    var buf: [tail_window]u8 = undefined;
    const want: usize = @intCast(@min(size, buf.len));
    const n = f.readPositionalAll(io, buf[0..want], size - want) catch return null;
    const data = buf[0..n];
    var out: Covered = .{ .torn = data[data.len - 1] != '\n' };
    var end = data.len;
    while (end > 0) {
        const body = std.mem.trimEnd(u8, data[0..end], "\n");
        const nl = std.mem.lastIndexOfScalar(u8, body, '\n');
        // Without a newline before it, the first line in the window may be a
        // fragment of a longer one; only a whole file's first line is whole.
        if (nl == null and want < size) return null;
        const start = if (nl) |i| i + 1 else 0;
        if (parseRowBounded(body[start..])) |r| {
            out.end = r.offset + r.bytes + 1;
            out.next_line = r.line + 1;
            return out;
        }
        end = start;
    }
    return if (want < size) null else out; // a whole file of garbage: index from line 1
}

fn parseRowBounded(text: []const u8) ?Row {
    if (text.len > 4096) return null;
    var buf: [16 * 1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    return parseRow(fba.allocator(), text);
}

const Repair = struct {
    io: Io,
    base: Io.Dir,
    dir_rel: []const u8,
    idx_path: []const u8,
    buf: [row_buf_bytes]u8 = undefined,
    len: usize = 0,
    failed: bool = false,

    fn visit(self: *Repair, line: scan.Line) void {
        if (!line.complete or self.failed) return; // a torn tail gets a row once it is whole
        if (self.len + max_bare_row > self.buf.len) self.flush();
        var w: Io.Writer = .fixed(self.buf[self.len..]);
        writeRow(&w, line.number, line.offset, line.len, .{}) catch {
            self.failed = true;
            return;
        };
        self.len += w.end;
    }

    fn flush(self: *Repair) void {
        if (self.len == 0 or self.failed) return;
        if (@import("transcript_writer.zig").appendWhole(self.io, self.base, self.dir_rel, self.idx_path, self.buf[0..self.len]) == null) self.failed = true;
        self.len = 0;
    }
};

/// Bring `idx_path` level with `transcript_path` by appending position-only
/// rows for every complete line the index does not reach yet. A missing index
/// is built whole; an index that claims more than the transcript holds is left
/// alone rather than guessed at.
///
/// Memory: the scan's one `transcript_scan.chunk_bytes` buffer, the index's
/// `tail_window`, and one `row_buf_bytes` row buffer, all on the stack. The
/// transcript is never held, whatever its size or the length of its lines;
/// `arena` is not used for reading.
pub fn repair(io: Io, base: Io.Dir, arena: Allocator, dir_rel: []const u8, transcript_path: []const u8, idx_path: []const u8) Outcome {
    _ = arena;
    const st = base.statFile(io, transcript_path, .{}) catch |err| return if (err == error.FileNotFound) .no_transcript else .transcript_unreadable;
    const cov = covered(io, base, idx_path) orelse return .index_unreadable;
    if (cov.end > st.size) return .index_ahead;
    if (cov.end == st.size) return .ok;
    if (cov.end > 0 and !endsLine(io, base, transcript_path, cov.end)) return .index_mismatch;
    var r: Repair = .{ .io = io, .base = base, .dir_rel = dir_rel, .idx_path = idx_path };
    if (cov.torn) {
        r.buf[0] = '\n';
        r.len = 1;
    }
    _ = scan.scan(io, base, transcript_path, cov.end, cov.next_line, &r, Repair.visit) catch |err|
        return if (err == error.Missing) .no_transcript else .transcript_unreadable;
    if (r.len == 1 and cov.torn) r.len = 0; // no new rows: leave the torn row for the next pass
    r.flush();
    return if (r.failed) .write_failed else .ok;
}

/// True when the byte before `at` is a newline: the index stops on a line.
fn endsLine(io: Io, base: Io.Dir, path: []const u8, at: u64) bool {
    const f = base.openFile(io, path, .{}) catch return false;
    defer f.close(io);
    var b: [1]u8 = undefined;
    const n = f.readPositionalAll(io, &b, at - 1) catch return false;
    return n == 1 and b[0] == '\n';
}

/// The index path for a transcript generation.
pub fn pathFor(arena: Allocator, dir_rel: []const u8, owner: []const u8, gen: ?u32) ![]const u8 {
    return files.path(arena, dir_rel, .{ .owner = owner, .gen = gen, .idx = true });
}
