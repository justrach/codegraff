//! ADR 0401: new worktrees of a Zig repository share one local cache.
//!
//! When graff creates a worktree whose root has a `build.zig`, where
//! `.zig-cache` is git-ignored and absent, only its reusable artifact dirs
//! link to `<main checkout>/.graff/zig-cache-shared`. The cache root stays
//! real so std.testing.tmpDir's `.zig-cache/tmp` is inside the worktree
//! (#2049). Existing trees are not converted, Windows is skipped, and
//! `GRAFF_SHARED_ZIG_CACHE=off` (or `GRAFF_CACHE_SWEEP=off`) turns it off.
//!
//! The shared directory has its own bound (`bound`), applied by the cache
//! sweep: its contents are deleted when every worktree linking to it is idle
//! (no live owner, nothing modified within the window) and nothing in it
//! changed within the window either. The linked directories themselves
//! stay, so links never dangle.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const process_runner = @import("process_runner.zig");
const walk = @import("worktree_cache_walk.zig");

pub const shared_rel = ".graff/zig-cache-shared";

// Share only known reusable entries. Zig 0.17's cached build runner also
// needs its configuration (c/); sharing h/o/z without it breaks cache hits.
const artifact_dirs = [_][]const u8{ "c", "h", "o", "z" };

fn isArtifactDir(name: []const u8) bool {
    for (artifact_dirs) |d| if (std.mem.eql(u8, d, name)) return true;
    return false;
}

/// Unit tests never link unless they opt in: a test creating a worktree of
/// this very repository must not write into its real main checkout.
pub var test_enable: bool = false;

pub fn envOff(v: ?[]const u8) bool {
    const s = std.mem.trim(u8, v orelse return false, " \t");
    return std.ascii.eqlIgnoreCase(s, "0") or std.ascii.eqlIgnoreCase(s, "off") or
        std.ascii.eqlIgnoreCase(s, "false") or std.ascii.eqlIgnoreCase(s, "no");
}

pub fn getenv(name: [:0]const u8) ?[]const u8 {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return null;
    const raw = std.c.getenv(name) orelse return null;
    return std.mem.span(raw);
}

pub fn enabled() bool {
    if (comptime builtin.os.tag == .windows) return false;
    if (builtin.is_test and !test_enable) return false;
    return !envOff(getenv("GRAFF_SHARED_ZIG_CACHE")) and !envOff(getenv("GRAFF_CACHE_SWEEP"));
}

pub fn sharedPath(arena: Allocator, main_root: []const u8) ?[]const u8 {
    if (main_root.len == 0 or !std.fs.path.isAbsolute(main_root)) return null;
    return std.fs.path.join(arena, &.{ main_root, shared_rel }) catch null;
}

fn lkind(io: Io, path: []const u8) ?Io.File.Kind {
    const st = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return null;
    return st.kind;
}

/// `<main>/.graff` as a real directory with its ignore file; null otherwise.
fn stateDir(io: Io, arena: Allocator, main_root: []const u8) ?[]const u8 {
    const dir = std.fs.path.join(arena, &.{ main_root, ".graff" }) catch return null;
    if (lkind(io, dir) == null) Io.Dir.cwd().createDirPath(io, dir) catch return null;
    if (lkind(io, dir) != .directory) return null; // a linked .graff is not ours to write through
    @import("graff_dir.zig").ensureIgnoreAt(io, main_root);
    return dir;
}

/// The shared directory, created if missing; null if it is not a real dir.
pub fn ensureShared(io: Io, arena: Allocator, main_root: []const u8) ?[]const u8 {
    _ = stateDir(io, arena, main_root) orelse return null;
    const shared = sharedPath(arena, main_root) orelse return null;
    if (lkind(io, shared) == null) Io.Dir.cwd().createDir(io, shared, .default_dir) catch {};
    @import("macos_exclude.zig").path(io, shared);
    var dir = Io.Dir.cwd().openDir(io, shared, .{ .follow_symlinks = false }) catch return null;
    defer dir.close(io);
    for (artifact_dirs) |name| {
        dir.createDir(io, name, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return null,
        };
        const st = dir.statFile(io, name, .{ .follow_symlinks = false }) catch return null;
        if (st.kind != .directory) return null;
    }
    return shared;
}

pub const Link = enum { linked, disabled, no_build_zig, exists, not_ignored, no_main, failed };

/// The pure part of the rule: which facts allow a link.
pub fn linkVerdict(has_build_zig: bool, cache_exists: bool, ignored: bool, main_known: bool) Link {
    if (!has_build_zig) return .no_build_zig;
    if (cache_exists) return .exists;
    if (!ignored) return .not_ignored;
    if (!main_known) return .no_main;
    return .linked;
}

