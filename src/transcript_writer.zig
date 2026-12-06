//! One append-only transcript and what is already on disk for it (#441). The
//! rules — one line per message, verbatim, identified by a MULTISET of digests
//! so a compaction's reordering never re-appends the tail — are stated in
//! session_transcript.zig's header; this is their implementation, shared by
//! the root session (one process-wide Writer) and each subagent (one Writer
//! apiece, subagent_transcript.zig).

const std = @import("std");
const Io = std.Io;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

const files = @import("transcript_files.zig");
const index = @import("transcript_index.zig");
const scan = @import("transcript_scan.zig");

/// Where a row's metadata comes from: the model that produced the turn, and
/// the checkout whose HEAD to stamp (null = the base dir's own path).
pub const Source = struct { model: []const u8 = "", cwd_abs: ?[]const u8 = null };

/// Ceiling on ONE generation. Before a line that would take the live file past
/// it, the file is renamed to the next numbered generation and a fresh one is
/// started, so a batch is split across generations at message boundaries and
/// never a message within one. The real bound per generation is therefore
/// max(cap_bytes, the largest single line + 1): a message larger than the cap
/// sits alone in its generation, verbatim. Generations written by older builds
/// (which rotated per batch) can exceed even that, and every reader is bounded
/// regardless (transcript_scan.zig). Nothing is ever dropped, so this bounds a
/// file, not the session. `pub var` so a test can shrink it.
pub var cap_bytes: usize = 16 * 1024 * 1024;

/// How the last attach read back the live generation. Named so a test and the
/// trace can tell a new session (`no_file`) from one that could not be read.
pub const SeedOutcome = enum { not_attached, seeded, no_file, unreadable };

// Process state outlives every session in it (session_writer.zig's #365
// reason), so it is charged to the page allocator, never a session's gpa.
const state_gpa = std.heap.page_allocator;

