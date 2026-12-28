//! Verified per-user installation of the Fire tool release payload. The build
//! assembles GF02 from a pinned archive; no archive paths enter the filesystem.
const std = @import("std");
const builtin = @import("builtin");
const dirs = @import("tui_install.zig");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const windows = builtin.os.tag == .windows;
const ext = if (windows) ".exe" else "";
const names = [_][]const u8{ "fgrep" ++ ext, "ffd" ++ ext, "fdu" ++ ext, "fjq" ++ ext, "fawk" ++ ext, "LICENSE", "VERSION", "SHA256SUMS" };
const limit = 8 * 1024 * 1024;
const Entry = struct { data: []const u8, hash: [32]u8 };
const Kit = [names.len]Entry;

fn digest(data: []const u8) [32]u8 {
    var result: [32]u8 = undefined;
    Sha256.hash(data, &result, .{});
    return result;
}

fn parse(bundle: []const u8) !Kit {
    if (!std.mem.startsWith(u8, bundle, "GF02")) return error.BadFireBundle;
    var rest = bundle[4..];
    var kit: Kit = undefined;
    for (&kit) |*entry| {
        if (rest.len < 36) return error.BadFireBundle;
        const size = std.mem.readInt(u32, rest[0..4], .little);
        if (size > limit or size > rest.len - 36) return error.BadFireBundle;
        entry.* = .{ .data = rest[36..][0..size], .hash = rest[4..36].* };
        rest = rest[36 + size ..];
    }
    if (rest.len != 0) return error.BadFireBundle;
    return kit;
}

fn write(io: Io, gpa: Allocator, dir: Dir, entry: Entry, name: []const u8, executable: bool) !void {
    var input = Io.Reader.fixed(entry.data);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var decoder = std.compress.flate.Decompress.init(&input, .gzip, &window);
    const bytes = try decoder.reader.allocRemaining(gpa, .limited(limit));
    defer gpa.free(bytes);
    if (!std.mem.eql(u8, &digest(bytes), &entry.hash)) return error.BadFireBundle;
    const file = try dir.createFile(io, name, .{ .exclusive = true, .permissions = if (windows) .default_file else .fromMode(0o600) });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
    if (!windows and executable) try file.setPermissions(io, .fromMode(0o700));
}

fn stage(io: Io, gpa: Allocator, root: Dir, key: []const u8, kit: *const Kit) !void {
    var nonce: [16]u8 = undefined;
    io.random(&nonce);
    const tmp: [39]u8 = ".stage-".* ++ std.fmt.bytesToHex(nonce, .lower);
    try root.createDir(io, &tmp, if (windows) .default_dir else .fromMode(0o700));
    defer root.deleteTree(io, &tmp) catch {};
    {
        const tmp_dir = try dirs.openPrivate(io, root, &tmp, 0o077);
        defer tmp_dir.close(io);
        for (kit, names, 0..) |entry, name, i| {
            try write(io, gpa, tmp_dir, entry, name, i < 5);
        }
    }
    root.renamePreserve(&tmp, root, key, io) catch |err| switch (err) {
        error.PathAlreadyExists => {}, // a concurrent first run won; verify it too
        else => return err,
    };
}

fn verify(io: Io, dir: Dir, name: []const u8, hash: [32]u8, executable: bool) !void {
    const listed = try dir.statFile(io, name, .{ .follow_symlinks = false });
    if (listed.kind != .file or listed.nlink != 1 or listed.size == 0 or listed.size > limit) return error.BadFireCache;
    if (!windows and listed.permissions.toMode() & 0o7777 != @as(u16, if (executable) 0o700 else 0o600)) return error.BadFireCache;
    const file = try dir.openFile(io, name, .{ .follow_symlinks = false, .allow_directory = false });
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.inode != listed.inode or stat.size != listed.size or stat.kind != .file) return error.BadFireCache;
    var buf: [16384]u8 = undefined;
    var offset: usize = 0;
    var h = Sha256.init(.{});
    while (offset < stat.size) {
        const chunk = buf[0..@min(buf.len, stat.size - offset)];
        if (try file.readPositionalAll(io, chunk, offset) != chunk.len) return error.BadFireCache;
        h.update(chunk);
        offset += chunk.len;
    }
    if (!std.mem.eql(u8, &h.finalResult(), &hash)) return error.BadFireCache;
}

/// Compute the expected verified cache path for `bundle` under `home` without
/// creating or modifying any directory on disk.
pub fn expectedPath(io: Io, arena: Allocator, home: []const u8, bundle: []const u8) ?[]const u8 {
    if (!std.fs.path.isAbsolute(home)) return null;
    if (!std.mem.startsWith(u8, bundle, "GF02")) return null;
    const key = std.fmt.bytesToHex(digest(bundle), .lower);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = buf[0..(Dir.realPathFileAbsolute(io, home, &buf) catch return null)];
    return std.fs.path.join(arena, &.{ base, ".harness", "fire-tools", &key }) catch null;
}

pub fn materialize(io: Io, gpa: Allocator, arena: Allocator, home: []const u8, bundle: []const u8) ![]const u8 {
    if (!std.fs.path.isAbsolute(home)) return error.AbsoluteHomeRequired;
    const kit = try parse(bundle);
    const key = std.fmt.bytesToHex(digest(bundle), .lower);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = buf[0..try Dir.realPathFileAbsolute(io, home, &buf)];
    const home_dir = try Dir.openDirAbsolute(io, base, .{ .follow_symlinks = false });
    defer home_dir.close(io);
    try dirs.checkDirectory(home_dir, 0o022);
    const state = try dirs.openOrCreate(io, home_dir, ".harness", 0o022);
    defer state.close(io);
    const root = try dirs.openOrCreate(io, state, "fire-tools", 0o077);
    defer root.close(io);
    const cached = dirs.openPrivate(io, root, &key, 0o077) catch |err| switch (err) {
        error.FileNotFound => blk: {
            try stage(io, gpa, root, &key, &kit);
            break :blk try dirs.openPrivate(io, root, &key, 0o077);
        },
        else => return err,
    };
    defer cached.close(io);
    for (kit, names, 0..) |entry, name, i| {
        try verify(io, cached, name, entry.hash, i < 5);
    }
    return std.fs.path.join(arena, &.{ base, ".harness", "fire-tools", &key });
}
