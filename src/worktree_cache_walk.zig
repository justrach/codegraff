//! ADR 0401: the filesystem half of the idle build-output sweep. One walk of a
//! worktree answers both questions the sweep asks: which directories are
//! build output (by name, never descended into) and when anything else in
//! the tree last changed. Symlinks are never followed: a link is an entry
//! whose own mtime counts, never a directory to enter or a candidate.
//!
//! Anything the walk cannot read makes it return null, and the caller keeps
//! the tree. Nothing here deletes; `bytesUnder` only measures.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Conventional, regenerable build-output directory names. A match is only a
/// candidate: the sweep still requires git to report it ignored and holding
/// no tracked file before anything is removed.
pub const build_output_dirs = [_][]const u8{
    "target", // Cargo, Maven
    ".zig-cache", // Zig local cache
    "zig-out", // Zig install prefix
    "node_modules", // npm, pnpm, yarn, bun
    ".next", // Next.js
};

pub fn isBuildOutputName(name: []const u8) bool {
    for (build_output_dirs) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// A tree past either bound is not verified, so it is kept.
pub const max_entries: usize = 500_000;
pub const max_depth: usize = 64;

pub const Walk = struct {
    /// Newest mtime (ms) of every file, directory and symlink outside the
    /// build-output directories, `.git`, and nested `.graff/worktrees`; plus
    /// each candidate's own mtime and that of its direct entries, so a build
    /// running right now also reads as activity.
    newest_ms: i64 = 0,
    /// Worktree-relative paths of real directories with a build-output name.
    candidates: []const []const u8 = &.{},
    entries: usize = 0,
};

pub fn mtimeMs(st: Io.File.Stat) i64 {
    return @intCast(@divTrunc(st.mtime.nanoseconds, std.time.ns_per_ms));
}

const Frame = struct {
    dir: Io.Dir,
    it: Io.Dir.Iterator,
    rel: []const u8,
    in_graff: bool,
    nested_repo: bool,
};

fn joinRel(arena: Allocator, parent: []const u8, name: []const u8) ?[]const u8 {
    if (parent.len == 0) return arena.dupe(u8, name) catch null;
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ parent, name }) catch null;
}

fn hasGitEntry(io: Io, dir: Io.Dir) bool {
    return (dir.statFile(io, ".git", .{ .follow_symlinks = false }) catch null) != null;
}

/// Newest mtime of `dir` and its direct entries, without following links.
fn shallowNewest(io: Io, parent: Io.Dir, name: []const u8, own_ms: i64) ?i64 {
    var newest = own_ms;
    var dir = parent.openDir(io, name, .{ .iterate = true, .follow_symlinks = false }) catch return null;
    defer dir.close(io);
    var it = dir.iterate();
    var n: usize = 0;
    while (it.next(io) catch return null) |e| {
        n += 1;
        if (n > 100_000) return null;
        const st = dir.statFile(io, e.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return null,
        };
        newest = @max(newest, mtimeMs(st));
    }
    return newest;
}

/// Walk `root` (an absolute worktree path). Null when any part of it could
/// not be read or the tree is past `max_entries`/`max_depth`.
pub fn walk(io: Io, arena: Allocator, root: []const u8) ?Walk {
    var out: Walk = .{};
    var cands: std.ArrayList([]const u8) = .empty;
    const root_st = Io.Dir.cwd().statFile(io, root, .{ .follow_symlinks = false }) catch return null;
    if (root_st.kind != .directory) return null;
    out.newest_ms = mtimeMs(root_st);

    var stack: std.ArrayList(Frame) = .empty;
    defer for (stack.items) |*f| f.dir.close(io);
    const root_dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true, .follow_symlinks = false }) catch return null;
    stack.append(arena, .{ .dir = root_dir, .it = root_dir.iterate(), .rel = "", .in_graff = false, .nested_repo = false }) catch {
        var d = root_dir;
        d.close(io);
        return null;
    };
    while (stack.items.len > 0) {
        const top = &stack.items[stack.items.len - 1];
        const e = (top.it.next(io) catch return null) orelse {
            var done = stack.pop().?;
            done.dir.close(io);
            continue;
        };
        out.entries += 1;
        if (out.entries > max_entries) return null;
        if (std.mem.eql(u8, e.name, ".git")) continue; // git's own state, any depth
        const st = top.dir.statFile(io, e.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue, // removed while we looked
            else => return null,
        };
        const rel = joinRel(arena, top.rel, e.name) orelse return null;
        if (st.kind != .directory) {
            out.newest_ms = @max(out.newest_ms, mtimeMs(st));
            continue;
        }
        // graff's own run state: its mtimes count, nothing in it is a candidate.
        const is_graff = top.in_graff or std.mem.eql(u8, e.name, ".graff");
        // Nested trees under .graff/worktrees are listed and judged on their own.
        if (top.in_graff and std.mem.eql(u8, e.name, "worktrees") and std.mem.eql(u8, std.fs.path.basename(top.rel), ".graff")) continue;
        if (!is_graff and !top.nested_repo and isBuildOutputName(e.name)) {
            out.newest_ms = @max(out.newest_ms, shallowNewest(io, top.dir, e.name, mtimeMs(st)) orelse return null);
            cands.append(arena, rel) catch return null;
            continue;
        }
        out.newest_ms = @max(out.newest_ms, mtimeMs(st));
        if (stack.items.len >= max_depth) return null;
        const child = top.dir.openDir(io, e.name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return null,
        };
        const nested = top.nested_repo or hasGitEntry(io, child);
        stack.append(arena, .{ .dir = child, .it = child.iterate(), .rel = rel, .in_graff = is_graff, .nested_repo = nested }) catch {
            var d = child;
            d.close(io);
            return null;
        };
    }
    out.candidates = cands.items;
    return out;
}

