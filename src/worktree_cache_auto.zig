//! ADR 0401: when the build-output sweep runs, and how it reports.
//!
//! Automatic: boot arms it at the same place it reaps orphan session trees
//! (session_start), with the policy decided there: interactive REPL and ACP
//! sessions only, never `-p` one-shots or `--json` runs (they exit before a
//! background sweep could finish), and never with `GRAFF_CACHE_SWEEP=off`.
//! Nothing runs during boot. Once the session is ready for input (the REPL's
//! input history is loaded; ACP `session/new` has settled the cwd),
//! `startIfArmed` does an in-process precheck (no spawn: resolve the repo,
//! look for `<main>/.graff/worktrees`, read the stamp) and only then starts
//! a detached thread. The stamp `<main>/.graff/cache-sweep.stamp` limits it
//! to once a day per repository. A sweep that reclaimed something leaves one
//! dim line for the next root request.
//!
//! Manual: `graff worktree prune --caches [--older-than <days>] [--dry-run]`.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const sweep_mod = @import("worktree_cache_sweep.zig");
const walk = @import("worktree_cache_walk.zig");
const share = @import("zig_cache_share.zig");
const prune = @import("worktree_prune.zig");
const util = @import("util.zig");

pub const stamp_rel = ".graff/cache-sweep.stamp";
pub const once_ms: i64 = std.time.ms_per_day;
const alloc = std.heap.smp_allocator;

pub const ArmOpts = struct {
    oneshot: bool,
    json: bool,
    /// `GRAFF_CACHE_SWEEP`
    toggle: ?[]const u8 = null,
    /// `GRAFF_CACHE_SWEEP_DAYS`
    days: ?[]const u8 = null,
};

var armed: std.atomic.Value(bool) = .init(false);
var started: std.atomic.Value(bool) = .init(false);
var window_ms: i64 = sweep_mod.default_days * std.time.ms_per_day;

/// The policy, pure: may this process sweep automatically?
pub fn shouldArm(o: ArmOpts) bool {
    if (comptime builtin.os.tag == .windows) return false;
    return !o.oneshot and !o.json and !share.envOff(o.toggle);
}

/// `GRAFF_CACHE_SWEEP_DAYS`, or the default when unset or invalid.
pub fn windowFromEnv(v: ?[]const u8) i64 {
    const ms = prune.parseOlderThanMs(v orelse "") orelse return sweep_mod.default_days * std.time.ms_per_day;
    return ms;
}

/// Boot: decide, do nothing else. Called where boot reaps orphan trees.
pub fn arm(o: ArmOpts) void {
    if (!shouldArm(o)) return;
    window_ms = windowFromEnv(o.days);
    armed.store(true, .release);
}

pub fn stampPath(arena: Allocator, main_root: []const u8) ?[]const u8 {
    return std.fs.path.join(arena, &.{ main_root, stamp_rel }) catch null;
}

/// True when no sweep of this repo started within the last day. An
/// unreadable or future stamp counts as recent: wait rather than repeat.
pub fn due(io: Io, arena: Allocator, main_root: []const u8, now_ms: i64) bool {
    const p = stampPath(arena, main_root) orelse return false;
    const bytes = Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(64)) catch |err| return err == error.FileNotFound;
    const last = std.fmt.parseInt(i64, std.mem.trim(u8, bytes, " \t\r\n"), 10) catch return true; // garbage: rewrite it
    if (last > now_ms) return false;
    return now_ms - last >= once_ms;
}

/// Take today's slot: false when it was already taken.
pub fn claim(io: Io, arena: Allocator, main_root: []const u8, now_ms: i64) bool {
    if (!due(io, arena, main_root, now_ms)) return false;
    const graff = std.fs.path.join(arena, &.{ main_root, ".graff" }) catch return false;
    const st = Io.Dir.cwd().statFile(io, graff, .{ .follow_symlinks = false }) catch return false;
    if (st.kind != .directory) return false;
    const p = stampPath(arena, main_root) orelse return false;
    const text = std.fmt.allocPrint(arena, "{d}\n", .{now_ms}) catch return false;
    Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = text }) catch return false;
    return true;
}

/// The in-process precheck: the main checkout to sweep, "" when only git
/// can tell (git_dirs defers; the thread asks), or null to skip. No spawn.
pub fn precheck(io: Io, arena: Allocator, here: []const u8, now_ms: i64) ?[]const u8 {
    if (here.len == 0) return null;
    const common = switch (@import("git_dirs.zig").resolve(io, arena, here)) {
        .found => |d| d.common_dir,
        .fallback => return "",
        .not_git => return null,
    };
    return dueRoot(io, arena, common, now_ms);
}