pub const Writer = struct {
    dir_buf: [512]u8 = undefined,
    dir_len: usize = 0, // 0 = nothing attached
    owner_buf: [256]u8 = undefined,
    owner_len: usize = 0,
    /// How many lines carry each digest, across every generation written or
    /// seeded in this process.
    counts: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    total: usize = 0, // lines accounted for
    /// This many messages of the CURRENT history are accounted for, and
    /// `anchor` is the digest the last of them had when that became true. If
    /// it still does, nothing before it moved (the fast path in `collect`).
    seen_len: usize = 0,
    anchor: u64 = 0,
    bytes: usize = 0, // size of the live generation
    lines: usize = 0, // lines in the live generation
    /// False when the live file could not be read back, so its line count is
    /// unknown: rows are then left out rather than numbered wrong, and the
    /// next attach rebuilds them from the file.
    lines_known: bool = true,
    /// What the last attach found: seeding, and the first index repair that
    /// was not `.ok` (or `.ok`). For the caller's trace.
    seed_outcome: SeedOutcome = .not_attached,
    index_outcome: index.Outcome = .ok,
    /// Rotated generation numbers on disk, ascending.
    gens: std.ArrayListUnmanaged(u32) = .empty,

    pub fn dir(self: *const Writer) []const u8 {
        return self.dir_buf[0..self.dir_len];
    }

    pub fn owner(self: *const Writer) []const u8 {
        return self.owner_buf[0..self.owner_len];
    }

    pub fn isAttached(self: *const Writer, dir_rel: []const u8, name: []const u8) bool {
        return self.dir_len > 0 and std.mem.eql(u8, self.dir(), dir_rel) and std.mem.eql(u8, self.owner(), name);
    }

    pub fn detach(self: *Writer) void {
        self.counts.deinit(state_gpa);
        self.gens.deinit(state_gpa);
        self.* = .{};
    }

    /// Point the writer at `dir_rel`/`name` without touching its state: the
    /// files moved, the lines in them did not change (the rename's case).
    pub fn retarget(self: *Writer, dir_rel: []const u8, name: []const u8) bool {
        if (dir_rel.len > self.dir_buf.len or name.len > self.owner_buf.len or dir_rel.len == 0) return false;
        @memcpy(self.dir_buf[0..dir_rel.len], dir_rel);
        self.dir_len = dir_rel.len;
        @memcpy(self.owner_buf[0..name.len], name);
        self.owner_len = name.len;
        return true;
    }

    /// Rebuild the state from disk for a transcript this writer was not on. A
    /// resumed conversation is the case that matters: its history is restored
    /// whole, and every message in it is already a line.
    pub fn attach(self: *Writer, io: Io, base: Io.Dir, arena: Allocator, dir_rel: []const u8, name: []const u8) void {
        if (self.isAttached(dir_rel, name)) return;
        self.detach();
        if (!self.retarget(dir_rel, name)) return;
        for (files.generations(io, base, arena, dir_rel, name)) |n| self.gens.append(state_gpa, n) catch {};
        self.seed(io, base, arena);
        self.repairIndexes(io, base, arena);
    }

    /// Older sessions have no index, and a crash between the two appends
    /// leaves one short: rebuild what the transcript alone can give. The live
    /// generation is checked every attach (cheap when level: one stat and the
    /// index's last row); a rotated one only when its index is missing.
    fn repairIndexes(self: *Writer, io: Io, base: Io.Dir, arena: Allocator) void {
        for (self.gens.items) |n| {
            const ip = index.pathFor(arena, self.dir(), self.owner(), n) catch continue;
            if (base.statFile(io, ip, .{})) |_| continue else |_| {}
            const tp = files.path(arena, self.dir(), .{ .owner = self.owner(), .gen = n }) catch continue;
            self.noteIndex(index.repair(io, base, arena, self.dir(), tp, ip));
        }
        const tp = self.livePath(arena) catch return;
        const ip = index.pathFor(arena, self.dir(), self.owner(), null) catch return;
        self.noteIndex(index.repair(io, base, arena, self.dir(), tp, ip));
    }

    fn noteIndex(self: *Writer, outcome: index.Outcome) void {
        if (outcome == .no_transcript) return; // a session that has not written yet: normal
        if (self.index_outcome == .ok) self.index_outcome = outcome;
    }

    /// The outcome worth tracing from the last attach, or null when all was well.
    pub fn attachProblem(self: *const Writer) ?[]const u8 {
        if (self.seed_outcome == .unreadable) return "seed_unreadable";
        if (self.index_outcome != .ok) return @tagName(self.index_outcome);
        return null;
    }

    pub fn livePath(self: *const Writer, arena: Allocator) ![]const u8 {
        return files.path(arena, self.dir(), .{ .owner = self.owner() });
    }

    /// Every generation's path, oldest first, the live one last.
    pub fn allPaths(self: *const Writer, arena: Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (self.gens.items) |n| try out.append(arena, try files.path(arena, self.dir(), .{ .owner = self.owner(), .gen = n }));
        try out.append(arena, try self.livePath(arena));
        return out.items;
    }

    /// Append every message in `items` not already in the transcript. Never
    /// fails the caller: every error is a skip, and a skipped append costs a
    /// duplicate line on the next one, never a lost message.
    pub fn record(self: *Writer, io: Io, base: Io.Dir, arena: Allocator, items: []const Value, src: Source) void {
        if (self.dir_len == 0 or items.len == 0) return;
        var pending: std.ArrayList(Line) = .empty;
        self.collect(arena, items, &pending);
        // A batch that never reached the disk leaves the cursor alone, so the
        // next save writes it instead of stepping over it.
        if (pending.items.len > 0 and !self.flush(io, base, arena, pending.items, src)) return;
        self.seen_len = items.len;
        self.anchor = scan.digestValue(items[items.len - 1]) orelse 0;
    }

    /// The fast path is the one every ordinary turn takes: the accounted-for
    /// prefix is still in place — proven by re-digesting its LAST message — so
    /// everything after it is new by construction. The slow path (first append,
    /// or after a rewrite) tallies the history's digests in order and writes a
    /// message only once its running tally passes the lines already on disk.
    fn collect(self: *Writer, arena: Allocator, items: []const Value, out: *std.ArrayList(Line)) void {
        if (self.seen_len > 0 and self.seen_len <= items.len and lastMatches(arena, items[self.seen_len - 1], self.anchor)) {
            for (items[self.seen_len..]) |m| push(arena, out, m);
            return;
        }
        var seen: std.AutoHashMapUnmanaged(u64, u32) = .empty; // arena-owned, dies with the save
        for (items) |m| {
            const text = serialize(arena, m) orelse continue;
            const h = digest(text);
            const e = seen.getOrPut(arena, h) catch return;
            e.value_ptr.* = (if (e.found_existing) e.value_ptr.* else 0) + 1;
            if (e.value_ptr.* <= (self.counts.get(h) orelse 0)) continue; // this copy is already a line
            out.append(arena, .{ .text = text, .hash = h }) catch return;
        }
    }

    /// Read back the digests of the lines already in the live generation. A
    /// line IS the serialized message, so hashing it reproduces the digest the
    /// writer recorded. An unreadable file seeds nothing: duplicated lines,
    /// never a lost one.
    ///
    /// Streamed through transcript_scan's fixed buffer, so any size of file and
    /// any length of line seeds fully; the only memory that grows is `counts`,
    /// one entry per distinct message, which the writer keeps anyway. A stray
    /// '\r' from an editor that rewrote the file with CRLF is dropped before
    /// hashing, or every line would stop matching.
    fn seed(self: *Writer, io: Io, base: Io.Dir, arena: Allocator) void {
        const p = self.livePath(arena) catch {
            self.seed_outcome = .unreadable;
            self.lines_known = false;
            return;
        };
        const sum = scan.scan(io, base, p, 0, 1, self, seedLine) catch |err| {
            self.seed_outcome = if (err == error.Missing) .no_file else .unreadable;
            if (err != error.Missing) self.lines_known = false;
            return;
        };
        self.bytes = @intCast(sum.size);
        self.lines = sum.lines;
        self.seed_outcome = .seeded;
    }

    fn seedLine(self: *Writer, line: scan.Line) void {
        // A torn tail is hashed too (its bytes are a line until the next
        // append), but only complete lines count toward the index numbering.
        if (!line.empty) self.bump(line.digest);
    }

    fn bump(self: *Writer, h: u64) void {
        const e = self.counts.getOrPut(state_gpa, h) catch return;
        e.value_ptr.* = (if (e.found_existing) e.value_ptr.* else 0) + 1;
        self.total += 1;
    }

    /// Write `pending`, rotating before any line that would take a non-empty
    /// generation past the cap. If a later segment fails after an earlier one
    /// landed, the fast-path cursor is dropped so the next save re-collects
    /// against the digests (which include what landed) instead of resending it.
    fn flush(self: *Writer, io: Io, base: Io.Dir, arena: Allocator, pending: []const Line, src: Source) bool {
        var i: usize = 0;
        var rotate_failed = false;
        while (i < pending.len) {
            var j = i;
            var seg: usize = 0;
            while (j < pending.len) : (j += 1) {
                const n = pending[j].text.len + 1;
                if (!rotate_failed and self.bytes + seg > 0 and self.bytes +| seg +| n > cap_bytes) break;
                seg += n;
            }
            if (j == i) {
                self.rotate(io, base, arena);
                rotate_failed = self.bytes > 0; // could not rotate: append past the cap rather than lose lines
                continue;
            }
            if (!self.append(io, base, arena, pending[i..j], src)) {
                if (i > 0) self.seen_len = 0;
                return false;
            }
            i = j;
        }
        return true;
    }

    fn append(self: *Writer, io: Io, base: Io.Dir, arena: Allocator, pending: []const Line, src: Source) bool {
        var buf: std.ArrayList(u8) = .empty;
        for (pending) |line| {
            buf.appendSlice(arena, line.text) catch return false;
            buf.append(arena, '\n') catch return false;
        }
        const p = self.livePath(arena) catch return false;
        const size = appendWhole(io, base, self.dir(), p, buf.items) orelse return false;
        self.writeRows(io, base, arena, pending, size - buf.items.len, src);
        self.bytes = size;
        self.lines += pending.len;
        for (pending) |line| self.bump(line.hash); // only now: these bytes are on disk
        return true;
    }

    /// The index rows for lines just appended at `start`. After the transcript
    /// write, never before: a row must not describe a line that is not there.
    /// A failure here costs only metadata; the next attach rebuilds positions.
    fn writeRows(self: *Writer, io: Io, base: Io.Dir, arena: Allocator, pending: []const Line, start: usize, src: Source) void {
        if (!self.lines_known) return;
        const lens = arena.alloc(usize, pending.len) catch return;
        for (pending, lens) |line, *len| len.* = line.text.len;
        const cwd_abs: ?[]const u8 = src.cwd_abs orelse (base.realPathFileAlloc(io, ".", arena) catch null);
        const meta = index.current(io, arena, src.model, cwd_abs);
        const data = index.rows(arena, self.lines + 1, start, lens, meta) catch return;
        const ip = index.pathFor(arena, self.dir(), self.owner(), null) catch return;
        _ = appendWhole(io, base, self.dir(), ip, data);
    }

    /// At the cap the live generation is RENAMED to the next unused number,
    /// never trimmed in place and never renamed over an earlier generation.
    /// Head-truncation would be an in-place rewrite of the history — the
    /// failure this file exists to fix — and replacing an older generation
    /// would drop the session's oldest lines with no trace. A rename that
    /// refuses a taken name is one atomic syscall: every line ever written
    /// stays a line somewhere, under a name the model greps like the live one.
    fn rotate(self: *Writer, io: Io, base: Io.Dir, arena: Allocator) void {
        const live = self.livePath(arena) catch return;
        var next: u32 = if (self.gens.items.len > 0) self.gens.items[self.gens.items.len - 1] + 1 else 1;
        var tries: usize = 0;
        while (tries < 64) : ({
            tries += 1;
            next += 1;
        }) {
            const target = files.path(arena, self.dir(), .{ .owner = self.owner(), .gen = next }) catch return;
            files.movePreserve(io, base, live, target) catch |err| switch (err) {
                error.PathAlreadyExists => continue, // a generation this process never saw: skip past it
                else => return,
            };
            self.gens.append(state_gpa, next) catch {};
            self.rotateIndex(io, base, arena, next);
            self.bytes = 0;
            self.lines = 0;
            self.lines_known = true;
            // The digests stay: they identify messages, not file offsets, so a
            // message in a rotated generation is still not re-appended.
            return;
        }
    }

    /// The live index follows its transcript to generation `n`. If it cannot,
    /// it is removed rather than left describing a file that moved, and
    /// generation `n`'s index is rebuilt from the transcript on the spot.
    fn rotateIndex(self: *Writer, io: Io, base: Io.Dir, arena: Allocator, n: u32) void {
        const live = index.pathFor(arena, self.dir(), self.owner(), null) catch return;
        const gen = index.pathFor(arena, self.dir(), self.owner(), n) catch return;
        files.movePreserve(io, base, live, gen) catch |err| if (err != error.FileNotFound) {
            base.deleteFile(io, live) catch {};
        };
        const tp = files.path(arena, self.dir(), .{ .owner = self.owner(), .gen = n }) catch return;
        _ = index.repair(io, base, arena, self.dir(), tp, gen);
    }
};

