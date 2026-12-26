//! Plan-mode scratch directories and other graff `/tmp` trees (#2059).
//!
//! macOS plan mode writes `/private/tmp/graff-plan-<pid>`. That directory was
//! never removed on exit, and a crashed graff left it behind. web_qa stages
//! screenshots and Chrome profiles as `graff-webqa-*` in `/tmp`. This module
//! creates the plan scratch (and excludes it from Spotlight/Time Machine),
//! deletes this process's plan dir on a normal exit, and reaps dead-PID
//! `graff-plan-*` / `graff-webqa-*` directories on startup.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const proc_identity = @import("proc_identity.zig");
const macos_exclude = @import("macos_exclude.zig");

pub const plan_prefix = "graff-plan-";
pub const webqa_profile_prefix = "graff-webqa-profile-";
pub const webqa_prefix = "graff-webqa-";

const posix = builtin.os.tag != .windows and builtin.os.tag != .wasi;

/// Pid encoded in a graff temp directory name, or null if this is not one.
pub fn parsePid(name: []const u8) ?i32 {
    const rest = if (std.mem.startsWith(u8, name, webqa_profile_prefix))
        name[webqa_profile_prefix.len..]
    else if (std.mem.startsWith(u8, name, plan_prefix))
        name[plan_prefix.len..]
    else if (std.mem.startsWith(u8, name, webqa_prefix))
        name[webqa_prefix.len..]
    else
        return null;
    const end = std.mem.indexOfScalar(u8, rest, '-') orelse rest.len;
    if (end == 0) return null;
    return std.fmt.parseInt(i32, rest[0..end], 10) catch null;
}

/// This process's plan-mode scratch path. macOS uses `/private/tmp` (Seatbelt
/// profile); elsewhere `/tmp`.
pub fn planPath(buf: []u8, pid: i32) ?[]const u8 {
    if (comptime !posix) return null;
    const base = if (builtin.os.tag == .macos) "/private/tmp" else "/tmp";
    return std.fmt.bufPrint(buf, "{s}/{s}{d}", .{ base, plan_prefix, pid }) catch null;
}

/// Create this process's plan scratch, exclude it, and return the path in `buf`.
pub fn ensure(io: Io, buf: []u8) ?[]const u8 {
    if (comptime !posix) return null;
    const pid: i32 = @intCast(std.posix.system.getpid());
    const p = planPath(buf, pid) orelse return null;
    Io.Dir.cwd().createDirPath(io, p) catch return null;
    macos_exclude.path(io, p);
    return p;
}

/// Remove this process's plan scratch. Best-effort; next boot reaps leftovers.
pub fn cleanupThis(io: Io) void {
    if (comptime !posix) return;
    var buf: [96]u8 = undefined;
    const pid: i32 = @intCast(std.posix.system.getpid());
    const p = planPath(&buf, pid) orelse return;
    Io.Dir.cwd().deleteTree(io, p) catch {};
}

fn tmpBases() []const []const u8 {
    return switch (builtin.os.tag) {
        .macos => &.{ "/private/tmp", "/tmp" },
        .linux => &.{ "/tmp", "/var/tmp" },
        else => &.{},
    };
}

/// Drop dead-PID `graff-plan-*` / `graff-webqa-*` directories under the usual
/// temp roots.
pub fn reapStale(io: Io) usize {
    if (comptime !posix) return 0;
    var n: usize = 0;
    for (tmpBases()) |base| n += reapStaleIn(io, base);
    return n;
}

/// Same as `reapStale`, given an explicit directory (tests).
pub fn reapStaleIn(io: Io, base: []const u8) usize {
    if (comptime !posix) return 0;
    var d = Io.Dir.cwd().openDir(io, base, .{ .iterate = true }) catch return 0;
    defer d.close(io);
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var names: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .directory) continue;
        const pid = parsePid(e.name) orelse continue;
        if (proc_identity.probe(io, pid) != .gone) continue;
        names.append(a, a.dupe(u8, e.name) catch continue) catch continue;
    }
    var n: usize = 0;
    for (names.items) |name| {
        d.deleteTree(io, name) catch continue;
        n += 1;
    }
    return n;
}

test "#2059: parsePid reads plan and web_qa temp directory names" {
    try std.testing.expectEqual(@as(?i32, 42), parsePid("graff-plan-42"));
    try std.testing.expectEqual(@as(?i32, 7), parsePid("graff-webqa-profile-7-ab"));
    try std.testing.expectEqual(@as(?i32, 9), parsePid("graff-webqa-9-cd"));
    try std.testing.expectEqual(@as(?i32, null), parsePid("graff-plan-"));
    try std.testing.expectEqual(@as(?i32, null), parsePid("other-1"));
    try std.testing.expectEqual(@as(?i32, null), parsePid("graff-plan-sa"));
}

test "#2059: reapStaleIn removes dead-pid plan dirs and keeps live ones" {
    if (comptime !posix) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "graff-plan-0", .default_dir);
    try tmp.dir.createDir(io, "graff-webqa-profile-0-ab", .default_dir);
    const live = try std.fmt.allocPrint(std.testing.allocator, "graff-plan-{d}", .{proc_identity.selfPid()});
    defer std.testing.allocator.free(live);
    try tmp.dir.createDir(io, live, .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "graff-plan-0-file", .data = "x" });

    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    try std.testing.expect(reapStaleIn(io, root) >= 2);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "graff-plan-0", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "graff-webqa-profile-0-ab", .{}));
    try std.testing.expect((tmp.dir.statFile(io, live, .{}) catch null) != null);
}
