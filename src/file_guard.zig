//! Optimistic ownership for native file tools. The same canonical stripe
//! covers opening a reader, publishing the reader's version and each entire
//! mutation (including verification and formatting). Never hold it while a
//! worker is thinking. A later write must still match that worker's view.
const std = @import("std");
const Io = std.Io;
const tools = @import("tools.zig");
const Blake3 = std.crypto.hash.Blake3;
const Id = u128;

// Fixed-size opaque keys: no borrowed agent/session buffers, paths or file
// contents survive a call. Separate namespaces for root and child identities.
fn ownerId(family: []const u8, worker: ?[]const u8) Id {
    var h = Blake3.init(.{});
    h.update(std.mem.asBytes(&family.len));
    h.update(family);
    if (worker) |id| {
        h.update("child");
        h.update(id);
    } else h.update("root");
    var result: Id = undefined;
    h.final(std.mem.asBytes(&result));
    return result;
}

fn owner(ctx: tools.ToolCtx) ?Id {
    // Never give an anonymous child the parent's (or a sibling's) authority.
    if (ctx.from_sub and (ctx.worker_id == null or ctx.worker_id.?.len == 0)) return null;
    return ownerId(ctx.worker_family, ctx.worker_id);
}

/// #1487: aliases must not just share authorization; they must also take the
/// same mutex. For a creation, resolve the nearest existing ancestor so a
/// symlinked directory still picks the same stripe before and after mkdir.
fn pathId(io: Io, resolved: []const u8) Id {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var prefix = resolved;
    const key = while (true) {
        if (Io.Dir.cwd().realPathFile(io, prefix, &buf)) |n| {
            const tail = resolved[prefix.len..];
            if (n + tail.len > buf.len) break resolved;
            @memcpy(buf[n..][0..tail.len], tail);
            break buf[0 .. n + tail.len];
        } else |err| if (err != error.FileNotFound) break resolved;
        const parent = std.fs.path.dirname(prefix) orelse break resolved;
        if (parent.len >= prefix.len) break resolved;
        prefix = parent;
    };
    var result: Id = undefined;
    Blake3.hash(key, std.mem.asBytes(&result), .{});
    return result;
}

/// Native writes explicitly invalidate all prior observers, even when a
/// filesystem reuses a timestamp. These fields also detect external changes
/// without turning a bounded line window into an unbounded whole-file read.
pub const Version = struct {
    inode: Io.File.INode,
    size: u64,
    mtime: i128,
    ctime: i128,

    pub fn of(st: Io.Dir.Stat) Version {
        return .{ .inode = st.inode, .size = st.size, .mtime = st.mtime.nanoseconds, .ctime = st.ctime.nanoseconds };
    }

    pub fn matches(self: Version, st: ?Io.Dir.Stat) bool {
        return std.meta.eql(self, of(st orelse return false));
    }
};

const Observation = struct {
    path: Id,
    reader: ?Id,
    version: ?Version,
    written: bool,
    missing: bool = false,
};

// Bounded even in a long-running ACP process. Once a stripe has evicted a
// live record, an unknown existing file there needs a fresh read, never a
// blind replace/edit that might have forgotten a conflict.
const Stripe = struct {
    mutex: Io.Mutex = .init,
    // Cleanup must not wait for unrelated tools (including subprocesses).
    // Only lock in mutex -> ledger order, and do no I/O under ledger.
    ledger: Io.Mutex = .init,
    entries: [256]Observation = undefined,
    len: usize = 0,
    next: usize = 0,
    saturated: bool = false,

    fn remove(self: *Stripe, i: usize) void {
        self.len -= 1;
        self.entries[i] = self.entries[self.len];
    }

    fn add(self: *Stripe, entry: Observation) void {
        if (self.len < self.entries.len) {
            self.entries[self.len] = entry;
            self.len += 1;
        } else {
            self.saturated = true;
            self.entries[self.next] = entry;
            self.next = (self.next + 1) % self.entries.len;
        }
    }
};
var stripes: [64]Stripe = @splat(.{});

/// Called after the worker's last tool has joined, including on cancellation.
/// Drop its permission but not evidence that another worker must re-read.
pub fn releaseWorker(io: Io, family: []const u8, worker: ?[]const u8) void {
    const id = ownerId(family, worker);
    for (&stripes) |*s| {
        s.ledger.lockUncancelable(io);
        defer s.ledger.unlock(io);
        var i: usize = 0;
        while (i < s.len) {
            const e = &s.entries[i];
            if (e.reader == id) {
                if (!e.written) {
                    s.remove(i);
                    continue;
                }
                e.reader = null;
            }
            i += 1;
        }
    }
}

