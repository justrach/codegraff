//! Materialize the immutable embedded NanoUI archive. Only the CLI's dedicated
//! cache is writable; no existing desktop/client installation is consulted.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;

const state_dir = ".harness";
const cache_dir = "nanoui-tui";
const client_name = "graff-tui";
const dir_mode = 0o700;
const doc_mode = 0o600;
const tar_block = 512;
const max_bundle_bytes = 8 * 1024 * 1024;
const max_tar_bytes = 16 * 1024 * 1024;
const max_entries = 256;
const max_components = 12;
const supported = builtin.os.tag == .macos or builtin.os.tag == .linux;

/// Returns the absolute executable path, owned by the caller. The archive hash
/// keys the whole unpacked tree, including guides and license notices.
/// A bad cache is reported, never used or replaced in place.
pub fn materialize(io: Io, a: Allocator, home: []const u8, archive: []const u8) ![]u8 {
    if (!supported) return error.UnsupportedTuiBundlePlatform;
    if (!std.fs.path.isAbsolute(home)) return error.AbsoluteHomeRequired;
    const tar = try decompress(a, archive);
    defer a.free(tar);
    const key = cacheKey(archive);

    // HOME itself can be a trusted alias. Below it, always walk one component
    // at a time relative to directory handles, without following links.
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home_len = try Dir.realPathFileAbsolute(io, home, &home_buf);
    const canonical_home = home_buf[0..home_len];
    const home_dir = try Dir.openDirAbsolute(io, canonical_home, .{ .follow_symlinks = false });
    defer home_dir.close(io);
    try checkDirectory(home_dir, 0o022);
    const state = try openOrCreate(io, home_dir, state_dir, 0o022);
    defer state.close(io);
    const root = try openOrCreate(io, state, cache_dir, 0o077);
    defer root.close(io);

    const expected = if (openPrivate(io, root, &key, 0o077)) |cached| blk: {
        cached.close(io);
        break :blk try unpack(io, null, tar);
    } else |err| switch (err) {
        error.FileNotFound => try install(io, root, &key, tar),
        else => return err,
    };
    const final = try openPrivate(io, root, &key, 0o077);
    defer final.close(io);
    try verifyExecutable(io, final, expected);
    return std.fs.path.join(a, &.{ canonical_home, state_dir, cache_dir, &key, client_name });
}

