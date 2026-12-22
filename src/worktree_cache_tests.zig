//! ADR 0401 against real git: the build-output sweep, its once-a-day stamp
//! and the shared Zig cache link. Every fixture lives in a fresh scratch dir
//! (git_dirs_tests.scratch); nothing here touches a real checkout.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const fx = @import("git_dirs_tests.zig");
const git_dirs = @import("git_dirs.zig");
const sweep_mod = @import("worktree_cache_sweep.zig");
const auto = @import("worktree_cache_auto.zig");
const share = @import("zig_cache_share.zig");
const lease = @import("worktree_lease.zig");

const day = std.time.ms_per_day;

fn supported() bool {
    return (builtin.os.tag == .macos or builtin.os.tag == .linux) and !git_dirs.envOverride();
}

fn exists(io: Io, path: []const u8) bool {
    return (Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch null) != null;
}

fn write(io: Io, a: Allocator, base: []const u8, rel: []const u8, data: []const u8) !void {
    const p = try std.fs.path.join(a, &.{ base, rel });
    if (std.fs.path.dirname(p)) |d| try Io.Dir.cwd().createDirPath(io, d);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = data });
}

fn at(a: Allocator, base: []const u8, rel: []const u8) []const u8 {
    return std.fs.path.join(a, &.{ base, rel }) catch unreachable;
}

const Fixture = struct {
    base: []const u8,
    root: []const u8,
    home: []const u8,

    /// A repo whose .gitignore covers the usual build output, one commit.
    fn init(io: Io, a: Allocator, ignore: []const u8, extra_tracked: []const []const u8) !Fixture {
        const base = try fx.scratch(io, a);
        const root = at(a, base, "repo");
        try fx.repoWithCommit(io, a, root);
        try write(io, a, root, ".gitignore", ignore);
        try write(io, a, root, "src/main.c", "int main(void){return 0;}\n");
        if (!fx.git(io, &.{ "-C", root, "add", ".gitignore", "src/main.c" })) return error.GitFailed;
        for (extra_tracked) |rel| {
            try write(io, a, root, rel, "tracked\n");
            if (!fx.git(io, &.{ "-C", root, "add", "-f", rel })) return error.GitFailed;
        }
        if (!fx.git(io, &.{ "-C", root, "commit", "-q", "-m", "base" })) return error.GitFailed;
        const home = at(a, base, "home");
        try Io.Dir.cwd().createDirPath(io, home);
        return .{ .base = base, .root = root, .home = home };
    }

    fn tree(f: Fixture, io: Io, a: Allocator, name: []const u8) ![]const u8 {
        const p = at(a, f.root, try std.fmt.allocPrint(a, ".graff/worktrees/{s}", .{name}));
        const br = try std.fmt.allocPrint(a, "worktree-{s}", .{name});
        if (!fx.git(io, &.{ "-C", f.root, "worktree", "add", "-q", "-b", br, p })) return error.WorktreeAddFailed;
        return Io.Dir.cwd().realPathFileAlloc(io, p, a);
    }

    fn opts(f: Fixture, now_ms: i64, dry: bool) sweep_mod.Opts {
        return .{ .repo = f.root, .home = f.home, .here = f.root, .now_ms = now_ms, .dry_run = dry, .older_than_ms = 3 * day };
    }
};

fn keptWhy(r: sweep_mod.Report, path: []const u8) ?[]const u8 {
    for (r.trees) |t| if (std.mem.eql(u8, t.path, path)) return t.kept;
    return null;
}