fn cacheIgnored(gpa: Allocator, io: Io, wt: []const u8) bool {
    const r = process_runner.runCapped(gpa, io, &.{ "git", "--no-optional-locks", "-c", "core.fsmonitor=false", "-C", wt, "check-ignore", "-q", "--", ".zig-cache" }, 1024, 1024, 10_000) catch return false;
    defer {
        gpa.free(r.stdout);
        gpa.free(r.stderr);
    }
    return process_runner.ranOk(r); // exit 0: ignored and not tracked
}

fn targets(io: Io, dir: Io.Dir, path: []const u8, target: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = dir.readLink(io, path, &buf) catch return false;
    return std.mem.eql(u8, std.mem.trimEnd(u8, buf[0..n], "/"), target);
}

/// Any remaining artifact link holds the cache open, as does a legacy
/// whole-cache link. Never look through an unrelated symlink at the root.
pub fn linksTo(io: Io, arena: Allocator, tree: []const u8, shared: []const u8) bool {
    if (shared.len == 0) return false;
    const cache = std.fs.path.join(arena, &.{ tree, ".zig-cache" }) catch return false;
    var dir = Io.Dir.cwd().openDir(io, cache, .{ .follow_symlinks = false }) catch
        return targets(io, .cwd(), cache, shared);
    defer dir.close(io);
    for (artifact_dirs) |name| {
        const dest = std.fs.path.join(arena, &.{ shared, name }) catch return true;
        if (targets(io, dir, name, dest)) return true;
    }
    return false;
}

fn installLinks(io: Io, arena: Allocator, cache: []const u8, shared: []const u8) !void {
    const cwd = Io.Dir.cwd();
    try cwd.createDir(io, cache, .default_dir); // exclusive: never adopt an existing cache
    errdefer cwd.deleteDir(io, cache) catch {}; // only if still empty
    var dir = try cwd.openDir(io, cache, .{ .follow_symlinks = false });
    defer dir.close(io);
    var linked: usize = 0;
    errdefer for (artifact_dirs[0..linked]) |name| dir.deleteFile(io, name) catch {};
    for (artifact_dirs) |name| {
        const dest = try std.fs.path.join(arena, &.{ shared, name });
        try dir.symLink(io, dest, name, .{ .is_directory = true });
        linked += 1;
    }
}

/// Link a fresh worktree's reusable artifacts. Never fails the caller.
pub fn linkNew(gpa: Allocator, io: Io, arena: Allocator, wt: []const u8) Link {
    if (!enabled()) return .disabled;
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tree = abs_buf[0 .. Io.Dir.cwd().realPathFile(io, wt, &abs_buf) catch return .failed];
    const build_zig = std.fs.path.join(arena, &.{ tree, "build.zig" }) catch return .failed;
    const cache = std.fs.path.join(arena, &.{ tree, ".zig-cache" }) catch return .failed;
    const has_build = lkind(io, build_zig) == .file;
    const exists = lkind(io, cache) != null; // a dangling link counts
    if (!has_build or exists) return linkVerdict(has_build, exists, false, false);
    const ign = cacheIgnored(gpa, io, tree);
    const common = @import("worktree_lease.zig").commonDirAt(gpa, io, arena, tree);
    const main_root = @import("worktree_prune.zig").mainWorktreePath(common);
    const verdict = linkVerdict(true, false, ign, std.fs.path.isAbsolute(main_root));
    if (verdict != .linked) return verdict;
    if (std.mem.eql(u8, main_root, tree)) return .no_main; // never the main checkout itself
    const shared = ensureShared(io, arena, main_root) orelse return .failed;
    installLinks(io, arena, cache, shared) catch return .failed;
    return .linked;
}

const Inspection = struct { newest_ms: i64, retained_bytes: u64 };

/// Check two levels of mtimes, discounting the directory entries we keep
/// from the size to reclaim. An empty set of link targets is not a removal.
fn inspect(io: Io, path: []const u8) ?Inspection {
    const st = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return null;
    var newest = walk.mtimeMs(st);
    var retained: u64 = 0;
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true, .follow_symlinks = false }) catch return null;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch return null) |e| {
        const est = dir.statFile(io, e.name, .{ .follow_symlinks = false }) catch return null;
        newest = @max(newest, walk.mtimeMs(est));
        if (isArtifactDir(e.name)) {
            if (est.kind != .directory) return null;
            retained +|= est.size;
        }
        if (est.kind != .directory) continue;
        var sub = dir.openDir(io, e.name, .{ .iterate = true, .follow_symlinks = false }) catch return null;
        defer sub.close(io);
        var sit = sub.iterate();
        var n: usize = 0;
        while (sit.next(io) catch return null) |s| {
            n += 1;
            if (n > 200_000) return null;
            const sst = sub.statFile(io, s.name, .{ .follow_symlinks = false }) catch return null;
            newest = @max(newest, walk.mtimeMs(sst));
        }
    }
    return .{ .newest_ms = newest, .retained_bytes = retained };
}