fn cacheKey(archive: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(archive, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn decompress(a: Allocator, archive: []const u8) ![]u8 {
    if (archive.len > max_bundle_bytes) return error.TuiBundleTooLarge;
    var input: Io.Reader = .fixed(archive);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var decoder = std.compress.flate.Decompress.init(&input, .gzip, &window);
    const tar = try decoder.reader.allocRemaining(a, .limited(max_tar_bytes));
    errdefer a.free(tar);
    // Zig exposes the gzip footer but leaves integrity checking to the caller.
    const footer = decoder.container_metadata.gzip;
    if (input.bufferedLen() != 0 or footer.count != tar.len or footer.crc != std.hash.Crc32.hash(tar))
        return error.CorruptTuiBundle;
    return tar;
}

pub fn checkDirectory(dir: Dir, forbidden_mode: u16) !void {
    // The Fire kit also uses this walk on Windows, where new directories
    // inherit the user profile ACL rather than POSIX mode bits.
    if (builtin.os.tag == .windows) return;
    // Directory handles are the authority for writes. A group-/world-writable
    // ancestor within HOME could let a different user replace a verified path.
    const owner = std.c.geteuid();
    const mode = switch (builtin.os.tag) {
        .linux => blk: {
            const linux = std.os.linux;
            var stat: linux.Statx = undefined;
            if (linux.errno(linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, .{ .MODE = true, .UID = true }, &stat)) != .SUCCESS)
                return error.TuiCacheStatFailed;
            if (!stat.mask.MODE or !stat.mask.UID or stat.uid != owner) return error.InsecureTuiCache;
            break :blk stat.mode;
        },
        .macos => blk: {
            var stat: std.c.Stat = undefined;
            if (std.c.fstat(dir.handle, &stat) != 0) return error.TuiCacheStatFailed;
            if (stat.uid != owner) return error.InsecureTuiCache;
            break :blk stat.mode;
        },
        else => unreachable,
    };
    if (mode & (forbidden_mode | 0o7000) != 0 or mode & dir_mode != dir_mode) return error.InsecureTuiCache;
}

pub fn openPrivate(io: Io, parent: Dir, name: []const u8, forbidden_mode: u16) !Dir {
    const dir = try parent.openDir(io, name, .{ .follow_symlinks = false });
    errdefer dir.close(io);
    try checkDirectory(dir, forbidden_mode);
    return dir;
}

pub fn openOrCreate(io: Io, parent: Dir, name: []const u8, forbidden_mode: u16) !Dir {
    return openPrivate(io, parent, name, forbidden_mode) catch |err| switch (err) {
        error.FileNotFound => blk: {
            parent.createDir(io, name, if (builtin.os.tag == .windows) .default_dir else .fromMode(dir_mode)) catch |create_err| switch (create_err) {
                error.PathAlreadyExists => {},
                else => return create_err,
            };
            break :blk try openPrivate(io, parent, name, forbidden_mode);
        },
        else => return err,
    };
}

fn install(io: Io, root: Dir, key: []const u8, tar: []const u8) ![]const u8 {
    var nonce: [16]u8 = undefined;
    io.random(&nonce);
    var name_buf: [".stage-".len + 32]u8 = undefined;
    const stage_name = try std.fmt.bufPrint(&name_buf, ".stage-{s}", .{std.fmt.bytesToHex(nonce, .lower)});
    try root.createDir(io, stage_name, .fromMode(dir_mode));
    defer root.deleteTree(io, stage_name) catch {};
    const stage = try openPrivate(io, root, stage_name, 0o077);
    defer stage.close(io);
    const expected = try unpack(io, stage, tar);
    root.renamePreserve(stage_name, root, key, io) catch |err| switch (err) {
        // A parallel launch finished first. The caller verifies the winner.
        error.PathAlreadyExists => {},
        else => return err,
    };
    return expected;
}

/// Accept the release archive's simple tar dialect: ordinary files and
/// directories in one package wrapper; no links, special files or extensions.
/// The library parses and checks each header. Restrict the type and size field
/// before handing it over (GNU binary sizes can overflow its pad calculation).
fn unpack(io: Io, dest: ?Dir, tar: []const u8) ![]const u8 {
    if (tar.len % tar_block != 0) return error.CorruptTuiBundle;
    var wrapper: [255]u8 = undefined;
    var wrapper_len: usize = 0;
    var exe: ?[]const u8 = null;
    var rest = tar;
    for (0..max_entries + 1) |entry| {
        if (rest.len < 2 * tar_block) return error.CorruptTuiBundle;
        const header = rest[0..tar_block];
        if (allZero(header)) {
            if (!allZero(rest)) return error.CorruptTuiBundle;
            return exe orelse error.MissingBundledTui;
        }
        if (entry == max_entries) return error.TuiBundleTooLarge;
        switch (header[156]) {
            0, '0', '5' => {},
            else => return error.UnsupportedTuiArchiveEntry,
        }
        if (header[124] & 0x80 != 0) return error.UnsupportedTuiArchiveEntry;
        var name_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        var link_buf: [100]u8 = undefined;
        var reader: Io.Reader = .fixed(header);
        var parser: std.tar.Iterator = .init(&reader, .{ .file_name_buffer = &name_buf, .link_name_buffer = &link_buf });
        const member = (try parser.next()) orelse return error.CorruptTuiBundle;
        const is_dir = member.kind == .directory;
        if (member.size > rest.len - tar_block or (is_dir and member.size != 0) or member.link_name.len != 0)
            return error.CorruptTuiBundle;
        const size: usize = @intCast(member.size);
        const data = rest[tar_block..][0..size];
        rest = rest[tar_block + std.mem.alignForward(usize, size, tar_block) ..];
        const name = if (is_dir and std.mem.endsWith(u8, member.name, "/")) member.name[0 .. member.name.len - 1] else member.name;
        try checkPath(name);
        const sep = std.mem.indexOfScalar(u8, name, '/') orelse name.len;
        const top = name[0..sep];
        if (wrapper_len == 0) {
            wrapper_len = top.len;
            @memcpy(wrapper[0..wrapper_len], top);
        } else if (!std.mem.eql(u8, wrapper[0..wrapper_len], top)) return error.UnsafeTuiArchivePath;
        if (sep == name.len) {
            if (!is_dir) return error.UnsafeTuiArchivePath;
            continue;
        }
        const relative = name[sep + 1 ..];
        const is_client = std.mem.eql(u8, relative, client_name);
        if (is_client) {
            if (is_dir or exe != null or data.len == 0) return error.CorruptTuiBundle;
            exe = data;
        }
        if (dest) |dir| try writeEntry(io, dir, relative, is_dir, is_client, data);
    }
    unreachable;
}

fn allZero(bytes: []const u8) bool {
    for (bytes) |byte| if (byte != 0) return false;
    return true;
}

fn checkPath(name: []const u8) !void {
    var parts = std.mem.splitScalar(u8, name, '/');
    var count: usize = 0;
    while (parts.next()) |part| {
        count += 1;
        if (count > max_components or part.len == 0 or part.len > 255 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, ".."))
            return error.UnsafeTuiArchivePath;
        for (part) |c| {
            if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "._-", c) == null)
                return error.UnsafeTuiArchivePath;
        }
    }
}