test "cache sweep: only ignored, untracked, real build-output dirs go; dry run deletes nothing" {
    if (!supported()) return error.SkipZigTest;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const saved = fx.hermetic();
    defer git_dirs.user_configs_for_test = saved;
    // zig-out is ignored but holds a tracked file; .next is not ignored.
    const f = try Fixture.init(io, a, "node_modules/\ntarget\nzig-out/\n.zig-cache\nscratch.log\n", &.{"zig-out/keep.txt"});
    defer Io.Dir.cwd().deleteTree(io, f.base) catch {};
    const wt = try f.tree(io, a, "task-old");
    const outside = at(a, f.base, "outside");
    try write(io, a, outside, "precious.txt", "do not delete\n");
    try write(io, a, wt, "node_modules/pkg/index.js", "module.exports = 1;\n");
    try write(io, a, wt, "src/sub/node_modules/x.js", "nested\n");
    try Io.Dir.cwd().symLink(io, at(a, outside, "precious.txt"), at(a, wt, "node_modules/link.txt"), .{});
    try Io.Dir.cwd().symLink(io, outside, at(a, wt, "target"), .{ .is_directory = true }); // a linked build dir
    try write(io, a, wt, "zig-out/bin/app", "binary\n");
    try write(io, a, wt, ".next/cache.bin", "user data, not ignored\n");
    try write(io, a, wt, "src/main.c", "int main(void){return 1;}\n"); // uncommitted edit
    try write(io, a, wt, "notes.txt", "untracked, not a cache\n");
    try write(io, a, wt, "scratch.log", "ignored, not a cache\n");

    const later = @import("util.zig").unixMs(io) + 10 * day;
    const dry = sweep_mod.sweep(std.testing.allocator, io, a, f.opts(later, true));
    try std.testing.expect(dry.listed);
    try std.testing.expectEqual(@as(usize, 2), dry.dirs); // node_modules and src/sub/node_modules
    try std.testing.expect(exists(io, at(a, wt, "node_modules/pkg/index.js")));
    try std.testing.expect(exists(io, at(a, wt, "src/sub/node_modules/x.js")));

    const r = sweep_mod.sweep(std.testing.allocator, io, a, f.opts(later, false));
    try std.testing.expectEqual(@as(usize, 2), r.dirs);
    try std.testing.expect(r.bytes > 0);
    try std.testing.expect(!exists(io, at(a, wt, "node_modules")));
    try std.testing.expect(!exists(io, at(a, wt, "src/sub/node_modules")));
    // Kept: tracked content, non-ignored dir, the symlink and its target, user files.
    try std.testing.expect(exists(io, at(a, wt, "zig-out/bin/app")));
    try std.testing.expect(exists(io, at(a, wt, "zig-out/keep.txt")));
    try std.testing.expect(exists(io, at(a, wt, ".next/cache.bin")));
    try std.testing.expect(exists(io, at(a, wt, "target")));
    try std.testing.expect(exists(io, at(a, outside, "precious.txt")));
    try std.testing.expect(exists(io, at(a, wt, "notes.txt")));
    try std.testing.expect(exists(io, at(a, wt, "scratch.log")));
    const edited = try Io.Dir.cwd().readFileAlloc(io, at(a, wt, "src/main.c"), a, .limited(256));
    try std.testing.expectEqualStrings("int main(void){return 1;}\n", edited);
    // Nothing left behind in the trash.
    var trash = try Io.Dir.cwd().openDir(io, at(a, f.root, sweep_mod.trash_rel), .{ .iterate = true });
    defer trash.close(io);
    var it = trash.iterate();
    try std.testing.expect((try it.next(io)) == null);
}

