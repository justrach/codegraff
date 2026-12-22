//! ADR 0401: delete regenerable build output inside idle worktrees that
//! graff manages, without touching the trees themselves.
//!
//! Retention (ADR 0147, #112, #1118) rightly keeps dirty and unique-commit
//! trees; their `target/`, `node_modules/`, `.zig-cache/`… stayed with them.
//! This sweep removes only those directories, and only when every check
//! passes; anything it cannot verify is kept:
//!
//! - the tree is a linked worktree under a `.graff/worktrees/` directory,
//!   not the main checkout, not locked, not the process's own cwd;
//! - no live or unverifiable owner: auto-isolate session pid, presence
//!   registry record (the same checks as `prune older-than`);
//! - nothing outside build output, `.git` and nested graff trees changed
//!   within the window (the build-output dirs' own top level counts too,
//!   and so does the tree's git state: HEAD, index, logs/HEAD);
//! - the directory is real (never a symlink), git reports it ignored, and
//!   `git ls-files` finds no tracked file inside it.
//!
//! Removal moves the directory into `<main>/.graff/sweep-trash/` first (one
//! atomic rename on the same volume) and deletes it there.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const process_runner = @import("process_runner.zig");
const prune = @import("worktree_prune.zig");
const lease = @import("worktree_lease.zig");
const walk = @import("worktree_cache_walk.zig");
const share = @import("zig_cache_share.zig");

pub const default_days: i64 = 3;
pub const trash_rel = ".graff/sweep-trash";
const max_candidates: usize = 256;

pub const Opts = struct {
    /// Absolute path of any checkout of the repository.
    repo: []const u8,
    /// Home holding the presence registry; empty keeps every tree.
    home: []const u8,
    /// Physical cwd of the sweeping process; empty keeps every tree.
    here: []const u8,
    older_than_ms: i64 = default_days * std.time.ms_per_day,
    now_ms: i64,
    dry_run: bool = false,
};

pub const Removed = struct { rel: []const u8, bytes: u64 };

pub const Tree = struct {
    path: []const u8,
    /// Why nothing was removed; null when the tree was swept.
    kept: ?[]const u8 = null,
    removed: []const Removed = &.{},
};

pub const Report = struct {
    /// False when the repository's worktrees could not be listed.
    listed: bool = false,
    trees: []const Tree = &.{},
    bytes: u64 = 0,
    dirs: usize = 0,
    swept_trees: usize = 0,
    shared: share.Bound = .{},
};

/// `<x>/.graff/worktrees/<name>`: a tree graff created.
pub fn isManagedPath(path: []const u8) bool {
    const parent = std.fs.path.dirname(path) orelse return false;
    if (!std.mem.eql(u8, std.fs.path.basename(parent), "worktrees")) return false;
    const graff = std.fs.path.dirname(parent) orelse return false;
    return std.mem.eql(u8, std.fs.path.basename(graff), ".graff");
}

pub fn insideTree(here: []const u8, tree: []const u8) bool {
    if (here.len == 0 or tree.len == 0) return false;
    if (!std.mem.startsWith(u8, here, tree)) return false;
    return here.len == tree.len or here[tree.len] == '/';
}

const Keep = struct { why: []const u8, live: bool };

/// Owner and lease checks, before any filesystem walk.
fn ownerKeep(gpa: Allocator, io: Io, arena: Allocator, e: prune.Entry, o: Opts, current_id: []const u8, git_dir: *[]const u8) ?Keep {
    if (o.here.len == 0 or current_id.len == 0) return .{ .why = "could not verify the current checkout", .live = true };
    if (insideTree(o.here, e.path)) return .{ .why = "current checkout", .live = true };
    if (e.locked) return .{ .why = "locked worktree", .live = true };
    if (@import("worktree_reap.zig").sessionPid(e.branch)) |pid| {
        if (@import("proc_identity.zig").probe(io, pid) != .gone) return .{ .why = "live or unverified session process", .live = true };
    } else if (std.mem.startsWith(u8, prune.shortBranch(e.branch), "worktree-session-")) return .{ .why = "unverifiable session process", .live = true };
    const id = lease.identityAt(gpa, io, arena, e.path);
    if (id.kind == .not_git or id.id.len == 0) return .{ .why = "unverifiable checkout identity", .live = true };
    git_dir.* = id.id; // a linked tree's identity is its own git dir
    if (std.mem.eql(u8, id.id, current_id)) return .{ .why = "current checkout", .live = true };
    if (prune.registeredOwnerIn(io, arena, o.home, id.id)) return .{ .why = "live owner or unverifiable registry", .live = true };
    return null;
}