fn writeEntry(io: Io, root: Dir, path: []const u8, is_dir: bool, is_client: bool, bytes: []const u8) !void {
    var current = root;
    defer if (current.handle != root.handle) current.close(io);
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (is_dir or parts.peek() != null) {
            const child = try openOrCreate(io, current, part, 0o077);
            if (current.handle != root.handle) current.close(io);
            current = child;
        } else {
            const file = try current.createFile(io, part, .{ .exclusive = true, .permissions = .fromMode(doc_mode) });
            defer file.close(io);
            try file.writeStreamingAll(io, bytes);
            try file.setPermissions(io, .fromMode(if (is_client) dir_mode else doc_mode));
        }
    }
}

fn verifyExecutable(io: Io, dir: Dir, expected: []const u8) !void {
    // Inspect before opening so special files such as FIFOs cannot hang the
    // launch. None of the parent directories are writable by other users.
    const listed = try dir.statFile(io, client_name, .{ .follow_symlinks = false });
    try checkExecutableStat(listed, expected.len);
    const file = try dir.openFile(io, client_name, .{ .follow_symlinks = false, .allow_directory = false });
    defer file.close(io);
    const before = try file.stat(io);
    try checkExecutableStat(before, expected.len);
    if (before.inode != listed.inode) return error.CorruptTuiCache;
    var start: usize = 0;
    var buf: [16 * 1024]u8 = undefined;
    while (start < expected.len) {
        const slice = buf[0..@min(buf.len, expected.len - start)];
        if (try file.readPositionalAll(io, slice, start) != slice.len or !std.mem.eql(u8, expected[start..][0..slice.len], slice))
            return error.CorruptTuiCache;
        start += slice.len;
    }
    const after = try file.stat(io);
    try checkExecutableStat(after, expected.len);
    if (after.ctime.nanoseconds != before.ctime.nanoseconds or after.mtime.nanoseconds != before.mtime.nanoseconds)
        return error.CorruptTuiCache;
}

fn checkExecutableStat(stat: Io.File.Stat, size: usize) !void {
    if (stat.kind != .file or stat.nlink != 1 or stat.size != size or stat.permissions.toMode() & 0o7777 != dir_mode)
        return error.CorruptTuiCache;
}

const testing = std.testing;
const test_cache = state_dir ++ "/" ++ cache_dir;
const test_output = "fake executable bytes\n";

