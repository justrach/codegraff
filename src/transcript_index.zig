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
        var s: std.json.Stringify = .{ .writer = &aw.writer };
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
        try aw.writer.writeByte('\n');
        line += 1;
        offset += len + 1;
    }
    return aw.toOwnedSlice();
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

const Covered = struct { end: usize = 0, next_line: usize = 1, torn: bool = false };

/// How far into the transcript the index reaches: the byte just past the last
/// indexed line's newline. Walks back past a torn or unparseable tail.
fn covered(io: Io, base: Io.Dir, arena: Allocator, idx_path: []const u8) ?Covered {
    const data = base.readFileAlloc(io, idx_path, arena, .limited(256 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return null,
    };
    var out: Covered = .{ .torn = data.len > 0 and data[data.len - 1] != '\n' };
    var end = data.len;
    while (end > 0) {
        const body = std.mem.trimEnd(u8, data[0..end], "\n");
        const start = if (std.mem.lastIndexOfScalar(u8, body, '\n')) |nl| nl + 1 else 0;
        if (parseRow(arena, body[start..])) |r| {
            out.end = r.offset + r.bytes + 1;
            out.next_line = r.line + 1;
            return out;
        }
        end = start;
    }
    return out;
}

/// Bring `idx_path` level with `transcript_path` by appending position-only
/// rows for every complete line the index does not reach yet. A missing index
/// is built whole; an index that claims more than the transcript holds is left
/// alone rather than guessed at. Returns false when it could not tell.
pub fn repair(io: Io, base: Io.Dir, arena: Allocator, dir_rel: []const u8, transcript_path: []const u8, idx_path: []const u8) bool {
    const st = base.statFile(io, transcript_path, .{}) catch |err| return err == error.FileNotFound;
    const size: usize = @intCast(st.size);
    const cov = covered(io, base, arena, idx_path) orelse return false;
    if (cov.end >= size) return cov.end == size;
    const f = base.openFile(io, transcript_path, .{}) catch return false;
    defer f.close(io);
    const tail = arena.alloc(u8, size - cov.end) catch return false;
    const n = f.readPositionalAll(io, tail, cov.end) catch return false;
    var lens: std.ArrayList(usize) = .empty;
    var rest = tail[0..n];
    while (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
        lens.append(arena, nl) catch return false;
        rest = rest[nl + 1 ..];
    }
    if (lens.items.len == 0) return true; // only a torn partial line: nothing to index yet
    const body = rows(arena, cov.next_line, cov.end, lens.items, .{}) catch return false;
    const data = if (cov.torn) std.mem.concat(arena, u8, &.{ "\n", body }) catch return false else body;
    return @import("transcript_writer.zig").appendWhole(io, base, dir_rel, idx_path, data) != null;
}

/// The index path for a transcript generation.
pub fn pathFor(arena: Allocator, dir_rel: []const u8, owner: []const u8, gen: ?u32) ![]const u8 {
    return files.path(arena, dir_rel, .{ .owner = owner, .gen = gen, .idx = true });
}
