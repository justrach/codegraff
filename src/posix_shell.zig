//! The shell that runs the model's commands on POSIX (ADR 0425).
//!
//! `/bin/sh` is dash on Debian and Ubuntu and busybox on Alpine. Models write
//! bash, and dash does not only reject it: `mkdir {a,b}` makes one directory
//! with that name, and `cmd &> log` runs in the background and reports exit 0.
//! Linux and the BSDs use bash when it is installed; without it the tool
//! description says the commands get plain sh. macOS keeps /bin/sh, which is
//! bash there. Hooks, eval commands and workspace scripts are written by the
//! user for /bin/sh and stay on it.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub const sh = "/bin/sh";
const prefers_bash = switch (builtin.os.tag) {
    .linux, .freebsd, .netbsd, .openbsd, .dragonfly => true,
    else => false,
};

var buf: [std.fs.max_path_bytes]u8 = undefined;
/// Absolute path. Written once by `detect`, before the first command or catalog.
pub var path: []const u8 = sh;

pub fn isBash() bool {
    return path.ptr != sh.ptr;
}

/// Pick the shell once at startup, so the tool catalog stays byte-stable.
pub fn detect(io: Io, path_env: ?[]const u8) void {
    path = if (prefers_bash) find(io, &.{ "/bin/bash", "/usr/bin/bash" }, path_env orelse "", &buf) orelse sh else sh;
}

/// The first runnable bash: the usual places, then PATH (NixOS, the BSDs).
/// Absolute entries only, so a relative one cannot pick up a workspace file.
fn find(io: Io, fixed: []const []const u8, path_env: []const u8, out: []u8) ?[]const u8 {
    for (fixed) |cand| if (runnable(io, cand)) return std.fmt.bufPrint(out, "{s}", .{cand}) catch null;
    var dirs = std.mem.tokenizeScalar(u8, path_env, ':');
    while (dirs.next()) |dir| {
        if (dir[0] != '/') continue;
        const cand = std.fmt.bufPrint(out, "{s}/bash", .{std.mem.trimEnd(u8, dir, "/")}) catch continue;
        if (runnable(io, cand)) return cand;
    }
    return null;
}

fn runnable(io: Io, cand: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, cand, .{}) catch return false;
    if (st.kind != .file) return false;
    Io.Dir.cwd().access(io, cand, .{ .execute = true }) catch return false;
    return true;
}

test "find takes a runnable bash from an absolute PATH entry and nothing else" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    for ([_][]const u8{ "plain", "good", "dir/bash" }) |d| try tmp.dir.createDirPath(io, d);
    try tmp.dir.writeFile(io, .{ .sub_path = "plain/bash", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "good/bash", .data = "", .flags = .{ .permissions = .executable_file } });
    var out: [std.fs.max_path_bytes]u8 = undefined;
    const good = try std.fmt.allocPrint(a, "{s}/good/bash", .{root});
    defer a.free(good);
    const env = try std.fmt.allocPrint(a, "good:.:{s}/missing:{s}/dir:{s}/plain:{s}/good/", .{ root, root, root, root });
    defer a.free(env);
    try std.testing.expectEqualStrings(good, find(io, &.{}, env, &out).?);
    try std.testing.expectEqualStrings(good, find(io, &.{ "/nonexistent/bash", good }, "", &out).?);
    try std.testing.expect(find(io, &.{}, "good:.:", &out) == null);
}

test "ADR 0425: every spawn path runs bash syntax when bash is installed" {
    if (!prefers_bash) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    const saved = path;
    defer path = saved;
    detect(io, "/usr/local/bin:/usr/bin:/bin");
    if (!isBash()) return error.SkipZigTest;
    const cmd = "x=(a b c); [[ ${#x[@]} == 3 ]] && echo {1..3} && cat <(echo sub) && ls /nonexistent-dir &> /dev/null; echo \"exit=$?\"";
    const want = "1 2 3\nsub\nexit=2\n";
    const jobs = @import("jobs.zig");
    var prep = @import("windows_shell.zig").prepare(a, io, cmd);
    defer prep.cleanup(a, io);
    const capture = @import("job_capture.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const receipt = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/exit", .{&tmp.sub_path});
    defer a.free(receipt);
    const arg = jobs.shellArgv(cmd);
    for ([_][]const []const u8{ prep.argv(), &arg, &capture.shellArgv(cmd, receipt) }) |argv| {
        const run = try jobs.runCappedWithOptions(a, io, argv, 4096, 4096, 10_000, .{});
        defer a.free(run.stdout);
        defer a.free(run.stderr);
        try std.testing.expectEqualStrings(want, run.stdout);
    }
}