fn gitArgv(arena: Allocator, wt: []const u8, tail: []const []const u8, paths: []const []const u8) ?[]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    argv.appendSlice(arena, &.{ "git", "--no-optional-locks", "-c", "core.fsmonitor=false", "-c", "core.quotePath=false", "-C", wt }) catch return null;
    argv.appendSlice(arena, tail) catch return null;
    argv.append(arena, "--") catch return null;
    argv.appendSlice(arena, paths) catch return null;
    return argv.items;
}

/// Plain names only: no glob or quoting characters git could read as a
/// pattern or quote in its output. Anything else is kept, unverified.
pub fn plainRel(rel: []const u8) bool {
    if (rel.len == 0 or rel[0] == '-') return false;
    for (rel) |c| {
        if (c < 0x20 or c == 0x7f) return false;
        if (std.mem.indexOfScalar(u8, "*?[]\\\"!:", c) != null) return false;
    }
    return true;
}

fn inList(list: []const u8, rel: []const u8, prefix_ok: bool) bool {
    var it = std.mem.tokenizeAny(u8, list, "\x00\n");
    while (it.next()) |p| {
        if (p.len == 0) continue;
        if (std.mem.eql(u8, std.mem.trimEnd(u8, p, "/"), rel)) return true;
        if (prefix_ok and p.len > rel.len and std.mem.startsWith(u8, p, rel) and p[rel.len] == '/') return true;
    }
    return false;
}

/// The candidates git calls ignored and holding no tracked file. Null when
/// either git call fails, which keeps all of them.
pub fn verifyWithGit(gpa: Allocator, io: Io, arena: Allocator, wt: []const u8, cands: []const []const u8) ?[]const []const u8 {
    if (cands.len > max_candidates) return null;
    var plain_list: std.ArrayList([]const u8) = .empty;
    for (cands) |c| if (plainRel(c)) plain_list.append(arena, c) catch return null;
    const plain = plain_list.items;
    if (plain.len == 0) return &.{};
    const tracked = process_runner.runCapped(gpa, io, gitArgv(arena, wt, &.{ "--literal-pathspecs", "ls-files", "-z" }, plain) orelse return null, 1 << 22, 8192, 60_000) catch return null;
    defer {
        gpa.free(tracked.stdout);
        gpa.free(tracked.stderr);
    }
    if (!process_runner.ranOk(tracked) or tracked.stdout_truncated) return null;
    const ign = process_runner.runCapped(gpa, io, gitArgv(arena, wt, &.{"check-ignore"}, plain) orelse return null, 1 << 20, 8192, 60_000) catch return null;
    defer {
        gpa.free(ign.stdout);
        gpa.free(ign.stderr);
    }
    // check-ignore: 0 = some ignored, 1 = none, anything else = failure.
    const code: ?u8 = switch (ign.term) {
        .exited => |c| c,
        else => null,
    };
    if (code == null or (code.? != 0 and code.? != 1) or ign.stdout_truncated or ign.timed_out) return null;
    var ok: std.ArrayList([]const u8) = .empty;
    for (plain) |c| {
        if (inList(tracked.stdout, c, true)) continue; // tracked content: never build output
        if (!inList(ign.stdout, c, false)) continue; // not ignored: user files
        ok.append(arena, c) catch return null;
    }
    return ok.items;
}

/// `<main>/.graff/sweep-trash` when `.graff` is a real directory.
fn trashDir(io: Io, arena: Allocator, main_root: []const u8) ?[]const u8 {
    const graff = std.fs.path.join(arena, &.{ main_root, ".graff" }) catch return null;
    const st = Io.Dir.cwd().statFile(io, graff, .{ .follow_symlinks = false }) catch return null;
    if (st.kind != .directory) return null;
    const t = std.fs.path.join(arena, &.{ main_root, trash_rel }) catch return null;
    Io.Dir.cwd().createDirPath(io, t) catch return null;
    const tst = Io.Dir.cwd().statFile(io, t, .{ .follow_symlinks = false }) catch return null;
    return if (tst.kind == .directory) t else null;
}

