//! Opt-in ACP message receipts, independent of the (possibly compacted) chat.
//! One owner per durable session. The caller serializes access, decides when a
//! message is answered and handles recovery; opening never replays a message.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sha = std.crypto.hash.sha2.Sha256;
const Digest = [Sha.digest_length]u8;
const modes = @import("credential_store.zig");
const syncDirectory = @import("learn_store.zig").syncDirectory;

const execution = @import("acp_execution.zig");
pub const State = enum { queued, submitted, answered, interrupted, uncertain, discarded };
/// A pending snapshot with no live owner means the process stopped before
/// settling. Never turn a missing final checkpoint into a successful answer.
pub const Outcome = enum(u8) { pending, completed, cancelled, recoverable, failed, yielded, discarded };
pub const Entry = struct {
    id: []const u8,
    turn: []const u8,
    /// Verbatim until answered. Only a digest is retained after that point.
    text: []const u8,
    state: State,
};

// Never evict an acknowledged ID to admit a new one. A full journal can still
// settle every outstanding message: replacing text with "" only shrinks it.
const max_entries = 8192;
const max_bytes = 8 * 1024 * 1024;
const max_key = 1024;
const filename = "receipts.bin";
const legacy = "GRAFFR01";
const magic = "GRAFFR02";
const frame_bytes = 1 + 2 + 2 + 4 + Sha.digest_length;
const Index = struct { pos: usize, digest: Digest };

fn hash(text: []const u8) Digest {
    var digest: Digest = undefined;
    Sha.hash(text, &digest, .{});
    return digest;
}

fn child(io: Io, parent: Io.Dir, name: []const u8, comptime create: bool) !Io.Dir {
    if (create) {
        if (parent.createDir(io, name, modes.private_dir)) |_| {
            try syncDirectory(io, parent);
        } else |err| if (err != error.PathAlreadyExists) return err;
    }
    const dir = try parent.openDir(io, name, .{ .follow_symlinks = false });
    errdefer dir.close(io);
    if ((try dir.stat(io)).kind != .directory) return error.UnsafeReceiptDirectory;
    return dir;
}

fn directory(io: Io, base: Io.Dir, sid: []const u8, comptime create: bool) !Io.Dir {
    // As for pre-compaction checkpoints, walk one component at a time. Never
    // let a symlink in the checkout redirect even a temporary file.
    if (sid.len > 128 or !@import("compaction_checkpoint.zig").safeSessionName(sid) or sid[sid.len - 1] == '.')
        return error.InvalidSessionName;
    const graff = try child(io, base, ".graff", create);
    defer graff.close(io);
    if (create) @import("graff_dir.zig").ensureIgnoreIn(io, graff);
    const sessions = try child(io, graff, "sessions", create);
    defer sessions.close(io);
    const session = try child(io, sessions, sid, create);
    defer session.close(io);
    const dir = try child(io, session, "acp", create);
    errdefer dir.close(io);
    if (builtin.os.tag != .windows and (try dir.stat(io)).permissions.toMode() & 0o077 != 0)
        return error.InsecurePermissions;
    return dir;
}

/// A v2 insertion is independent of the opt-in turn recovery journal. The
/// session-scoped message ID is a digest, never client text or a path. An
/// exclusive create arbitrates simultaneous submissions across processes.
pub fn claimPrompt(io: Io, sid: []const u8, digest: [32]u8) !@import("acp_v2_prompt.zig").Insertion {
    const dir = try directory(io, .cwd(), sid, true);
    defer dir.close(io);
    const name = "insert-" ++ std.fmt.bytesToHex(digest, .lower);
    const file = dir.createFile(io, name, .{ .exclusive = true, .permissions = modes.private_file }) catch |err| switch (err) {
        error.PathAlreadyExists => {
            const st = try dir.statFile(io, name, .{ .follow_symlinks = false });
            try checkFile(st);
            if (st.size == 0) return .{ .prior = "_unknown" };
            var buf: [32]u8 = undefined;
            if (st.size > buf.len) return error.BadReceiptJournal;
            const saved = try dir.openFile(io, name, .{ .follow_symlinks = false, .resolve_beneath = true });
            defer saved.close(io);
            if (!sameFile(st, try saved.stat(io))) return error.BadReceiptJournal;
            const n = try saved.readPositionalAll(io, &buf, 0);
            for ([_][]const u8{ "end_turn", "max_turn_requests", "cancelled", "error" }) |reason| {
                if (std.mem.eql(u8, buf[0..n], reason)) return .{ .prior = reason };
            }
            return .{ .prior = "_unknown" };
        },
        else => return err,
    };
    // Creation is the insertion point: a concurrent retry can already see
    // it, so a directory sync failure must not turn it into a rejection.
    syncDirectory(io, dir) catch {};
    return .{ .inserted = file };
}