fn testBundle(addition: union(enum) { none, file: []const u8, link: []const u8 }) ![]u8 {
    var buf: [8192]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    var tar: std.tar.Writer = .{ .underlying_writer = &writer };
    try tar.writeDir("companion/", .{});
    try tar.writeFileBytes("companion/graff-tui", test_output, .{});
    try tar.writeFileBytes("companion/third_party/licenses/NOTICE.txt", "test notice\n", .{ .mode = 0o777 });
    switch (addition) {
        .none => {},
        .file => |name| try tar.writeFileBytes(name, "unsafe", .{}),
        .link => |name| try tar.writeLink(name, "../outside", .{}),
    }
    try tar.finishPedantically();
    return @import("update_archive.zig").gzipAlloc(testing.allocator, writer.buffered());
}

fn testRoot(home: Dir) !Dir {
    return home.openDir(testing.io, test_cache, .{ .iterate = true });
}

fn testHome(home: Dir) ![:0]u8 {
    return home.realPathFileAlloc(testing.io, ".", testing.allocator);
}

fn expectContents(dir: Dir, path: []const u8, bytes: []const u8) !void {
    const actual = try dir.readFileAlloc(testing.io, path, testing.allocator, .limited(1024));
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(bytes, actual);
}

test "tui bundle installs private executable and notices next to, not over, legacy files" {
    if (!supported) return error.SkipZigTest;
    const io = testing.io;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(tmp.dir);
    defer a.free(home);
    try tmp.dir.createDirPath(io, state_dir ++ "/tui");
    try tmp.dir.writeFile(io, .{ .sub_path = state_dir ++ "/tui/legacy", .data = "untouched" });
    const archive = try testBundle(.none);
    defer a.free(archive);
    const first = try materialize(io, a, home, archive);
    defer a.free(first);
    const key = cacheKey(archive);
    const expected_path = try std.fs.path.join(a, &.{ home, state_dir, cache_dir, &key, client_name });
    defer a.free(expected_path);
    try testing.expectEqualStrings(expected_path, first);
    const root = try testRoot(tmp.dir);
    defer root.close(io);
    const final = try root.openDir(io, &key, .{});
    defer final.close(io);
    try expectContents(final, client_name, test_output);
    const notice = "third_party/licenses/NOTICE.txt";
    try expectContents(final, notice, "test notice\n");
    try expectContents(tmp.dir, state_dir ++ "/tui/legacy", "untouched");
    try testing.expectEqual(@as(u32, 0o600), (try final.statFile(io, notice, .{})).permissions.toMode() & 0o777);
    const before = try final.statFile(io, client_name, .{});
    try testing.expectEqual(@as(u32, 0o700), before.permissions.toMode() & 0o777);
    const second = try materialize(io, a, home, archive);
    defer a.free(second);
    try testing.expectEqualStrings(first, second);
    const after = try final.statFile(io, client_name, .{});
    try testing.expectEqual(before.inode, after.inode);
    try testing.expectEqual(before.mtime, after.mtime);
}

test "tui bundle rejects same-size executable tampering and cache links" {
    if (!supported) return error.SkipZigTest;
    const io = testing.io;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(tmp.dir);
    defer a.free(home);
    const archive = try testBundle(.none);
    defer a.free(archive);
    a.free(try materialize(io, a, home, archive));
    const root = try testRoot(tmp.dir);
    defer root.close(io);
    const key = cacheKey(archive);
    const final = try root.openDir(io, &key, .{});
    defer final.close(io);
    var tampered: [test_output.len]u8 = undefined;
    @memcpy(&tampered, test_output);
    tampered[0] ^= 1;
    try final.writeFile(io, .{ .sub_path = client_name, .data = &tampered });
    try testing.expectError(error.CorruptTuiCache, materialize(io, a, home, archive));
    try expectContents(final, client_name, &tampered);

    try final.rename(client_name, final, "renamed", io);
    try final.symLink(io, "renamed", client_name, .{});
    try testing.expectError(error.CorruptTuiCache, materialize(io, a, home, archive));
}

