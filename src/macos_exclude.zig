//! Spotlight and Time Machine exclusions for graff state directories (#2059).
//!
//! `.metadata_never_index` keeps Spotlight (`mds_stores`) out of a directory
//! tree. On macOS the Time Machine APFS-local-snapshot xattr
//! `com.apple.metadata:com_apple_backup_excludeItem` is set as well. Both are
//! best-effort and never fail the caller: a missing directory or a filesystem
//! that rejects xattrs is not a harness error. Linux and Windows skip the
//! xattr; the marker file is still dropped on POSIX so desktop search that
//! honours it stays out.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub const marker = ".metadata_never_index";
pub const tm_xattr = "com.apple.metadata:com_apple_backup_excludeItem";
pub const tm_xattr_value = "com.apple.backupd";

const posix = builtin.os.tag != .windows and builtin.os.tag != .wasi;
const darwin = builtin.os.tag == .macos;

const DarwinXattr = if (darwin) struct {
    extern "c" fn setxattr(
        path: [*:0]const u8,
        name: [*:0]const u8,
        value: *const anyopaque,
        size: usize,
        position: u32,
        options: c_int,
    ) c_int;
} else struct {};

/// Exclude an existing directory named by path (relative to cwd or absolute).
pub fn path(io: Io, dir_path: []const u8) void {
    if (comptime !posix) return;
    if (dir_path.len == 0) return;
    var d = Io.Dir.cwd().openDir(io, dir_path, .{ .follow_symlinks = false }) catch return;
    defer d.close(io);
    dir(io, d);
}

/// Exclude an already-open directory handle.
pub fn dir(io: Io, d: Io.Dir) void {
    if (comptime !posix) return;
    if (d.access(io, marker, .{})) |_| {} else |_| {
        d.writeFile(io, .{ .sub_path = marker, .data = "", .flags = .{ .exclusive = true } }) catch {};
    }
    if (comptime darwin) {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = d.realPathFile(io, ".", &buf) catch return;
        setTmXattr(buf[0..n]);
    }
}

fn setTmXattr(dir_path: []const u8) void {
    if (comptime darwin) {
        const z = std.posix.toPosixPath(dir_path) catch return;
        _ = DarwinXattr.setxattr(&z, tm_xattr, tm_xattr_value, tm_xattr_value.len, 0, 0);
    }
}

test "#2059: exclude drops .metadata_never_index and does not rewrite it" {
    if (comptime !posix) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    dir(io, tmp.dir);
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("", try tmp.dir.readFile(io, marker, &buf));
    const first = try tmp.dir.statFile(io, marker, .{});
    try io.sleep(.fromMilliseconds(20), .awake);
    dir(io, tmp.dir);
    const second = try tmp.dir.statFile(io, marker, .{});
    try std.testing.expectEqual(first.mtime.nanoseconds, second.mtime.nanoseconds);
}

test "#2059: path is a no-op when the directory is missing" {
    if (comptime !posix) return error.SkipZigTest;
    path(std.testing.io, "/tmp/graff-exclude-missing-dir-does-not-exist");
}

test "#2059: path excludes a named directory" {
    if (comptime !posix) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    path(io, root);
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("", try tmp.dir.readFile(io, marker, &buf));
}