/// Remove one verified directory. Re-checks, right before acting, that it is
/// still a real directory and that this process has not moved into the tree.
fn removeOne(io: Io, arena: Allocator, tree: []const u8, rel: []const u8, trash: ?[]const u8) bool {
    if (insideTree(currentPath(io, arena), tree)) return false;
    const abs = std.fs.path.join(arena, &.{ tree, rel }) catch return false;
    // In particular, never reach tmp/ through a replaced .zig-cache link.
    var parent = Io.Dir.cwd().openDir(io, std.fs.path.dirname(abs) orelse return false, .{ .follow_symlinks = false }) catch return false;
    defer parent.close(io);
    const name = std.fs.path.basename(abs);
    const st = parent.statFile(io, name, .{ .follow_symlinks = false }) catch return false;
    if (st.kind != .directory) return false;
    if (trash) |t| {
        var raw: [6]u8 = undefined;
        io.random(&raw);
        const hex = std.fmt.bytesToHex(raw, .lower);
        const dest = std.fmt.allocPrint(arena, "{s}/{s}-{s}", .{ t, hex, name }) catch return false;
        if (parent.rename(name, .cwd(), dest, io)) |_| {
            Io.Dir.cwd().deleteTree(io, dest) catch {}; // a leftover is cleared by the next sweep
            return true;
        } else |_| {}
    }
    parent.deleteTree(io, name) catch return false; // never follows links
    return true;
}

pub fn currentPath(io: Io, arena: Allocator) []const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.process.currentPath(io, &buf) catch return "";
    return arena.dupe(u8, buf[0..n]) catch "";
}

fn daysText(arena: Allocator, ms: i64) []const u8 {
    const days = @as(f64, @floatFromInt(ms)) / @as(f64, @floatFromInt(std.time.ms_per_day));
    return std.fmt.allocPrint(arena, "modified within the last {d:.1} day(s)", .{days}) catch "modified recently";
}

/// Sweep every managed worktree of `o.repo`, then apply the shared Zig
/// cache's bound. Prints nothing; callers render the report.
pub fn sweep(gpa: Allocator, io: Io, arena: Allocator, o: Opts) Report {
    var report: Report = .{};
    if (comptime builtin.os.tag == .windows) return report;
    const listed = process_runner.runCapped(gpa, io, &.{ "git", "--no-optional-locks", "-C", o.repo, "worktree", "list", "--porcelain" }, 1 << 20, 8192, 30_000) catch return report;
    defer {
        gpa.free(listed.stdout);
        gpa.free(listed.stderr);
    }
    if (!process_runner.ranOk(listed) or listed.stdout_truncated) return report;
    const entries = prune.parseEntries(arena, arena.dupe(u8, listed.stdout) catch return report) catch return report;
    const main_root = prune.mainWorktreePath(lease.commonDirAt(gpa, io, arena, o.repo));
    if (!std.fs.path.isAbsolute(main_root)) return report;
    report.listed = true;
    const current_id = if (o.here.len > 0) lease.identityAt(gpa, io, arena, o.here).id else "";
    const trash = if (o.dry_run) null else trashDir(io, arena, main_root);
    if (trash) |t| clearTrash(io, arena, t);

    var trees: std.ArrayList(Tree) = .empty;
    // Only trees whose .zig-cache links to the shared cache hold it open.
    const shared_path = share.sharedPath(arena, main_root) orelse "";
    var live_tree = false;
    var recent_tree = false;
    for (entries) |e| {
        if (e.bare or e.prunable or !isManagedPath(e.path) or std.mem.eql(u8, e.path, main_root)) continue;
        const uses_shared = share.linksTo(io, arena, e.path, shared_path);
        var git_dir: []const u8 = "";
        if (ownerKeep(gpa, io, arena, e, o, current_id, &git_dir)) |k| {
            live_tree = live_tree or (k.live and uses_shared);
            trees.append(arena, .{ .path = e.path, .kept = k.why }) catch break;
            continue;
        }
        const w = walk.walk(io, arena, e.path) orelse {
            recent_tree = recent_tree or uses_shared;
            trees.append(arena, .{ .path = e.path, .kept = "could not read the whole tree" }) catch break;
            continue;
        };
        const newest = @max(w.newest_ms, walk.gitStateNewest(io, arena, git_dir));
        if (o.now_ms - newest < o.older_than_ms) {
            recent_tree = recent_tree or uses_shared;
            trees.append(arena, .{ .path = e.path, .kept = daysText(arena, o.older_than_ms) }) catch break;
            continue;
        }
        if (w.candidates.len == 0) continue; // idle, nothing to reclaim: not worth a line
        const verified = verifyWithGit(gpa, io, arena, e.path, w.candidates) orelse {
            trees.append(arena, .{ .path = e.path, .kept = "could not verify its build output with git" }) catch break;
            continue;
        };
        if (verified.len == 0) continue;
        var removed: std.ArrayList(Removed) = .empty;
        for (verified) |candidate| {
            // The root passed git's ignored/untracked checks. In a split Zig
            // cache, reclaim only local scratch; keep the artifact links.
            const rel = if (uses_shared and std.mem.eql(u8, candidate, ".zig-cache")) ".zig-cache/tmp" else candidate;
            const abs = std.fs.path.join(arena, &.{ e.path, rel }) catch continue;
            const bytes = walk.bytesUnder(io, arena, abs) orelse continue;
            if (!o.dry_run and !removeOne(io, arena, e.path, rel, trash)) continue;
            removed.append(arena, .{ .rel = rel, .bytes = bytes }) catch break;
            report.bytes +|= bytes;
            report.dirs += 1;
        }
        if (removed.items.len > 0) report.swept_trees += 1;
        trees.append(arena, .{ .path = e.path, .removed = removed.items }) catch break;
    }
    report.trees = trees.items;
    report.shared = share.bound(io, arena, main_root, .{
        .live_tree = live_tree,
        .recent_tree = recent_tree,
        .now_ms = o.now_ms,
        .older_than_ms = o.older_than_ms,
        .dry_run = o.dry_run,
    });
    if (report.shared.action == .removed or report.shared.action == .would_remove) report.bytes +|= report.shared.bytes;
    return report;
}

