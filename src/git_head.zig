//! The commit and branch a checkout has out, read from the git dir rather than
//! by spawning git: the transcript index (#441) stamps every row with them, so
//! this runs once per transcript append. Directory discovery is git_dirs.zig's
//! (memoized here per path, since a checkout's git dir does not move); HEAD and
//! the ref it names are re-read each time, because a commit or checkout during
//! the session is exactly what the stamp is for.
//!
//! Anything this cannot read with certainty is ABSENT, never guessed: no git
//! dir, git_dirs' `.fallback` cases (Windows, discovery env vars, unusual
//! layouts), a ref neither loose nor packed, or a HEAD that is not a ref or a
//! hex object id.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const git_dirs = @import("git_dirs.zig");

pub const Head = struct {
    sha: ?[]const u8 = null,
    branch: ?[]const u8 = null,
};

const max_ref_bytes = 4096;
const max_packed_refs_bytes = 8 * 1024 * 1024;

// Memo of the last resolved checkout. One entry: the root session and its
// subagents mostly share a cwd, and a miss only costs one git_dirs.resolve.
var memo_mutex: Io.Mutex = .init;
var memo_path: [std.fs.max_path_bytes]u8 = undefined;
var memo_path_len: usize = 0;
var memo_git: [std.fs.max_path_bytes]u8 = undefined;
var memo_git_len: usize = 0;
var memo_common: [std.fs.max_path_bytes]u8 = undefined;
var memo_common_len: usize = 0;
var memo_found = false;

pub fn resetForTest() void {
    memo_path_len = 0;
    memo_found = false;
}

/// HEAD of the checkout containing `abs_dir` (an absolute physical path).
pub fn read(io: Io, arena: Allocator, abs_dir: []const u8) Head {
    const dirs = locate(io, arena, abs_dir) orelse return .{};
    return readFrom(io, arena, dirs.git_dir, dirs.common_dir);
}

fn locate(io: Io, arena: Allocator, abs_dir: []const u8) ?git_dirs.Dirs {
    memo_mutex.lockUncancelable(io);
    defer memo_mutex.unlock(io);
    if (memo_path_len > 0 and std.mem.eql(u8, memo_path[0..memo_path_len], abs_dir)) {
        if (!memo_found) return null;
        return .{
            .git_dir = arena.dupe(u8, memo_git[0..memo_git_len]) catch return null,
            .common_dir = arena.dupe(u8, memo_common[0..memo_common_len]) catch return null,
        };
    }
    const found: ?git_dirs.Dirs = switch (git_dirs.resolve(io, arena, abs_dir)) {
        .found => |d| d,
        .not_git, .fallback => null,
    };
    if (abs_dir.len > memo_path.len) return found;
    if (found) |d| {
        if (d.git_dir.len > memo_git.len or d.common_dir.len > memo_common.len) return found;
        @memcpy(memo_git[0..d.git_dir.len], d.git_dir);
        memo_git_len = d.git_dir.len;
        @memcpy(memo_common[0..d.common_dir.len], d.common_dir);
        memo_common_len = d.common_dir.len;
    }
    @memcpy(memo_path[0..abs_dir.len], abs_dir);
    memo_path_len = abs_dir.len;
    memo_found = found != null;
    return found;
}

/// HEAD given the git dir (per-worktree: HEAD) and the common dir (shared:
/// refs, packed-refs). Public for tests that build a git dir by hand.
pub fn readFrom(io: Io, arena: Allocator, git_dir: []const u8, common_dir: []const u8) Head {
    const head_path = std.fs.path.join(arena, &.{ git_dir, "HEAD" }) catch return .{};
    const head = readSmall(io, arena, head_path) orelse return .{};
    const ref_prefix = "ref: ";
    if (!std.mem.startsWith(u8, head, ref_prefix)) return .{ .sha = objectId(head) }; // detached
    const ref = std.mem.trim(u8, head[ref_prefix.len..], " \t");
    const branch: ?[]const u8 = if (std.mem.startsWith(u8, ref, "refs/heads/")) ref["refs/heads/".len..] else null;
    if (ref.len == 0 or std.mem.indexOf(u8, ref, "..") != null) return .{};
    const loose = std.fs.path.join(arena, &.{ common_dir, ref }) catch return .{ .branch = branch };
    if (readSmall(io, arena, loose)) |text| return .{ .sha = objectId(text), .branch = branch };
    return .{ .sha = packedRef(io, arena, common_dir, ref), .branch = branch };
}

/// The first line of a small file, trimmed; null when unreadable.
fn readSmall(io: Io, arena: Allocator, path: []const u8) ?[]const u8 {
    const data = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_ref_bytes)) catch return null;
    const line = if (std.mem.indexOfScalar(u8, data, '\n')) |nl| data[0..nl] else data;
    return std.mem.trim(u8, line, " \t\r");
}

/// `text` when it is a full sha1 (40) or sha256 (64) hex object id.
fn objectId(text: []const u8) ?[]const u8 {
    if (text.len != 40 and text.len != 64) return null;
    for (text) |c| if (!std.ascii.isHex(c)) return null;
    return text;
}

/// `<sha> <ref>` from packed-refs (a peeled `^` line never matches a ref name).
fn packedRef(io: Io, arena: Allocator, common_dir: []const u8, ref: []const u8) ?[]const u8 {
    const p = std.fs.path.join(arena, &.{ common_dir, "packed-refs" }) catch return null;
    const data = Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(max_packed_refs_bytes)) catch return null;
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const sp = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        if (std.mem.eql(u8, line[sp + 1 ..], ref)) return objectId(line[0..sp]);
    }
    return null;
}