fn checkFile(st: Io.File.Stat) !void {
    if (st.kind != .file or st.nlink != 1) return error.UnsafeReceiptFile;
    if (builtin.os.tag != .windows and st.permissions.toMode() & 0o077 != 0) return error.InsecurePermissions;
    if (st.size > max_bytes + execution.max_bytes) return error.ReceiptJournalFull;
}

fn sameFile(a: Io.File.Stat, b: Io.File.Stat) bool {
    // Windows may finalize the write time only after closing the handle.
    return a.inode == b.inode and a.size == b.size and
        (builtin.os.tag == .windows or a.mtime.nanoseconds == b.mtime.nanoseconds);
}

const lock_name = "receipts.lock";
pub const Recovery = enum { none, interrupted, review };

/// Advisory, read-only projection at session load. Never opt a session into
/// checkpoints, wait on a live writer, or expose receipt text or identifiers.
/// A missing, busy or invalid journal is not evidence of interruption.
pub fn recovery(a: Allocator, io: Io, base: Io.Dir, sid: []const u8) Recovery {
    var j: Journal = .{ .a = a, .io = io, .dir = directory(io, base, sid, false) catch return .none, .session = hash(sid) };
    defer j.deinit();
    const before = j.dir.statFile(io, lock_name, .{ .follow_symlinks = false }) catch return .none;
    checkFile(before) catch return .none;
    const file = j.dir.openFile(io, lock_name, .{ .follow_symlinks = false, .resolve_beneath = true }) catch return .none;
    j.owner = file;
    const st = file.stat(io) catch return .none;
    checkFile(st) catch return .none;
    if (!sameFile(before, st) or !(file.tryLock(io, .shared) catch return .none)) return .none;
    j.load() catch return .none;
    if (!j.interrupted()) return .none;
    return if (j.reviewRequired()) .review else .interrupted;
}