test "cache sweep: recent, leased, session-owned, current and unmanaged trees are kept" {
    if (!supported()) return error.SkipZigTest;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const saved = fx.hermetic();
    defer git_dirs.user_configs_for_test = saved;
    const f = try Fixture.init(io, a, "node_modules/\n", &.{});
    defer Io.Dir.cwd().deleteTree(io, f.base) catch {};
    const recent = try f.tree(io, a, "task-recent");
    const leased = try f.tree(io, a, "task-leased");
    const session = try f.tree(io, a, "session-1-deadbeef"); // pid 1 is alive
    const unmanaged = at(a, f.base, "elsewhere");
    try std.testing.expect(fx.git(io, &.{ "-C", f.root, "worktree", "add", "-q", "-b", "side", unmanaged }));
    for ([_][]const u8{ recent, leased, session, unmanaged }) |t| try write(io, a, t, "node_modules/x.js", "x\n");

    // A presence record of this (live) process owns `leased`.
    const id = lease.identityAt(std.testing.allocator, io, a, leased).id;
    var owner = lease.selfOwner(io, id, "fixture", 0);
    owner.identity = id;
    try write(io, a, f.home, ".graff/live/fixture.json", try @import("presence_record.zig").formatRecord(a, owner));

    const now = @import("util.zig").unixMs(io);
    const r = sweep_mod.sweep(std.testing.allocator, io, a, f.opts(now, false));
    try std.testing.expectEqual(@as(usize, 0), r.dirs);
    try std.testing.expect(std.mem.indexOf(u8, keptWhy(r, recent).?, "modified within") != null);
    try std.testing.expect(std.mem.indexOf(u8, keptWhy(r, leased).?, "live owner") != null);
    try std.testing.expect(std.mem.indexOf(u8, keptWhy(r, session).?, "session process") != null);
    try std.testing.expect(keptWhy(r, unmanaged) == null); // not a graff tree: never even considered

    // Ten days on, only the ownerless managed tree is swept.
    var later = f.opts(now + 10 * day, false);
    const r2 = sweep_mod.sweep(std.testing.allocator, io, a, later);
    try std.testing.expectEqual(@as(usize, 1), r2.dirs);
    try std.testing.expect(!exists(io, at(a, recent, "node_modules")));
    try std.testing.expect(exists(io, at(a, leased, "node_modules/x.js")));
    try std.testing.expect(exists(io, at(a, session, "node_modules/x.js")));
    try std.testing.expect(exists(io, at(a, unmanaged, "node_modules/x.js")));

    // The process's own checkout is never swept.
    try write(io, a, recent, "node_modules/y.js", "y\n");
    later.here = recent;
    const r3 = sweep_mod.sweep(std.testing.allocator, io, a, later);
    try std.testing.expectEqualStrings("current checkout", keptWhy(r3, recent).?);
    try std.testing.expect(exists(io, at(a, recent, "node_modules/y.js")));
    // Without a home the registry cannot be read, so every tree stays.
    later.here = f.root;
    later.home = "";
    const r4 = sweep_mod.sweep(std.testing.allocator, io, a, later);
    try std.testing.expectEqual(@as(usize, 0), r4.dirs);
}

test "cache sweep stamp: at most once a day per repository" {
    if (!supported()) return error.SkipZigTest;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const base = try fx.scratch(io, a);
    defer Io.Dir.cwd().deleteTree(io, base) catch {};
    try Io.Dir.cwd().createDirPath(io, at(a, base, ".graff"));
    const t0: i64 = 1_000 * day;
    try std.testing.expect(auto.due(io, a, base, t0));
    try std.testing.expect(auto.claim(io, a, base, t0));
    try std.testing.expect(!auto.claim(io, a, base, t0 + std.time.ms_per_hour));
    try std.testing.expect(!auto.due(io, a, base, t0 + day - 1));
    try std.testing.expect(auto.claim(io, a, base, t0 + day + 1));
    // A stamp from the future (clock moved back) waits instead of repeating.
    try std.testing.expect(!auto.due(io, a, base, t0));
    // A repo without a real .graff directory gets no stamp.
    try std.testing.expect(!auto.claim(io, a, at(a, base, "missing"), t0));
}

fn expectSplitCache(io: Io, a: Allocator, cache: []const u8, shared: []const u8) !void {
    const st = try Io.Dir.cwd().statFile(io, cache, .{ .follow_symlinks = false });
    try std.testing.expectEqual(Io.File.Kind.directory, st.kind);
    for ([_][]const u8{ "c", "h", "o", "z" }) |name| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const target = buf[0..try Io.Dir.cwd().readLink(io, at(a, cache, name), &buf)];
        try std.testing.expectEqualStrings(at(a, shared, name), target);
        const dest = try Io.Dir.cwd().statFile(io, target, .{ .follow_symlinks = false });
        try std.testing.expectEqual(Io.File.Kind.directory, dest.kind);
    }
}

