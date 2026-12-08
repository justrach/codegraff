//! Read-only `read_file` exception for image files in the system temp
//! directories. An agent that renders a page or chart with the shell usually
//! writes the screenshot to a temp directory, and the shell cannot hand pixels
//! back to the model: only `read_file` stages an image for the next turn. With
//! file tools confined to the cwd, a worker could take the screenshot and then
//! never look at it. This opens exactly that path: an absolute path with no
//! `..`, an image extension, and a canonical target that is still inside a
//! temp root (so a symlink planted there cannot reach the rest of the disk).
//! Writes and non-image reads outside the cwd stay refused.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const isImagePath = @import("input_util.zig").isImagePath;

/// Temp roots on POSIX systems, in both their symlinked and canonical macOS
/// spellings. `/var/folders` also holds per-user caches, so a path there must
/// pass through the `T` (temporary items) directory.
const plain_roots = [_][]const u8{ "/tmp", "/private/tmp", "/var/tmp", "/private/var/tmp" };
const per_user_roots = [_][]const u8{ "/var/folders", "/private/var/folders" };

fn under(path: []const u8, root: []const u8) bool {
    if (!std.mem.startsWith(u8, path, root)) return false;
    return path.len > root.len and path[root.len] == '/';
}

fn hasComponent(path: []const u8, want: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |comp| {
        if (std.mem.eql(u8, comp, want)) return true;
    }
    return false;
}

/// True when `path` (absolute, already canonical or not) names an image file
/// inside a temp root and has no `..` component.
pub fn inTempRoot(path: []const u8) bool {
    if (path.len == 0 or path[0] != '/') return false;
    if (hasComponent(path, "..")) return false;
    if (!isImagePath(path)) return false;
    for (plain_roots) |root| {
        if (under(path, root)) return true;
    }
    for (per_user_roots) |root| {
        if (under(path, root) and hasComponent(path[root.len..], "T")) return true;
    }
    return false;
}

/// True when `raw_path` is an image in a temp root and its canonical target is
/// one too. A missing file is not allowed, so the caller's usual refusal runs.
pub fn isAllowedRead(io: Io, raw_path: []const u8) bool {
    if (builtin.os.tag == .windows) return false;
    if (!inTempRoot(raw_path)) return false;
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = Io.Dir.cwd().realPathFile(io, raw_path, &real_buf) catch return false;
    return inTempRoot(real_buf[0..n]);
}

test "temp images are readable; other temp files and other places are not" {
    try std.testing.expect(inTempRoot("/tmp/shot.png"));
    try std.testing.expect(inTempRoot("/private/tmp/run-1/page-390.JPG"));
    try std.testing.expect(inTempRoot("/var/folders/ab/xyz/T/tmp.123/shot.webp"));
    try std.testing.expect(inTempRoot("/private/var/folders/ab/xyz/T/shot.gif"));

    try std.testing.expect(!inTempRoot("/tmp/notes.txt"));
    try std.testing.expect(!inTempRoot("/tmp/secret"));
    try std.testing.expect(!inTempRoot("/tmp/../etc/shot.png"));
    try std.testing.expect(!inTempRoot("/tmpfoo/shot.png"));
    try std.testing.expect(!inTempRoot("/tmp"));
    try std.testing.expect(!inTempRoot("/var/folders/ab/xyz/C/cache/shot.png"));
    try std.testing.expect(!inTempRoot("/Users/u/Pictures/shot.png"));
    try std.testing.expect(!inTempRoot("tmp/shot.png"));
    try std.testing.expect(!inTempRoot(""));
}

test "a temp symlink that leaves the temp roots is refused" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.png", .data = "not really a png" });
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const outside_dir = real_buf[0..try tmp.dir.realPath(io, &real_buf)];
    // Only meaningful when the test's own scratch directory is not a temp root.
    if (std.mem.startsWith(u8, outside_dir, "/tmp/") or std.mem.startsWith(u8, outside_dir, "/private/tmp/") or
        std.mem.indexOf(u8, outside_dir, "/var/folders/") != null) return error.SkipZigTest;

    var target_buf: [std.fs.max_path_bytes]u8 = undefined;
    const target = try std.fmt.bufPrint(&target_buf, "{s}/outside.png", .{outside_dir});
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    var link_buf: [128]u8 = undefined;
    const link = try std.fmt.bufPrint(&link_buf, "/tmp/graff-temp-image-read-{x}.png", .{std.mem.readInt(u64, &nonce, .little)});
    Io.Dir.cwd().symLink(io, target, link, .{}) catch return error.SkipZigTest;
    defer Io.Dir.cwd().deleteFile(io, link) catch {};

    try std.testing.expect(inTempRoot(link));
    try std.testing.expect(!isAllowedRead(io, link));
    try std.testing.expect(!isAllowedRead(io, "/tmp/graff-temp-image-read-missing.png"));
}