test "tui bundle does not follow a linked cache root" {
    if (!supported) return error.SkipZigTest;
    const io = testing.io;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(tmp.dir);
    defer a.free(home);
    try tmp.dir.createDir(io, state_dir, .fromMode(dir_mode));
    try tmp.dir.createDir(io, "unrelated", .fromMode(dir_mode));
    try tmp.dir.symLink(io, "../unrelated", test_cache, .{ .is_directory = true });
    const archive = try testBundle(.none);
    defer a.free(archive);
    if (materialize(io, a, home, archive)) |exe| {
        a.free(exe);
        return error.FollowedTuiCacheSymlink;
    } else |err| switch (err) {
        error.NotDir, error.SymLinkLoop => {},
        else => return err,
    }
    const other = try tmp.dir.openDir(io, "unrelated", .{ .iterate = true });
    defer other.close(io);
    var names = other.iterate();
    try testing.expect((try names.next(io)) == null);
}

test "tui bundle rejects traversal, absolute paths, and links without publishing partial installs" {
    if (!supported) return error.SkipZigTest;
    const io = testing.io;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(tmp.dir);
    defer a.free(home);
    for ([_][]const u8{ "companion/../outside", "companion/a//b", "/outside", "different-root/LICENSE", "companion/C:\\outside" }) |bad_path| {
        const archive = try testBundle(.{ .file = bad_path });
        defer a.free(archive);
        try testing.expectError(error.UnsafeTuiArchivePath, materialize(io, a, home, archive));
    }
    const archive = try testBundle(.{ .link = "companion/linked" });
    defer a.free(archive);
    try testing.expectError(error.UnsupportedTuiArchiveEntry, materialize(io, a, home, archive));
    const root = try testRoot(tmp.dir);
    defer root.close(io);
    var names = root.iterate();
    try testing.expect((try names.next(io)) == null);
}

test "tui bundle validates the gzip footer and rejects trailing compressed data" {
    if (!supported) return error.SkipZigTest;
    const a = testing.allocator;
    const archive = try testBundle(.none);
    defer a.free(archive);
    const trailing = try std.mem.concat(a, u8, &.{ archive, "extra" });
    defer a.free(trailing);
    try testing.expectError(error.CorruptTuiBundle, decompress(a, trailing));
    archive[archive.len - 8] ^= 1;
    try testing.expectError(error.CorruptTuiBundle, decompress(a, archive));
}

test "tui bundle rejects oversized binary tar size fields before iterator padding" {
    if (!supported) return error.SkipZigTest;
    const a = testing.allocator;
    const archive = try testBundle(.none);
    defer a.free(archive);
    const tar = try decompress(a, archive);
    defer a.free(tar);
    const size = tar[tar_block + 124 ..][0..12];
    @memset(size, 0);
    size[0] = 0x80;
    @memset(size[4..], 0xff);
    try testing.expectError(error.UnsupportedTuiArchiveEntry, unpack(testing.io, null, tar));
}

test "tui bundle concurrent first use publishes one verified tree" {
    if (!supported) return error.SkipZigTest;
    const io = testing.io;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(tmp.dir);
    defer a.free(home);
    const archive = try testBundle(.none);
    defer a.free(archive);
    const Job = struct {
        result: anyerror![]u8 = error.NotStarted,
        fn run(job: *@This(), begin: *Io.Event, worker_home: []const u8, bundle: []const u8) void {
            begin.waitUncancelable(testing.io);
            job.result = materialize(testing.io, testing.allocator, worker_home, bundle);
        }
    };
    var begin: Io.Event = .unset;
    var jobs: [4]Job = @splat(.{});
    defer for (&jobs) |*job| {
        if (job.result) |exe| a.free(exe) else |_| {}
    };
    var threads: [jobs.len]std.Thread = undefined;
    var started: usize = 0;
    {
        defer {
            begin.set(io);
            for (threads[0..started]) |thread| thread.join();
        }
        for (&jobs, &threads) |*job, *thread| {
            thread.* = try std.Thread.spawn(.{}, Job.run, .{ job, &begin, home, archive });
            started += 1;
        }
    }
    const first = try jobs[0].result;
    for (&jobs) |job| try testing.expectEqualStrings(first, try job.result);
    const root = try testRoot(tmp.dir);
    defer root.close(io);
    var names = root.iterate();
    try testing.expectEqualStrings(&cacheKey(archive), (try names.next(io)).?.name);
    try testing.expect((try names.next(io)) == null);
}