test "shared zig cache: linked only for an ignored, absent .zig-cache under build.zig" {
    if (!supported()) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const saved = fx.hermetic();
    defer git_dirs.user_configs_for_test = saved;
    share.test_enable = true;
    defer share.test_enable = false;

    const zig = try Fixture.init(io, a, ".zig-cache\nzig-out\n", &.{"build.zig"});
    defer Io.Dir.cwd().deleteTree(io, zig.base) catch {};
    const linked = try zig.tree(io, a, "task-zig");
    try std.testing.expectEqual(share.Link.linked, share.linkNew(gpa, io, a, linked));
    const cache = at(a, linked, ".zig-cache");
    const shared = at(a, zig.root, share.shared_rel);
    try expectSplitCache(io, a, cache, shared);
    // The links are ignored: the tree stays clean.
    try std.testing.expectEqualStrings("", @import("worktree_base.zig").text(gpa, io, a, &.{ "git", "-C", linked, "status", "--porcelain" }));
    // An existing .zig-cache is never replaced.
    try std.testing.expectEqual(share.Link.exists, share.linkNew(gpa, io, a, linked));
    // Not the main checkout itself.
    try std.testing.expectEqual(share.Link.no_main, share.linkNew(gpa, io, a, zig.root));
    try std.testing.expect(!exists(io, at(a, zig.root, ".zig-cache")));

    // Removing the local directory during agent cleanup keeps shared files.
    try write(io, a, shared, "h/manifest.txt", "cached\n");
    try Io.Dir.cwd().deleteTree(io, cache);
    try std.testing.expect(exists(io, at(a, shared, "h/manifest.txt")));
    // Legacy whole-cache links still protect live users; never replace them.
    try Io.Dir.cwd().symLink(io, shared, cache, .{ .is_directory = true });
    try std.testing.expectEqual(share.Link.exists, share.linkNew(gpa, io, a, linked));
    try std.testing.expect(share.linksTo(io, a, linked, shared));

    // No build.zig at the root: no link.
    const plain = try Fixture.init(io, a, ".zig-cache\n", &.{});
    defer Io.Dir.cwd().deleteTree(io, plain.base) catch {};
    const p_tree = try plain.tree(io, a, "task-plain");
    try std.testing.expectEqual(share.Link.no_build_zig, share.linkNew(gpa, io, a, p_tree));
    // .zig-cache not ignored: no link.
    const unignored = try Fixture.init(io, a, "zig-out\n", &.{"build.zig"});
    defer Io.Dir.cwd().deleteTree(io, unignored.base) catch {};
    const u_tree = try unignored.tree(io, a, "task-unignored");
    try std.testing.expectEqual(share.Link.not_ignored, share.linkNew(gpa, io, a, u_tree));
    try std.testing.expect(!exists(io, at(a, u_tree, ".zig-cache")));
    // Keep the original conservative ignore check on the absent path.
    const slash = try Fixture.init(io, a, ".zig-cache/\n", &.{"build.zig"});
    defer Io.Dir.cwd().deleteTree(io, slash.base) catch {};
    const s_tree = try slash.tree(io, a, "task-slash");
    try std.testing.expectEqual(share.Link.not_ignored, share.linkNew(gpa, io, a, s_tree));
    try std.testing.expect(!exists(io, at(a, s_tree, ".zig-cache")));
    // Turned off: no link.
    share.test_enable = false;
    const off_tree = try zig.tree(io, a, "task-off");
    try std.testing.expectEqual(share.Link.disabled, share.linkNew(gpa, io, a, off_tree));
    try std.testing.expect(!exists(io, at(a, off_tree, ".zig-cache")));
}

test "shared zig cache #2049: test scratch stays confined to each worktree, artifacts are reused" {
    if (!supported()) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const saved = fx.hermetic();
    defer git_dirs.user_configs_for_test = saved;
    share.test_enable = true;
    defer share.test_enable = false;
    const f = try Fixture.init(io, a, ".zig-cache\n", &.{"build.zig"});
    defer Io.Dir.cwd().deleteTree(io, f.base) catch {};
    const first = try f.tree(io, a, "task-first");
    const second = try f.tree(io, a, "task-second");
    for ([_][]const u8{ first, second }) |wt|
        try std.testing.expectEqual(share.Link.linked, share.linkNew(gpa, io, a, wt));

    // std.testing.tmpDir uses this cwd-relative path. Exercise the same in-root
    // dependency link as #1748 without changing the test process's cwd.
    const scratch = ".zig-cache/tmp/test/checkout/node_modules/";
    try write(io, a, first, scratch ++ ".store/pkg/guide.md", "guide\n");
    try Io.Dir.cwd().symLink(io, ".store/pkg", at(a, first, scratch ++ "pkg"), .{ .is_directory = true });
    const policy = @import("harness_policy.zig");
    try std.testing.expect(policy.noSymlinkEscape(io, scratch ++ "pkg/guide.md", first));
    try std.testing.expect(!exists(io, at(a, second, scratch ++ "pkg/guide.md")));
    try std.testing.expect(!exists(io, at(a, f.root, share.shared_rel ++ "/tmp")));
    try write(io, a, first, ".zig-cache/o/abc/artifact.o", "object\n");
    try std.testing.expect(exists(io, at(a, second, ".zig-cache/o/abc/artifact.o")));
    try std.testing.expect(!policy.noSymlinkEscape(io, ".zig-cache/o/abc/artifact.o", first));
}