const Line = struct { text: []const u8, hash: u64 };

pub fn digest(line: []const u8) u64 {
    return std.hash.Wyhash.hash(scan.digest_seed, line);
}

/// One message as it goes to disk: the same walk std.json.Stringify performs
/// for the save itself. JSON escapes every control character, so a message is
/// always exactly one line.
pub fn serialize(arena: Allocator, m: Value) ?[]const u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    var s: std.json.Stringify = .{ .writer = &aw.writer };
    s.write(m) catch return null;
    return aw.toOwnedSlice() catch null;
}

fn push(arena: Allocator, out: *std.ArrayList(Line), m: Value) void {
    const text = serialize(arena, m) orelse return;
    out.append(arena, .{ .text = text, .hash = digest(text) }) catch {};
}

fn lastMatches(arena: Allocator, last: Value, anchor: u64) bool {
    _ = arena;
    return (scan.digestValue(last) orelse return false) == anchor;
}

/// ONE positional write at the current end of file (playbook.appendLine's and
/// serve_events.EventLog's shape). Nothing already in the file is read, moved
/// or rewritten — that is the whole append-only guarantee. Returns the new size.
///
/// `.read = true` is load-bearing on WINDOWS: a write-only handle lacks
/// FILE_READ_ATTRIBUTES, so `File.stat` fails with ACCESS_DENIED and every
/// transcript there used to be an empty file. The path-based `statFile`
/// fallback keeps a future std change from re-introducing a silent no-write.
pub fn appendWhole(io: Io, base: Io.Dir, dir_rel: []const u8, p: []const u8, data: []const u8) ?usize {
    base.createDirPath(io, dir_rel) catch {};
    @import("graff_dir.zig").ensureIgnore(io, base); // #1273
    const f = base.createFile(io, p, .{ .truncate = false, .read = true }) catch return null;
    defer f.close(io);
    const end: u64 = if (f.stat(io)) |st| st.size else |_| blk: {
        const st = base.statFile(io, p, .{}) catch return null;
        break :blk st.size;
    };
    f.writePositionalAll(io, data, end) catch return null;
    return @as(usize, @intCast(end)) + data.len;
}