/// Delete what an interrupted sweep left in the trash.
fn clearTrash(io: Io, arena: Allocator, trash: []const u8) void {
    var dir = Io.Dir.cwd().openDir(io, trash, .{ .iterate = true, .follow_symlinks = false }) catch return;
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |e| names.append(arena, arena.dupe(u8, e.name) catch continue) catch break;
    for (names.items) |n| dir.deleteTree(io, n) catch {};
}

test "isManagedPath: only trees under a .graff/worktrees directory" {
    try std.testing.expect(isManagedPath("/r/.graff/worktrees/task-a"));
    try std.testing.expect(isManagedPath("/r/.graff/worktrees/x/.graff/worktrees/agent-1"));
    try std.testing.expect(!isManagedPath("/r"));
    try std.testing.expect(!isManagedPath("/r/.worktrees/wt"));
    try std.testing.expect(!isManagedPath("/r/worktrees/x"));
    try std.testing.expect(!isManagedPath("/r/.graff/worktrees"));
}

test "insideTree: the tree itself and paths below it, not siblings" {
    try std.testing.expect(insideTree("/r/.graff/worktrees/a", "/r/.graff/worktrees/a"));
    try std.testing.expect(insideTree("/r/.graff/worktrees/a/src", "/r/.graff/worktrees/a"));
    try std.testing.expect(!insideTree("/r/.graff/worktrees/ab", "/r/.graff/worktrees/a"));
    try std.testing.expect(!insideTree("", "/r/.graff/worktrees/a"));
}

test "plainRel: glob, quoting and control characters are never handed to git" {
    try std.testing.expect(plainRel("node_modules"));
    try std.testing.expect(plainRel("apps/web app/node_modules"));
    try std.testing.expect(!plainRel("a[1]/node_modules"));
    try std.testing.expect(!plainRel("odd\"name/target"));
    try std.testing.expect(!plainRel("line\nbreak/target"));
    try std.testing.expect(!plainRel("-x/target"));
}

test "inList: tracked content matches by prefix, ignore output only exactly" {
    const list = "node_modules/a.js\x00target\x00";
    try std.testing.expect(inList(list, "node_modules", true));
    try std.testing.expect(!inList(list, "node_modules", false));
    try std.testing.expect(inList(list, "target", false));
    try std.testing.expect(!inList(list, "node", true));
}