test "cache sweep and the shared zig cache: never through the link; bounded on its own" {
    if (!supported()) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const saved = fx.hermetic();
    defer git_dirs.user_configs_for_test = saved;
    share.test_enable = true;
    defer share.test_enable = false;
    const f = try Fixture.init(io, a, ".zig-cache\nzig-out\n", &.{"build.zig"});
    defer Io.Dir.cwd().deleteTree(io, f.base) catch {};
    const wt = try f.tree(io, a, "task-zig");
    try std.testing.expectEqual(share.Link.linked, share.linkNew(gpa, io, a, wt));
    const shared = at(a, f.root, share.shared_rel);
    try write(io, a, shared, "o/abc/artifact.o", "object\n");
    try write(io, a, wt, "zig-out/bin/app", "binary\n");
    const scratch = at(a, wt, ".zig-cache/tmp");
    try write(io, a, scratch, "test/fixture", "local\n");
    const outside = at(a, f.base, "outside");
    try write(io, a, outside, "keep", "outside\n");
    try Io.Dir.cwd().symLink(io, outside, at(a, shared, "h/foreign"), .{ .is_directory = true });
    try Io.Dir.cwd().symLink(io, outside, at(a, scratch, "foreign"), .{ .is_directory = true });
    const now = @import("util.zig").unixMs(io);

    // A live tree keeps the shared cache however old and large.
    var o = f.opts(now + 10 * day, false);
    o.here = wt;
    const live = sweep_mod.sweep(gpa, io, a, o);
    try std.testing.expectEqual(share.Action.kept, live.shared.action);
    try std.testing.expect(exists(io, at(a, shared, "o/abc/artifact.o")));

    // Idle everywhere: local tmp and zig-out go, shared targets empty in place.
    o.here = f.root;
    o.dry_run = true;
    const dry = sweep_mod.sweep(gpa, io, a, o);
    try std.testing.expectEqual(share.Action.would_remove, dry.shared.action);
    try std.testing.expectEqual(@as(usize, 2), dry.dirs);
    try std.testing.expect(exists(io, at(a, scratch, "test/fixture")));
    try std.testing.expect(exists(io, at(a, shared, "o/abc/artifact.o")));
    o.dry_run = false;
    const r = sweep_mod.sweep(gpa, io, a, o);
    try std.testing.expectEqual(@as(usize, 2), r.dirs);
    try std.testing.expect(!exists(io, at(a, wt, "zig-out")));
    try std.testing.expect(!exists(io, scratch));
    try std.testing.expectEqual(share.Action.removed, r.shared.action);
    try std.testing.expect(!exists(io, at(a, shared, "o/abc")));
    try std.testing.expect(!exists(io, at(a, shared, "h/foreign")));
    try std.testing.expect(exists(io, at(a, outside, "keep")));
    try expectSplitCache(io, a, at(a, wt, ".zig-cache"), shared);

    // A substituted tmp symlink is not a directory to sweep. Empty shared
    // targets alone should not be reported as newly reclaimed bytes.
    try Io.Dir.cwd().symLink(io, outside, scratch, .{ .is_directory = true });
    const again = sweep_mod.sweep(gpa, io, a, o);
    try std.testing.expectEqual(@as(usize, 0), again.dirs);
    try std.testing.expectEqual(share.Action.kept, again.shared.action);
    try std.testing.expectEqual(@as(u64, 0), again.bytes);
    try std.testing.expect(exists(io, scratch));
    try std.testing.expect(exists(io, at(a, outside, "keep")));

    // Recently used and small: kept.
    try write(io, a, shared, "h/m.txt", "manifest\n");
    const fresh = f.opts(now, false);
    const kept = sweep_mod.sweep(gpa, io, a, fresh);
    try std.testing.expectEqual(share.Action.kept, kept.shared.action);
    try std.testing.expect(exists(io, at(a, shared, "h/m.txt")));

    // A foreign symlink substituted for an artifact target prevents both
    // new links and reclamation. Nothing outside or in other targets goes.
    const objects = at(a, shared, "o");
    try Io.Dir.cwd().deleteDir(io, objects);
    try Io.Dir.cwd().symLink(io, outside, objects, .{ .is_directory = true });
    const other = try f.tree(io, a, "task-other");
    try std.testing.expectEqual(share.Link.failed, share.linkNew(gpa, io, a, other));
    try std.testing.expect(!exists(io, at(a, other, ".zig-cache")));
    const unsafe_cache = sweep_mod.sweep(gpa, io, a, o);
    try std.testing.expectEqual(share.Action.kept, unsafe_cache.shared.action);
    try std.testing.expect(exists(io, at(a, shared, "h/m.txt")));
    try std.testing.expect(exists(io, at(a, outside, "keep")));
}