pub fn conflict(ctx: tools.ToolCtx, path: []const u8) !tools.ToolOutput {
    return .{
        .text = try std.fmt.allocPrint(ctx.gpa, "write conflict: {s} changed or has not been read by this worker; nothing was written. Use read_file, reconcile the latest changes, then retry.", .{path}),
        .is_error = true,
    };
}

pub const Locked = struct {
    stripe: *Stripe,
    path: Id,

    pub fn unlock(self: Locked, io: Io) void {
        self.stripe.mutex.unlock(io);
    }

    pub fn noteRead(self: Locked, ctx: tools.ToolCtx, stat: Io.Dir.Stat) void {
        const id = owner(ctx) orelse return;
        const s = self.stripe;
        s.ledger.lockUncancelable(ctx.io);
        defer s.ledger.unlock(ctx.io);
        for (s.entries[0..s.len]) |*e| {
            if (e.path == self.path and e.reader == id) {
                e.version = Version.of(stat);
                return;
            }
        }
        s.add(.{ .path = self.path, .reader = id, .version = Version.of(stat), .written = false });
    }

    /// `replace: true` bypasses only the ordinary unread-file refusal, not a
    /// stale observation, an anonymous child or a previous worker's write.
    pub fn check(self: Locked, ctx: tools.ToolCtx, display: []const u8, stat: ?Io.Dir.Stat, mode: enum { edit, write, replace }) !?tools.ToolOutput {
        const id = owner(ctx);
        const s = self.stripe;
        s.ledger.lockUncancelable(ctx.io);
        defer s.ledger.unlock(ctx.io);
        var written = false;
        var observed = false;
        for (s.entries[0..s.len]) |e| {
            if (e.path != self.path) continue;
            if (e.missing and stat == null) return null; // exclusive creation only
            if (id != null and e.reader == id) {
                if (e.version) |v| if (v.matches(stat)) return null;
                return try conflict(ctx, display);
            }
            observed = true;
            written = written or e.written;
        }
        if (written) return try conflict(ctx, display);
        const st = stat orelse return null;
        if (st.kind != .file) return null;
        if (id == null or s.saturated) return try conflict(ctx, display);
        if (mode == .write and st.size > 0) {
            if (observed) return try conflict(ctx, display);
            return .{
                .text = try std.fmt.allocPrint(ctx.gpa, "{s} already exists ({d} bytes) and has not been read in this session; nothing was written. Read it first, or pass replace: true to overwrite it.", .{ display, st.size }),
                .is_error = true,
            };
        }
        return null;
    }

    fn invalidate(self: Locked, io: Io, next: Observation) void {
        const s = self.stripe;
        s.ledger.lockUncancelable(io);
        defer s.ledger.unlock(io);
        const before = s.len;
        var i: usize = 0;
        while (i < s.len) {
            if (s.entries[i].path == self.path) s.remove(i) else i += 1;
        }
        // Do not fill the ledger with guesses for never-existing paths.
        if (!next.missing or s.len != before) s.add(next);
    }

    /// A re-read after deletion (including /rewind) must allow a fresh
    /// exclusive create, never a blind overwrite of a recreated file.
    pub fn noteMissing(self: Locked, io: Io) void {
        self.invalidate(io, .{ .path = self.path, .reader = null, .version = null, .written = true, .missing = true });
    }

    pub fn committed(self: Locked, ctx: tools.ToolCtx, resolved: []const u8) void {
        const stat = Io.Dir.cwd().statFile(ctx.io, resolved, .{}) catch null;
        self.invalidate(ctx.io, .{ .path = self.path, .reader = owner(ctx), .version = if (stat) |st| Version.of(st) else null, .written = true });
    }

    pub fn finishEdit(self: Locked, ctx: tools.ToolCtx, display: []const u8, resolved: []const u8, msg: []u8, bytes: ?[]const u8) !tools.ToolOutput {
        const out = try @import("formatters.zig").finishEdit(ctx, display, resolved, msg, bytes);
        if (!out.is_error) self.committed(ctx, resolved);
        return out;
    }
};

pub fn acquire(io: Io, resolved: []const u8) Locked {
    const key = pathId(io, resolved);
    const stripe = &stripes[@intCast(key % stripes.len)];
    stripe.mutex.lockUncancelable(io);
    return .{ .path = key, .stripe = stripe };
}

/// Compatibility with other producers (imagegen) and lock-contention tests.
pub fn lockPath(io: Io, resolved: []const u8) *Io.Mutex {
    return &acquire(io, resolved).stripe.mutex;
}