pub const Journal = struct {
    a: Allocator,
    io: Io,
    dir: Io.Dir,
    session: Digest,
    saved: ?Io.File.Stat = null,
    owner: ?Io.File = null,
    entries: std.ArrayList(Entry) = .empty,
    index: std.StringHashMapUnmanaged(Index) = .empty,
    size: usize = magic.len + 1 + @sizeOf(u64) + Sha.digest_length,
    outcome: Outcome = .pending,
    seq: u64 = 0,
    ledger: ?execution.Ledger = null,
    staged: execution.Results = .{},

    /// An empty name means there is no durable session. Refuse the opt-in
    /// rather than acknowledging a write to a shared or process-only journal.
    pub fn open(a: Allocator, io: Io, sid: []const u8) !Journal {
        return openOwnedAt(a, io, .cwd(), sid);
    }

    fn openOwnedAt(a: Allocator, io: Io, base: Io.Dir, sid: []const u8) !Journal {
        // Lock a stable sibling, not the snapshot replaced by each rename.
        // Acquire before reading so simultaneous hosts cannot both admit the
        // same ID. Unlike ordinary session saves, opt-in must fail closed.
        var j: Journal = .{ .a = a, .io = io, .dir = try directory(io, base, sid, true), .session = hash(sid) };
        errdefer j.deinit();
        const name = lock_name;
        const file = j.dir.createFile(io, name, .{ .permissions = modes.private_file, .exclusive = true, .read = true }) catch |err| switch (err) {
            error.PathAlreadyExists => try j.dir.openFile(io, name, .{ .mode = .read_write, .follow_symlinks = false, .resolve_beneath = true }),
            else => return err,
        };
        j.owner = file;
        try checkFile(try file.stat(io));
        if (!try file.tryLock(io, .exclusive)) return error.SessionOpenInAnotherGraff;
        try j.load();
        return j;
    }

    fn openAt(a: Allocator, io: Io, base: Io.Dir, sid: []const u8) !Journal {
        var j: Journal = .{ .a = a, .io = io, .dir = try directory(io, base, sid, true), .session = hash(sid) };
        errdefer j.deinit();
        try j.load();
        return j;
    }

    pub fn deinit(self: *Journal) void {
        self.index.deinit(self.a);
        for (self.entries.items) |row| self.free(row);
        self.entries.deinit(self.a);
        if (self.owner) |file| file.close(self.io);
        self.dir.close(self.io);
        self.* = undefined;
    }

    /// Borrowed in acceptance order until mutation or deinit.
    pub fn rows(self: *const Journal) []const Entry {
        return self.entries.items;
    }

    fn free(self: *Journal, row: Entry) void {
        self.a.free(row.id);
        self.a.free(row.turn);
        self.a.free(row.text);
    }

    fn append(self: *Journal, row: Entry, digest: Digest) !void {
        if (row.id.len == 0 or row.id.len > max_key or row.turn.len > max_key or
            !std.unicode.utf8ValidateSlice(row.id) or !std.unicode.utf8ValidateSlice(row.turn) or
            !std.unicode.utf8ValidateSlice(row.text)) return error.InvalidReceipt;
        const size = self.size + frame_bytes + row.id.len + row.turn.len +| row.text.len;
        if (size > max_bytes or self.entries.items.len >= max_entries) return error.ReceiptJournalFull;
        if (self.index.contains(row.id)) return error.BadReceiptJournal;
        try self.entries.ensureUnusedCapacity(self.a, 1);
        try self.index.ensureUnusedCapacity(self.a, 1);
        const id = try self.a.dupe(u8, row.id);
        errdefer self.a.free(id);
        const turn = try self.a.dupe(u8, row.turn);
        errdefer self.a.free(turn);
        const text = try self.a.dupe(u8, row.text);
        self.index.putAssumeCapacityNoClobber(id, .{ .pos = self.entries.items.len, .digest = digest });
        self.entries.appendAssumeCapacity(.{ .id = id, .turn = turn, .text = text, .state = row.state });
        self.size = size;
    }

    pub fn lastTurn(self: *const Journal) []const u8 {
        const entries = self.rows();
        return if (entries.len == 0) "" else entries[entries.len - 1].turn;
    }

    pub fn interrupted(self: *const Journal) bool {
        return self.rows().len != 0 and switch (self.outcome) {
            .pending, .cancelled, .failed, .recoverable => true,
            else => false,
        };
    }

    pub fn reviewRequired(self: *const Journal) bool {
        return if (self.ledger) |l| l.possible_effects != 0 or l.review != 0 else true;
    }

    pub fn checkpoint(self: *Journal, names: ?[]const []const u8) !void {
        const previous = self.ledger orelse return error.InvalidToolBatch;
        try self.ledger.?.record(names, &self.staged, @import("util.zig").unixMs(self.io));
        self.staged = .{};
        self.publish() catch |err| {
            self.ledger = previous;
            return err;
        };
        try syncDirectory(self.io, self.dir);
    }

    pub fn discard(self: *Journal, turn: []const u8) !void {
        if (turn.len == 0 or !std.mem.eql(u8, turn, self.lastTurn())) return error.StaleTurn;
        if (self.outcome == .discarded) return;
        if (!self.interrupted()) return error.StaleTurn;
        var first = self.rows().len;
        while (first > 0 and std.mem.eql(u8, self.rows()[first - 1].turn, turn)) first -= 1;
        try self.settle(first, .discarded, self.seq +| 1);
    }

    pub fn put(self: *Journal, id: []const u8, turn: []const u8, text: []const u8, state: State) !bool {
        const digest = hash(text);
        if (self.index.get(id)) |known| {
            if (!std.mem.eql(u8, &digest, &known.digest)) return error.MessageConflict;
            return false; // A retry never moves the receipt to the new turn.
        }
        if (state == .answered and !std.unicode.utf8ValidateSlice(text)) return error.InvalidReceipt;
        const new_turn = !std.mem.eql(u8, turn, self.lastTurn());
        const previous_ledger = self.ledger;
        const previous_size = self.size;
        try self.append(.{ .id = id, .turn = turn, .text = if (state == .answered) "" else text, .state = state }, digest);
        const previous_outcome = self.outcome;
        const previous_seq = self.seq;
        self.outcome = .pending;
        self.seq = 0;
        if (new_turn) self.ledger = .{ .updated = @import("util.zig").unixMs(self.io) };
        self.publish() catch |err| {
            self.ledger = previous_ledger;
            self.outcome = previous_outcome;
            self.seq = previous_seq;
            const row = self.entries.pop().?;
            _ = self.index.remove(row.id);
            self.free(row);
            self.size = previous_size;
            return err;
        };
        try syncDirectory(self.io, self.dir);
        return true;
    }

    pub fn set(self: *Journal, id: []const u8, state: State) !void {
        const known = self.index.get(id) orelse return error.UnknownMessage;
        const row = &self.entries.items[known.pos];
        if (row.state == state) return;
        if (row.state == .answered or row.state == .discarded) return error.MessageAlreadyAnswered;
        const previous = row.*;
        row.state = state;
        if (state == .answered) {
            row.text = "";
            self.size -= previous.text.len;
        }
        self.publish() catch |err| {
            self.size += previous.text.len - row.text.len;
            row.* = previous;
            return err;
        };
        if (state == .answered) self.a.free(previous.text);
        try syncDirectory(self.io, self.dir);
    }

    /// Publish one terminal snapshot, never a partially answered burst.
    pub fn settle(self: *Journal, first: usize, outcome: Outcome, seq: u64) !void {
        const batch = self.entries.items[first..];
        const prior = try self.a.dupe(Entry, batch);
        defer self.a.free(prior);
        const old_size = self.size;
        const old_outcome = self.outcome;
        const old_seq = self.seq;
        const old_ledger = self.ledger;
        if (self.ledger) |*l| l.updated = @import("util.zig").unixMs(self.io);
        for (batch) |*row| if (outcome == .discarded) {
            self.size -= row.text.len;
            row.text = "";
            row.state = .discarded;
        } else switch (row.state) {
            .submitted => if (outcome == .completed or outcome == .yielded) {
                self.size -= row.text.len;
                row.text = "";
                row.state = .answered;
            } else {
                row.state = .uncertain;
            },
            .queued => row.state = .interrupted,
            else => {},
        };
        self.outcome = outcome;
        self.seq = seq;
        self.publish() catch |err| {
            @memcpy(batch, prior);
            self.size = old_size;
            self.outcome = old_outcome;
            self.seq = old_seq;
            self.ledger = old_ledger;
            return err;
        };
        for (batch, prior) |row, previous| if (row.state == .answered or row.state == .discarded) self.a.free(previous.text);
        try syncDirectory(self.io, self.dir);
    }

    fn checksum(self: *const Journal, body: []const u8) Digest {
        var h = Sha.init(.{});
        h.update(&self.session);
        h.update(body);
        return h.finalResult();
    }

    // A versioned, length-framed snapshot, no allocation driven by an
    // unchecked count. The trailing checksum also binds it to this session.
    fn encode(self: *const Journal) ![]u8 {
        const bytes = try self.a.alloc(u8, self.size + if (self.ledger) |l| l.size() else 0);
        errdefer self.a.free(bytes);
        var w = Io.Writer.fixed(bytes);
        try w.writeAll(if (self.ledger != null) magic else legacy);
        try w.writeByte(@backingInt(self.outcome));
        try w.writeInt(u64, self.seq, .little);
        if (self.ledger) |l| try l.write(&w);
        for (self.rows()) |row| {
            try w.writeByte(@backingInt(row.state));
            try w.writeInt(u16, @intCast(row.id.len), .little);
            try w.writeInt(u16, @intCast(row.turn.len), .little);
            try w.writeInt(u32, @intCast(row.text.len), .little);
            try w.writeAll(&self.index.get(row.id).?.digest);
            try w.writeAll(row.id);
            try w.writeAll(row.turn);
            try w.writeAll(row.text);
        }
        try w.writeAll(&self.checksum(w.buffered()));
        std.debug.assert(w.buffered().len == bytes.len);
        return bytes;
    }

    fn decode(self: *Journal, bytes: []const u8) !void {
        const current = std.mem.startsWith(u8, bytes, magic);
        if (bytes.len <= magic.len + Sha.digest_length or (!current and !std.mem.startsWith(u8, bytes, legacy))) return error.BadReceiptJournal;
        const body = bytes[0 .. bytes.len - Sha.digest_length];
        if (!std.mem.eql(u8, &self.checksum(body), bytes[body.len..])) return error.BadReceiptJournal;
        var r = Io.Reader.fixed(body[magic.len..]);
        if (r.bufferedLen() <= 1 + @sizeOf(u64)) return error.BadReceiptJournal;
        self.outcome = std.enums.fromInt(Outcome, try r.takeByte()) orelse return error.BadReceiptJournal;
        self.seq = try r.takeInt(u64, .little);
        if (current) self.ledger = try execution.Ledger.read(&r);
        if (r.bufferedLen() == 0) return error.BadReceiptJournal;
        while (r.bufferedLen() != 0) {
            if (r.bufferedLen() < frame_bytes) return error.BadReceiptJournal;
            const state = std.enums.fromInt(State, try r.takeByte()) orelse return error.BadReceiptJournal;
            const id_len: usize = try r.takeInt(u16, .little);
            const turn_len: usize = try r.takeInt(u16, .little);
            const text_len: usize = try r.takeInt(u32, .little);
            const digest = (try r.takeArray(Sha.digest_length)).*;
            if (id_len + turn_len +| text_len > r.bufferedLen()) return error.BadReceiptJournal;
            const id = try r.take(id_len);
            const turn = try r.take(turn_len);
            const text = try r.take(text_len);
            if (state == .answered or state == .discarded) {
                if (text.len != 0) return error.BadReceiptJournal;
            } else if (!std.mem.eql(u8, &digest, &hash(text))) return error.BadReceiptJournal;
            try self.append(.{ .id = id, .turn = turn, .text = text, .state = state }, digest);
        }
    }

    fn load(self: *Journal) !void {
        // Only absence is a fresh journal. Reject special files before open
        // (a FIFO could block), then check the no-follow handle as well.
        const before = self.dir.statFile(self.io, filename, .{ .follow_symlinks = false }) catch |err| {
            if (err == error.FileNotFound) return;
            return err;
        };
        try checkFile(before);
        const file = try self.dir.openFile(self.io, filename, .{ .follow_symlinks = false, .resolve_beneath = true });
        defer file.close(self.io);
        const st = try file.stat(self.io);
        try checkFile(st);
        if (!sameFile(st, before)) return error.ReceiptJournalChanged;
        const bytes = try self.a.alloc(u8, @intCast(st.size));
        defer self.a.free(bytes);
        if (try file.readPositionalAll(self.io, bytes, 0) != bytes.len or !sameFile(st, try file.stat(self.io)))
            return error.ReceiptJournalChanged;
        try self.decode(bytes);
        self.saved = st;
    }

    // Rename is the commit point. On a later directory-sync failure the
    // caller sees an error but the live IDs still match the published file.
    fn publish(self: *Journal) !void {
        const bytes = try self.encode();
        defer self.a.free(bytes);
        var tmp = try self.dir.createFileAtomic(self.io, filename, .{ .permissions = modes.private_file, .replace = true });
        defer tmp.deinit(self.io);
        try tmp.file.writeStreamingAll(self.io, bytes);
        try tmp.file.sync(self.io);
        // Zig's atomic writer opens a write-only handle on Windows. Query
        // the named sibling with read access before the commit point; a
        // failed stat after rename could roll back an already published ID.
        const next = if (builtin.os.tag == .windows)
            try tmp.dir.statFile(self.io, &std.fmt.hex(tmp.file_basename_hex), .{ .follow_symlinks = false })
        else
            try tmp.file.stat(self.io);
        if (self.saved) |previous| {
            const current = try self.dir.statFile(self.io, filename, .{ .follow_symlinks = false });
            try checkFile(current);
            if (!sameFile(previous, current)) return error.ReceiptJournalChanged;
            try tmp.replace(self.io);
        } else try tmp.link(self.io);
        self.saved = next;
    }
};

pub const testing = if (builtin.is_test) struct {
    pub const openAt = Journal.openAt;
    pub const openOwnedAt = Journal.openOwnedAt;
} else struct {};

test {
    _ = @import("acp_receipts_tests.zig");
}