fn touchOld(io: Io, path: []const u8) !void {
    const runner = @import("process_runner.zig");
    const r = try runner.runCapped(std.testing.allocator, io, &.{ "find", path, "-exec", "touch", "-h", "-t", "202001010000", "{}", "+" }, 4096, 4096, 30_000);
    defer std.testing.allocator.free(r.stdout);
    defer std.testing.allocator.free(r.stderr);
    try std.testing.expect(runner.ranOk(r));
}

test "cache sweep: recent git state (HEAD, index, logs) is activity even when no file changed" {
    if (!supported()) return error.SkipZigTest;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const saved = fx.hermetic();
    defer git_dirs.user_configs_for_test = saved;
    const f = try Fixture.init(io, a, "node_modules/\n", &.{});
    defer Io.Dir.cwd().deleteTree(io, f.base) catch {};
    const wt = try f.tree(io, a, "task-git");
    try write(io, a, wt, "node_modules/x.js", "x\n");
    try touchOld(io, wt); // every file in the tree is years old
    const now = @import("util.zig").unixMs(io);
    const r = sweep_mod.sweep(std.testing.allocator, io, a, f.opts(now, true));
    try std.testing.expectEqual(@as(usize, 0), r.dirs);
    try std.testing.expect(std.mem.indexOf(u8, keptWhy(r, wt).?, "modified within") != null);
    // Once the tree's git dir is old too, the tree is idle.
    try touchOld(io, lease.identityAt(std.testing.allocator, io, a, wt).id);
    const r2 = sweep_mod.sweep(std.testing.allocator, io, a, f.opts(now, true));
    try std.testing.expectEqual(@as(usize, 1), r2.dirs);
}

test "shared zig cache: a recent tree that does not link to it does not hold it" {
    if (!supported()) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const saved = fx.hermetic();
    defer git_dirs.user_configs_for_test = saved;
    share.test_enable = true;
    defer share.test_enable = false;
    const f = try Fixture.init(io, a, ".zig-cache\n", &.{"build.zig"});
    defer Io.Dir.cwd().deleteTree(io, f.base) catch {};
    const linked = try f.tree(io, a, "task-linked");
    try std.testing.expectEqual(share.Link.linked, share.linkNew(gpa, io, a, linked));
    const shared = at(a, f.root, share.shared_rel);
    try write(io, a, shared, "o/abc/artifact.o", "object\n");
    const now = @import("util.zig").unixMs(io);
    // A tree without the link is created "now"; ten days on it is recent
    // only relative to a now_ms we choose, so age the shared cache instead
    // by sweeping as of ten days later with a fresh, unlinked tree.
    share.test_enable = false;
    const other = try f.tree(io, a, "task-other");
    try std.testing.expect(!share.linksTo(io, a, other, shared));
    try std.testing.expect(share.linksTo(io, a, linked, shared));
    var o = f.opts(now + 10 * day, true);
    o.here = other; // the unlinked tree is even the current checkout
    const r = sweep_mod.sweep(gpa, io, a, o);
    try std.testing.expectEqual(share.Action.would_remove, r.shared.action);
    try std.testing.expect(exists(io, at(a, shared, "o/abc/artifact.o")));
}