/// The main checkout for `common` when it has graff trees and is due.
fn dueRoot(io: Io, arena: Allocator, common: []const u8, now_ms: i64) ?[]const u8 {
    const main_root = prune.mainWorktreePath(common);
    if (!std.fs.path.isAbsolute(main_root)) return null;
    const trees = std.fs.path.join(arena, &.{ main_root, ".graff", "worktrees" }) catch return null;
    const st = Io.Dir.cwd().statFile(io, trees, .{ .follow_symlinks = false }) catch return null;
    if (st.kind != .directory) return null;
    if (!due(io, arena, main_root, now_ms)) return null;
    return main_root;
}

const Task = struct {
    main_root: []u8,
    home: []u8,
    older_than_ms: i64,

    fn destroy(t: *Task) void {
        alloc.free(t.main_root);
        alloc.free(t.home);
        alloc.destroy(t);
    }

    fn run(t: *Task) void {
        defer t.destroy();
        var threaded = @import("catalog_bounded.zig").privateThreaded();
        defer threaded.deinit();
        const io = threaded.io();
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        // Stay out of the first seconds of the session.
        io.sleep(.fromMilliseconds(2000), .awake) catch {};
        const now = util.unixMs(io);
        const here = sweep_mod.currentPath(io, arena);
        const main_root = if (t.main_root.len > 0) t.main_root else (dueRoot(io, arena, @import("worktree_lease.zig").commonDirAt(alloc, io, arena, here), now) orelse return);
        if (!claim(io, arena, main_root, now)) return;
        const r = sweep_mod.sweep(alloc, io, arena, .{
            .repo = main_root,
            .home = t.home,
            .here = here,
            .older_than_ms = t.older_than_ms,
            .now_ms = now,
        });
        if (r.bytes > 0) setNotice(r);
    }
};

/// After the session is ready for input: precheck, then sweep in the
/// background. At most once per process.
pub fn startIfArmed(io: Io) void {
    if (builtin.single_threaded or !armed.load(.acquire)) return;
    if (started.swap(true, .acq_rel)) return;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const main_root = precheck(io, arena, sweep_mod.currentPath(io, arena), util.unixMs(io)) orelse return;
    const t = alloc.create(Task) catch return;
    t.* = .{ .main_root = alloc.dupe(u8, main_root) catch {
        alloc.destroy(t);
        return;
    }, .home = alloc.dupe(u8, @import("job_registry.zig").home) catch {
        alloc.free(t.main_root);
        alloc.destroy(t);
        return;
    }, .older_than_ms = window_ms };
    const th = std.Thread.spawn(.{}, Task.run, .{t}) catch {
        t.destroy();
        return;
    };
    th.detach();
}

var notice_buf: [192]u8 = undefined;
var notice_len: usize = 0;
var notice_ready: std.atomic.Value(bool) = .init(false);

pub fn noticeText(buf: []u8, r: sweep_mod.Report) []const u8 {
    var b: [32]u8 = undefined;
    const size = walk.fmtBytes(&b, r.bytes);
    return std.fmt.bufPrint(buf, "freed {s} of build output from idle worktrees — graff worktree prune --caches --dry-run shows what", .{size}) catch "";
}

fn setNotice(r: sweep_mod.Report) void {
    if (notice_ready.load(.acquire)) return;
    notice_len = noticeText(&notice_buf, r).len;
    if (notice_len > 0) notice_ready.store(true, .release);
}

/// Emit the queued line once, on the root request's sink.
pub fn drain(sink: @import("engine_sink.zig").EngineSink, io: Io) void {
    if (!notice_ready.swap(false, .acq_rel)) return;
    sink.emit(io, .{ .session_notice = .{ .text = notice_buf[0..notice_len], .tone = .dim } });
}

/// `graff worktree prune --caches [--older-than <days>] [--dry-run]`.
pub fn command(gpa: Allocator, io: Io, arena: Allocator, out: *Io.Writer, args: []const []const u8) !void {
    const window = prune.parseOlderThanArg(args);
    if (window) |w| if (w == null) {
        try out.writeAll("usage: graff worktree prune --caches [--older-than <days>] [--dry-run]   (days: a non-negative number)\n");
        return;
    };
    var dry = false;
    for (args) |a| {
        if (std.mem.eql(u8, std.mem.trimStart(u8, a, "-"), "dry-run")) dry = true;
    }
    const here = sweep_mod.currentPath(io, arena);
    const older: i64 = if (window) |w| w.? else windowFromEnv(share.getenv("GRAFF_CACHE_SWEEP_DAYS"));
    const r = sweep_mod.sweep(gpa, io, arena, .{
        .repo = if (here.len > 0) here else ".",
        .home = @import("job_registry.zig").home,
        .here = here,
        .older_than_ms = older,
        .now_ms = util.unixMs(io),
        .dry_run = dry,
    });
    try render(out, r, older, dry);
}