pub const Action = enum { absent, kept, removed, would_remove };

pub const Bound = struct {
    action: Action = .absent,
    why: []const u8 = "",
    bytes: u64 = 0,
};

pub const BoundOpts = struct {
    /// A worktree linking to the cache has a live or unverifiable owner.
    live_tree: bool,
    /// A worktree linking to the cache was modified within the window, or
    /// could not be read.
    recent_tree: bool,
    now_ms: i64,
    older_than_ms: i64,
    dry_run: bool = false,
};

/// Pure decision: empty the shared cache, and why; null keeps it.
pub fn boundVerdict(o: BoundOpts, cache_newest_ms: i64) ?[]const u8 {
    if (o.live_tree or o.recent_tree) return null;
    if (o.now_ms - cache_newest_ms < o.older_than_ms) return null;
    return "no linked worktree or build used it within the idle window";
}

/// Apply the shared cache's bound for the repo at `main_root`.
pub fn bound(io: Io, arena: Allocator, main_root: []const u8, o: BoundOpts) Bound {
    const shared = sharedPath(arena, main_root) orelse return .{};
    const state = std.fs.path.dirname(shared) orelse return .{};
    if (lkind(io, state) != .directory) return .{};
    const kind = lkind(io, shared) orelse return .{};
    if (kind != .directory) return .{ .action = .kept, .why = "not a plain directory" };
    const info = inspect(io, shared) orelse return .{ .action = .kept, .why = "could not read it" };
    const total = walk.bytesUnder(io, arena, shared) orelse return .{ .action = .kept, .why = "could not measure it" };
    const bytes = total -| info.retained_bytes;
    const why = boundVerdict(o, info.newest_ms) orelse return .{
        .action = .kept,
        .why = if (o.live_tree) "a worktree using it may be live" else "in use within the idle window",
        .bytes = bytes,
    };
    if (bytes == 0) return .{ .action = .kept, .why = "already empty" };
    if (o.dry_run) return .{ .action = .would_remove, .why = why, .bytes = bytes };
    if (!emptyContents(io, arena, .cwd(), shared, true)) return .{ .action = .kept, .why = "could not empty it", .bytes = bytes };
    return .{ .action = .removed, .why = why, .bytes = bytes };
}

/// Keep the link targets themselves. Other entries (including legacy tmp/)
/// are disposable. Never follow symlinks, even at an artifact directory.
fn emptyContents(io: Io, arena: Allocator, parent: Io.Dir, path: []const u8, keep_targets: bool) bool {
    var dir = parent.openDir(io, path, .{ .iterate = true, .follow_symlinks = false }) catch return false;
    defer dir.close(io);
    // Snapshot names before deleting: avoid restarting a large artifact
    // directory's iterator after every removal.
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch return false) |e| {
        if (keep_targets and isArtifactDir(e.name)) {
            if (!emptyContents(io, arena, dir, e.name, false)) return false;
        } else {
            names.append(arena, arena.dupe(u8, e.name) catch return false) catch return false;
        }
    }
    for (names.items) |name| dir.deleteTree(io, name) catch return false;
    return true;
}

test "linkVerdict: a link only for a Zig root whose ignored cache is absent" {
    try std.testing.expectEqual(Link.linked, linkVerdict(true, false, true, true));
    try std.testing.expectEqual(Link.no_build_zig, linkVerdict(false, false, true, true));
    try std.testing.expectEqual(Link.exists, linkVerdict(true, true, true, true));
    try std.testing.expectEqual(Link.not_ignored, linkVerdict(true, false, false, true));
    try std.testing.expectEqual(Link.no_main, linkVerdict(true, false, true, false));
}

test "boundVerdict: emptied only when every linking tree and the cache itself are idle" {
    const day = std.time.ms_per_day;
    const base: BoundOpts = .{ .live_tree = false, .recent_tree = false, .now_ms = 10 * day, .older_than_ms = 3 * day };
    try std.testing.expect(boundVerdict(base, 6 * day) != null); // idle 4 days
    try std.testing.expect(boundVerdict(base, 9 * day) == null); // written yesterday
    var recent = base;
    recent.recent_tree = true;
    try std.testing.expect(boundVerdict(recent, 1 * day) == null); // a linking tree was edited recently
    var live = base;
    live.live_tree = true;
    try std.testing.expect(boundVerdict(live, 0) == null);
}

test "envOff: the usual off spellings" {
    try std.testing.expect(envOff("off") and envOff("0") and envOff("FALSE") and envOff(" no "));
    try std.testing.expect(!envOff(null) and !envOff("1") and !envOff("on") and !envOff(""));
}
