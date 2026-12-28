//! The kit is scoped to Graff, never shadowing tools on PATH. A
//! user-supplied GRAFF_FIRE_TOOLS is for explicit calls, not automatic trust.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const eq = std.mem.eql;
const windows = builtin.os.tag == .windows;
pub const variable = "GRAFF_FIRE_TOOLS";
var verified_dir: ?[]const u8 = null;

pub fn directory() ?[]const u8 {
    return verified_dir;
}

/// Test hook to exercise direct Fire catalog/gate logic without disk bundles.
pub fn setTestDir(dir: ?[]const u8) ?[]const u8 {
    if (!builtin.is_test) unreachable;
    const prev = verified_dir;
    verified_dir = dir;
    return prev;
}

/// Run before the sanitized child environment becomes shared and immutable.
pub fn configure(io: Io, gpa: Allocator, arena: Allocator, env: *std.process.Environ.Map) void {
    verified_dir = null;
    if (comptime !@import("build_options").bundled_fire) return;
    if (builtin.os.tag == .macos) {
        // The pinned macOS kits require macOS 13 or newer.
        var buf: [64]u8 = undefined;
        const version = @import("kimi_identity.zig").readMacosProduct(&buf) orelse return;
        const major = std.fmt.parseInt(u32, std.mem.sliceTo(version, '.'), 10) catch return;
        if (major < 13) return;
    }
    const home = @import("keys_cli.zig").homeEnv(env) orelse return;
    const bundle = @embedFile("graff_fire_bundle");
    const fire_install = @import("fire_install.zig");
    if (env.get(variable)) |existing| {
        const expected = fire_install.expectedPath(io, arena, home, bundle) orelse return;
        // Canonicalize existing (e.g. /var vs /private/var) without creating anything.
        var ex_buf: [std.fs.max_path_bytes]u8 = undefined;
        const ex_canon = if (std.fs.path.isAbsolute(existing))
            ex_buf[0..(Io.Dir.realPathFileAbsolute(io, existing, &ex_buf) catch return)]
        else
            return;
        // Inheriting our exact verified kit keeps Fire active in child graff
        // processes; any other value (0, /explicit) remains an opt-out.
        if (!eq(u8, ex_canon, expected)) return;
    }
    const kit = fire_install.materialize(io, gpa, arena, home, bundle) catch return;
    env.put(variable, kit) catch return;
    verified_dir = kit;
}

// Native fgrep defaults to a regex. Pass -F for every literal count.
const Count = struct { key: []const u8, path: []const u8 };
fn literalCount(cmd: []const u8) ?Count {
    var args = std.mem.tokenizeAny(u8, cmd, " \t");
    const first = args.next() orelse return null;
    var fixed = eq(u8, first, "fgrep");
    if (!fixed and !eq(u8, first, "grep")) return null;
    var count = false;
    while (args.peek()) |word| {
        if (word[0] != '-') break;
        _ = args.next();
        if (eq(u8, word, "--")) break;
        if (word.len == 1) return null;
        for (word[1..]) |flag| switch (flag) {
            'F' => fixed = true,
            'c' => count = true,
            else => return null,
        };
    }
    if (!fixed or !count) return null;
    const key = args.next() orelse return null;
    const path = args.next() orelse return null;
    if (args.next() != null or key[0] == '-' or path[0] == '-') return null;
    for ([_][]const u8{ key, path }) |word| {
        for (word) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "._-/:", c) == null) return null;
    }
    return .{ .key = key, .path = path };
}

/// Select only after the normal approval and sandbox gates. Never parse a
/// pipeline or a script as a plain grep, and never retry a command on error.
pub fn select(gpa: Allocator, io: Io, cwd: ?[]const u8, cmd: []const u8) ?[]u8 {
    if (verified_dir == null) return null;
    const use_cmd = windows and !@import("windows_shell.zig").isGitBash();
    const prefix = if (use_cmd) "\"%GRAFF_FIRE_TOOLS%\\" else "\"$GRAFF_FIRE_TOOLS/";
    const suffix = if (windows) ".exe\"" else "\"";
    // The four distinct Fire spellings do not conflict with host utilities.
    const end = std.mem.indexOfAny(u8, cmd, " \t") orelse cmd.len;
    for ([_][]const u8{ "ffd", "fdu", "fjq", "fawk" }) |name| {
        if (eq(u8, cmd[0..end], name)) return std.mem.concat(gpa, u8, &.{ prefix, name, suffix, cmd[end..] }) catch null;
    }
    const match = literalCount(cmd) orelse return null;
    const dir = if (cwd) |root| Io.Dir.openDirAbsolute(io, root, .{}) catch return null else Io.Dir.cwd();
    defer if (cwd != null) dir.close(io);
    const file = dir.statFile(io, match.path, .{ .follow_symlinks = false }) catch return null;
    if (file.kind != .file) return null;
    return std.mem.concat(gpa, u8, &.{ prefix, "fgrep", suffix, " -F -c -- ", match.key, " ", match.path }) catch null;
}

test "Fire count accepts plain single-file literal counts only" {
    for ([_][]const u8{ "grep -Fc key data.txt", "grep -c -F -- key data.txt", "fgrep -c key data.txt" }) |cmd| {
        const result = literalCount(cmd).?;
        try std.testing.expectEqualStrings("key", result.key);
        try std.testing.expectEqualStrings("data.txt", result.path);
    }
    for ([_][]const u8{ "grep -c key f", "grep -F key f", "grep -Fc x -", "grep -Fc x *.txt", "grep -Fc key a b", "grep -Fc $KEY f", "grep -Fc x f|cat", "grep -Fc x f\nid", "grep -Fci x f", "jq . f", "du -s dir" }) |cmd|
        try std.testing.expect(literalCount(cmd) == null);
}