/// Newest mtime of a worktree's own git state: `HEAD`, `index` and
/// `logs/HEAD` in its git dir. A commit, checkout or staging counts as
/// activity even when no file in the tree changed. 0 when none is readable.
pub fn gitStateNewest(io: Io, arena: Allocator, git_dir: []const u8) i64 {
    var newest: i64 = 0;
    for ([_][]const u8{ "HEAD", "index", "logs/HEAD" }) |rel| {
        const p = std.fs.path.join(arena, &.{ git_dir, rel }) catch continue;
        const st = Io.Dir.cwd().statFile(io, p, .{ .follow_symlinks = false }) catch continue;
        newest = @max(newest, mtimeMs(st));
    }
    return newest;
}

/// Apparent size of everything under `path` (a real directory), links not
/// followed. Null when part of it could not be read.
pub fn bytesUnder(io: Io, arena: Allocator, path: []const u8) ?u64 {
    var total: u64 = 0;
    var stack: std.ArrayList(Io.Dir) = .empty;
    defer for (stack.items) |*d| d.close(io);
    const first = Io.Dir.cwd().openDir(io, path, .{ .iterate = true, .follow_symlinks = false }) catch return null;
    stack.append(arena, first) catch {
        var d = first;
        d.close(io);
        return null;
    };
    var seen: usize = 0;
    while (stack.pop()) |dir_val| {
        var dir = dir_val;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch return null) |e| {
            seen += 1;
            if (seen > 20 * max_entries) return null;
            const st = dir.statFile(io, e.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return null,
            };
            total +|= st.size;
            if (st.kind != .directory) continue;
            const child = dir.openDir(io, e.name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return null,
            };
            stack.append(arena, child) catch {
                var c = child;
                c.close(io);
                return null;
            };
        }
    }
    return total;
}

/// `12.3 GiB`, `512 KiB`, `40 B`.
pub fn fmtBytes(buf: []u8, n: u64) []const u8 {
    const units = [_][]const u8{ "B", "KiB", "MiB", "GiB", "TiB" };
    var v: f64 = @floatFromInt(n);
    var u: usize = 0;
    while (v >= 1024 and u + 1 < units.len) : (u += 1) v /= 1024;
    if (u == 0) return std.fmt.bufPrint(buf, "{d} B", .{n}) catch "?";
    return std.fmt.bufPrint(buf, "{d:.1} {s}", .{ v, units[u] }) catch "?";
}

test "fmtBytes: binary units, one decimal" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("40 B", fmtBytes(&buf, 40));
    try std.testing.expectEqualStrings("1.5 KiB", fmtBytes(&buf, 1536));
    try std.testing.expectEqualStrings("2.0 GiB", fmtBytes(&buf, 2 << 30));
}

test "isBuildOutputName: only the documented names" {
    for (build_output_dirs) |n| try std.testing.expect(isBuildOutputName(n));
    try std.testing.expect(!isBuildOutputName("src"));
    try std.testing.expect(!isBuildOutputName("build")); // too often hand-written
    try std.testing.expect(!isBuildOutputName("zig-cache")); // the list is exactly five names
    try std.testing.expect(!isBuildOutputName(".git"));
}