pub fn render(out: *Io.Writer, r: sweep_mod.Report, older_than_ms: i64, dry: bool) !void {
    if (!r.listed) return out.writeAll("✗ not a git repository (no worktrees to sweep)\n");
    var b: [32]u8 = undefined;
    const days = @as(f64, @floatFromInt(older_than_ms)) / @as(f64, @floatFromInt(std.time.ms_per_day));
    try out.print("✓ build output in graff worktrees idle for {d:.1} day(s){s}\n", .{ days, if (dry) " — dry run, nothing deleted" else "" });
    for (r.trees) |t| {
        if (t.kept) |why| {
            try out.print("  kept {s} — {s}\n", .{ t.path, why });
            continue;
        }
        for (t.removed) |d| try out.print("  {s} {s}/{s} ({s})\n", .{ if (dry) "would remove" else "removed", t.path, d.rel, walk.fmtBytes(&b, d.bytes) });
    }
    switch (r.shared.action) {
        .absent => {},
        .kept => try out.print("  kept shared zig cache — {s}\n", .{r.shared.why}),
        .removed, .would_remove => try out.print("  {s} shared zig cache ({s}) — {s}\n", .{ if (r.shared.action == .removed) "emptied" else "would empty", walk.fmtBytes(&b, r.shared.bytes), r.shared.why }),
    }
    try out.print("  {s} {s} ({d} director{s} in {d} worktree(s))\n", .{
        if (dry) "would reclaim" else "reclaimed",
        walk.fmtBytes(&b, r.bytes),
        r.dirs,
        if (r.dirs == 1) @as([]const u8, "y") else "ies",
        r.swept_trees,
    });
}

/// One line for the workspace gc action (the user asked to free disk).
pub fn gcText(gpa: Allocator, io: Io, arena: Allocator) []const u8 {
    if (builtin.is_test) return "";
    if (share.envOff(share.getenv("GRAFF_CACHE_SWEEP"))) return "";
    const here = sweep_mod.currentPath(io, arena);
    if (here.len == 0) return "";
    const r = sweep_mod.sweep(gpa, io, arena, .{
        .repo = here,
        .home = @import("job_registry.zig").home,
        .here = here,
        .older_than_ms = windowFromEnv(share.getenv("GRAFF_CACHE_SWEEP_DAYS")),
        .now_ms = util.unixMs(io),
    });
    if (!r.listed or r.bytes == 0) return "";
    var b: [32]u8 = undefined;
    return std.fmt.allocPrint(arena, " Freed {s} of build output from idle worktrees.", .{walk.fmtBytes(&b, r.bytes)}) catch "";
}

test "shouldArm: interactive REPL and ACP only, and the opt-out wins" {
    const on = builtin.os.tag != .windows; // never armed on Windows
    try std.testing.expectEqual(on, shouldArm(.{ .oneshot = false, .json = false }));
    try std.testing.expect(!shouldArm(.{ .oneshot = true, .json = false }));
    try std.testing.expect(!shouldArm(.{ .oneshot = false, .json = true }));
    try std.testing.expect(!shouldArm(.{ .oneshot = false, .json = false, .toggle = "off" }));
    try std.testing.expectEqual(on, shouldArm(.{ .oneshot = false, .json = false, .toggle = "on" }));
}

test "windowFromEnv: three days unless a valid number of days is set" {
    const day = std.time.ms_per_day;
    try std.testing.expectEqual(@as(i64, 3 * day), windowFromEnv(null));
    try std.testing.expectEqual(@as(i64, 3 * day), windowFromEnv("soon"));
    try std.testing.expectEqual(@as(i64, 7 * day), windowFromEnv("7"));
    try std.testing.expectEqual(@as(i64, day / 2), windowFromEnv("0.5"));
}

test "noticeText: one line naming the size and the command" {
    var buf: [192]u8 = undefined;
    const t = noticeText(&buf, .{ .listed = true, .bytes = 3 << 30 });
    try std.testing.expect(std.mem.indexOf(u8, t, "3.0 GiB") != null);
    try std.testing.expect(std.mem.indexOf(u8, t, "prune --caches") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, t, '\n') == null);
}
