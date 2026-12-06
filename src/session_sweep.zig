//! The session-lifecycle sweep (#409, #441), moved out of tool_spill.zig. The
//! session FILE is the ground truth for "this session is gone": once
//! `<name>.session.json` is missing and everything it left is older than the
//! grace window, its leftovers are reclaimed.
//!
//! Reclaimed means two different things now:
//!
//!   - Spill artifacts (`<name>/`) and recovery journals are DELETED, as
//!     before. They are copies, bounded per session, and the transcript keeps
//!     the original bytes of every message that cited them.
//!   - The transcript is ARCHIVED: every generation, its index and the
//!     session's subagent directory move together into
//!     `.graff/sessions/archive/`. It is the only copy of what compaction
//!     discarded, so deleting it was silent loss of history.
//!
//! An archived group keeps its owner name unless the archive already holds
//! that name (session slugs repeat), in which case it takes `<name>~2`,
//! `<name>~3`, ... — never a replace.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const util = @import("util.zig");
const session_index = @import("session_index.zig");
const files = @import("transcript_files.zig");
const tool_spill = @import("tool_spill.zig");

/// The archive, under the sessions dir so it travels with the workspace.
pub const archive_dir = session_index.sessions_dir ++ "/" ++ archive_name;
pub const archive_name = "archive";

pub const Kind = enum { artifacts, journal, transcript, sub_dir };
pub const Leftover = struct { owner: []const u8, kind: Kind };

/// What `entry` in the sessions dir is, and which session owns it; null for
/// the session files themselves, the archive, and anything unrecognized.
pub fn classify(entry: []const u8, is_dir: bool) ?Leftover {
    if (is_dir) {
        if (entry.len == 0 or std.mem.eql(u8, entry, archive_name)) return null;
        if (std.mem.endsWith(u8, entry, files.sub_suffix) and entry.len > files.sub_suffix.len)
            return .{ .owner = entry[0 .. entry.len - files.sub_suffix.len], .kind = .sub_dir };
        return .{ .owner = entry, .kind = .artifacts };
    }
    if (files.parse(entry)) |n| return .{ .owner = n.owner, .kind = .transcript };
    inline for (.{ session_index.session_ext ++ ".journal", session_index.session_ext ++ ".journal.tmp" }) |ext| {
        if (std.mem.endsWith(u8, entry, ext) and entry.len > ext.len) return .{ .owner = entry[0 .. entry.len - ext.len], .kind = .journal };
    }
    return null;
}

/// Back-compat for callers that only want the owner.
pub fn leftoverOwner(entry: []const u8, is_dir: bool) ?[]const u8 {
    return if (classify(entry, is_dir)) |l| l.owner else null;
}

const Found = struct { name: []const u8, left: Leftover };

/// One pass over `.graff/sessions`, skipping everything `current` owns.
pub fn sweep(io: Io, dir: Io.Dir, arena: Allocator, current: []const u8) void {
    var found: std.ArrayList(Found) = .empty; // collect first: moving mid-iteration is not portable
    {
        var d = dir.openDir(io, session_index.sessions_dir, .{ .iterate = true }) catch return;
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch null) |entry| {
            const is_dir = entry.kind == .directory;
            const name = arena.dupe(u8, entry.name) catch continue;
            const left = classify(name, is_dir) orelse continue;
            if (std.mem.eql(u8, left.owner, current)) continue; // this session's own
            found.append(arena, .{ .name = name, .left = left }) catch continue;
        }
    }
    const now = util.unixMs(io);
    var archived: std.StringHashMapUnmanaged(void) = .empty;
    for (found.items) |f| {
        const path = std.fmt.allocPrint(arena, "{s}/{s}", .{ session_index.sessions_dir, f.name }) catch continue;
        switch (f.left.kind) {
            .artifacts, .journal => {
                if (!reclaimable(io, dir, arena, f.left.owner, ageMs(io, dir, path, now))) continue;
                if (f.left.kind == .artifacts) dir.deleteTree(io, path) catch {} else dir.deleteFile(io, path) catch {};
            },
            .transcript, .sub_dir => {
                // `<x>.sub` may also be the artifact dir of a session literally
                // named "<x>.sub"; that session being alive keeps it.
                if (f.left.kind == .sub_dir and sessionExists(io, dir, arena, f.name)) continue;
                if (archived.contains(f.left.owner)) continue;
                archived.put(arena, f.left.owner, {}) catch continue;
                archiveGroup(io, dir, arena, found.items, f.left.owner, now);
            },
        }
    }
}

/// Move `owner`'s whole transcript group into the archive, once the newest
/// member is past the grace window: a live writer that has not saved its
/// session file yet must never have its transcript moved out from under it.
fn archiveGroup(io: Io, dir: Io.Dir, arena: Allocator, found: []const Found, owner: []const u8, now: i64) void {
    var members: std.ArrayList([]const u8) = .empty;
    var newest: i64 = std.math.maxInt(i64);
    for (found) |f| {
        if (f.left.kind != .transcript and f.left.kind != .sub_dir) continue;
        if (!std.mem.eql(u8, f.left.owner, owner)) continue;
        if (f.left.kind == .sub_dir and sessionExists(io, dir, arena, f.name)) continue; // a live "<owner>.sub" session's own dir
        const path = std.fmt.allocPrint(arena, "{s}/{s}", .{ session_index.sessions_dir, f.name }) catch return;
        newest = @min(newest, ageMs(io, dir, path, now));
        members.append(arena, f.name) catch return;
    }
    if (!reclaimable(io, dir, arena, owner, newest)) return;
    var target: []const u8 = owner;
    var n: usize = 2;
    // The whole name must be unused in the archive, not only the exact names
    // this group lands on: a stray generation would interleave two histories.
    while (files.group(io, dir, arena, archive_dir, target).len > 0) : (n += 1) {
        if (n > 10_000) return;
        target = std.fmt.allocPrint(arena, "{s}~{d}", .{ owner, n }) catch return;
    }
    files.moveMembers(io, dir, arena, session_index.sessions_dir, members.items, owner, archive_dir, target) catch {};
}

fn reclaimable(io: Io, dir: Io.Dir, arena: Allocator, owner: []const u8, age_ms: i64) bool {
    return tool_spill.reclaimable(sessionExists(io, dir, arena, owner), age_ms, tool_spill.orphan_grace_ms);
}

fn sessionExists(io: Io, dir: Io.Dir, arena: Allocator, owner: []const u8) bool {
    const file = std.fmt.allocPrint(arena, "{s}/{s}{s}", .{ session_index.sessions_dir, owner, session_index.session_ext }) catch return true;
    return if (dir.statFile(io, file, .{})) |_| true else |_| false;
}

fn ageMs(io: Io, dir: Io.Dir, path: []const u8, now_ms: i64) i64 {
    const st = dir.statFile(io, path, .{}) catch return -1;
    const mtime_ms: i64 = @intCast(@divTrunc(st.mtime.nanoseconds, std.time.ns_per_ms));
    const age = now_ms - mtime_ms;
    return if (age < 0) 0 else age; // clock skew, not a stale leftover
}
