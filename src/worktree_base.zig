//! Durable landing branch for task workspaces. Never infer it from the caller's current branch.
const std = @import("std");
const runner = @import("process_runner.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub fn text(gpa: Allocator, io: Io, arena: Allocator, argv: []const []const u8) []const u8 {
    const r = runner.runCapped(gpa, io, argv, 8192, 8192, 15_000) catch return "";
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    if (!runner.ranOk(r)) return "";
    return arena.dupe(u8, std.mem.trim(u8, r.stdout, " \t\r\n")) catch "";
}

pub fn branch(gpa: Allocator, io: Io, arena: Allocator, cwd: []const u8) []const u8 {
    return text(gpa, io, arena, &.{ "git", "-C", cwd, "symbolic-ref", "--short", "HEAD" });
}

pub fn record(gpa: Allocator, io: Io, arena: Allocator, cwd: []const u8, owned: []const u8, base: []const u8) void {
    const ref = text(gpa, io, arena, &.{ "git", "-C", cwd, "rev-parse", "--symbolic-full-name", if (base.len > 0) base else "HEAD" });
    const target = if (std.mem.startsWith(u8, ref, "refs/heads/")) ref[11..] else if (std.mem.startsWith(u8, ref, "refs/remotes/")) blk: {
        const rest = ref[13..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return;
        break :blk rest[slash + 1 ..];
    } else branch(gpa, io, arena, cwd);
    if (target.len == 0) return;
    const key = std.fmt.allocPrint(arena, "branch.{s}.graff-base", .{owned}) catch return;
    _ = text(gpa, io, arena, &.{ "git", "-C", cwd, "config", key, target });
}

pub fn read(gpa: Allocator, io: Io, arena: Allocator, cwd: []const u8, owned: []const u8) []const u8 {
    if (readInProcess(io, arena, cwd, owned)) |val| return val;
    const key = std.fmt.allocPrint(arena, "branch.{s}.graff-base", .{owned}) catch return "";
    return text(gpa, io, arena, &.{ "git", "-C", cwd, "config", "--get", key });
}

fn readInProcess(io: Io, arena: Allocator, cwd: []const u8, owned: []const u8) ?[]const u8 {
    const builtin = @import("builtin");
    if (comptime builtin.os.tag != .macos and builtin.os.tag != .linux) return null;
    if (owned.len == 0) return null;
    const git_dirs = @import("git_dirs.zig");
    if (git_dirs.envOverride() or std.c.getenv("GIT_CONFIG_COUNT") != null) return null;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = (if (cwd.len == 0 or std.mem.eql(u8, cwd, "."))
        std.process.currentPath(io, &buf)
    else
        Io.Dir.cwd().realPathFile(io, cwd, &buf)) catch return null;
    const abs_cwd = arena.dupe(u8, buf[0..n]) catch return null;
    const dirs = switch (git_dirs.resolve(io, arena, abs_cwd)) {
        .not_git => return "",
        .fallback => return null,
        .found => |d| d,
    };
    if (!git_dirs.userConfigsCleanForBranchKey(io, arena, owned, "graff-base")) return null;
    return readFromDirs(io, arena, dirs.common_dir, dirs.git_dir, owned);
}

fn readFromDirs(io: Io, arena: Allocator, common_dir: []const u8, git_dir: []const u8, owned: []const u8) ?[]const u8 {
    const config_check = @import("git_config_check.zig");
    const home: ?[]const u8 = if (std.c.getenv("HOME")) |h| (if (std.mem.span(h).len > 0) std.mem.span(h) else null) else null;
    const ctx: config_check.Ctx = .{ .io = io, .arena = arena, .home = home };
    const common_cfg = std.fs.path.join(arena, &.{ common_dir, "config" }) catch return null;
    var result: ?[]const u8 = switch (config_check.readBranchKey(ctx, common_cfg, owned, "graff-base", false, false)) {
        .found => |v| v,
        .missing => null,
        .fallback => return null,
    };
    const wt_cfg = std.fs.path.join(arena, &.{ git_dir, "config.worktree" }) catch return null;
    switch (config_check.readBranchKey(ctx, wt_cfg, owned, "graff-base", true, false)) {
        .found => |v| result = v,
        .missing => {},
        .fallback => return null,
    }
    return result orelse "";
}

test "worktree_base: reads graff-base in-process with last-writer-wins, worktree override, and escapes" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try tmp.dir.createDirPath(io, "common");
    try tmp.dir.createDirPath(io, "wt");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    const common = try std.fs.path.join(a, &.{ root, "common" });
    const wt = try std.fs.path.join(a, &.{ root, "wt" });

    try tmp.dir.writeFile(io, .{ .sub_path = "common/config", .data = "[core]\n\trepositoryformatversion = 0\n" });
    try std.testing.expectEqualStrings("", readFromDirs(io, a, common, wt, "feat/a").?);

    try tmp.dir.writeFile(io, .{ .sub_path = "common/config", .data =
        \\[branch "feat/a"]
        \\    graff-base = main
        \\    graff-base = "release/v1\"x"
        \\[branch "feat/b"]
        \\    graff-base = other
        \\
    });
    try std.testing.expectEqualStrings("release/v1\"x", readFromDirs(io, a, common, wt, "feat/a").?);
    try std.testing.expectEqualStrings("other", readFromDirs(io, a, common, wt, "feat/b").?);
    try std.testing.expectEqualStrings("", readFromDirs(io, a, common, wt, "feat/missing").?);

    try tmp.dir.writeFile(io, .{ .sub_path = "wt/config.worktree", .data = "[branch \"feat/a\"]\n\tgraff-base = develop\n" });
    try std.testing.expectEqualStrings("develop", readFromDirs(io, a, common, wt, "feat/a").?);
}
