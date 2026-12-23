//! Who is listening, read from /proc (ADR 0425). Minimal Linux installs have no
//! `lsof`, and without an answer every job counts as a possible server: none is
//! stopped when idle, and all of them outlive the session. macOS uses `lsof`.
//! Plain syscalls, as in proc_identity.zig: a /proc read can panic the Io layer.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const A = std.mem.Allocator;
const Probe = @import("job_browser_guard.zig").Probe;

const max_table = 16 * 1024 * 1024;
const listen_state = "0A"; // TCP_LISTEN

const Row = struct { local: []const u8, listening: bool, inode: u64 };

/// One line of /proc/net/{tcp,udp,raw}{,6}. Null for the header.
fn parseRow(line: []const u8) ?Row {
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    const slot = it.next() orelse return null;
    if (slot[slot.len - 1] != ':') return null;
    const local = it.next() orelse return null;
    _ = it.next() orelse return null; // remote
    const state = it.next() orelse return null;
    for (0..5) |_| _ = it.next() orelse return null; // queues, timer, retransmits, uid, timeout
    const inode = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
    return .{ .local = local, .listening = std.mem.eql(u8, state, listen_state), .inode = inode };
}

/// `0100007F:0BB8` as lsof writes it: `127.0.0.1:3000`, `[::1]:3000`, `*:3000`.
/// The kernel prints each 32-bit word of the address in host order.
fn writeAddress(out: *std.ArrayList(u8), a: A, local: []const u8) !void {
    const colon = std.mem.indexOfScalar(u8, local, ':') orelse return error.Malformed;
    const port = std.fmt.parseInt(u16, local[colon + 1 ..], 16) catch return error.Malformed;
    var bytes: [16]u8 = undefined;
    const n = colon / 2;
    if ((n != 4 and n != 16) or colon != n * 2) return error.Malformed;
    for (0..n / 4) |i| {
        const word = std.fmt.parseInt(u32, local[i * 8 ..][0..8], 16) catch return error.Malformed;
        bytes[i * 4 ..][0..4].* = @bitCast(word);
    }
    if (std.mem.allEqual(u8, bytes[0..n], 0)) return out.print(a, "*:{d}", .{port});
    if (n == 4) return out.print(a, "{f}", .{std.Io.net.Ip4Address{ .bytes = bytes[0..4].*, .port = port }});
    return out.print(a, "{f}", .{std.Io.net.Ip6Address{ .bytes = bytes, .port = port }});
}

fn openProc(a: A, comptime fmt: []const u8, args: anytype, dir: bool) !linux.fd_t {
    const path = try std.fmt.allocPrint(a, fmt, args);
    return std.posix.openat(std.posix.AT.FDCWD, path, .{ .DIRECTORY = dir, .CLOEXEC = true }, 0);
}

/// procfs reports size 0, so read to the end.
fn readProc(a: A, comptime fmt: []const u8, args: anytype) ![]const u8 {
    const fd = try openProc(a, fmt, args, false);
    defer _ = linux.close(fd);
    var out: std.ArrayList(u8) = .empty;
    while (true) {
        try out.ensureUnusedCapacity(a, 16 * 1024);
        const n = try std.posix.read(fd, out.unusedCapacitySlice());
        if (n == 0) return out.items;
        out.items.len += n;
        if (out.items.len > max_table) return error.TooLarge;
    }
}

/// The numeric names in a /proc directory: process ids, or open descriptors.
fn numbers(a: A, comptime fmt: []const u8, args: anytype) ![]const u32 {
    const fd = try openProc(a, fmt, args, true);
    defer _ = linux.close(fd);
    var out: std.ArrayList(u32) = .empty;
    var buf: [8 * 1024]u8 align(@alignOf(linux.dirent64)) = undefined;
    while (true) {
        const rc = linux.getdents64(fd, &buf, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .NOENT, .SRCH => return error.FileNotFound, // the process ended
            else => return error.Unreadable,
        }
        if (rc == 0) return out.items;
        var at: usize = 0;
        while (at < rc) {
            const len = std.mem.readInt(u16, buf[at + @offsetOf(linux.dirent64, "reclen") ..][0..2], builtin.cpu.arch.endian());
            const name = std.mem.sliceTo(buf[at + @offsetOf(linux.dirent64, "name") .. at + len], 0);
            if (std.fmt.parseInt(u32, name, 10)) |n| try out.append(a, n) else |_| {}
            at += len;
        }
    }
}

const Stat = struct { state: u8, group: i32 };

fn parseStat(text: []const u8) ?Stat {
    const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse return null; // the name may hold ')' too
    var it = std.mem.tokenizeAny(u8, text[close + 1 ..], " \n");
    const state = it.next() orelse return null;
    _ = it.next() orelse return null; // parent
    return .{ .state = state[0], .group = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null };
}

const Descriptors = struct { sockets: []const u64, opaque_ring: bool };

/// Null when the process ended meanwhile. An error when it may not be read.
fn descriptors(a: A, pid: u32) !?Descriptors {
    const fds = numbers(a, "/proc/{d}/fd", .{pid}) catch |err| return if (err == error.FileNotFound) null else err;
    var sockets: std.ArrayList(u64) = .empty;
    var ring = false;
    for (fds) |fd| {
        var path: [48]u8 = undefined;
        var buf: [128]u8 = undefined;
        const rc = linux.readlink(try std.fmt.bufPrintSentinel(&path, "/proc/{d}/fd/{d}", .{ pid, fd }, 0), &buf, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .NOENT, .SRCH => continue, // closed, or the process ended, meanwhile
            else => return error.Unreadable,
        }
        const target = buf[0..rc];
        if (std.mem.cutPrefix(u8, target, "socket:[")) |rest| {
            try sockets.append(a, std.fmt.parseInt(u64, std.mem.trimEnd(u8, rest, "]"), 10) catch return error.Malformed);
        } else if (std.mem.eql(u8, target, "anon_inode:[io_uring]")) ring = true; // can hold sockets with no descriptor
    }
    return .{ .sockets = sockets.items, .opaque_ring = ring };
}

const Member = struct { pid: u32, open: Descriptors };

/// Every live process of the group, with what it has open.
fn members(a: A, group: i32) ![]const Member {
    var out: std.ArrayList(Member) = .empty;
    var seen = false;
    for (try numbers(a, "/proc", .{})) |pid| {
        const text = readProc(a, "/proc/{d}/stat", .{pid}) catch |err| {
            // Only a process that ended is skipped: a live one left out could be the server.
            if (err == error.FileNotFound or err == error.ProcessNotFound) continue;
            return err;
        };
        const stat = parseStat(text) orelse return error.Malformed;
        if (stat.group != group) continue;
        seen = true;
        if (stat.state == 'Z' or stat.state == 'X') continue; // dead: holds nothing
        try out.append(a, .{ .pid = pid, .open = try descriptors(a, pid) orelse continue });
    }
    return if (seen) out.items else error.NoSuchGroup;
}

/// Does the group hold an internet socket? Anything unreadable or unfamiliar is
/// `unknown`, never `closed`: only `closed` lets a job be stopped.
pub fn probeGroup(gpa: A, group: i32) Probe {
    if (comptime builtin.os.tag != .linux) return .unknown;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    return probeInner(scratch.allocator(), group) catch .unknown;
}

fn probeInner(a: A, group: i32) !Probe {
    var unsure = false;
    for (try members(a, group)) |m| {
        if (m.open.opaque_ring) unsure = true;
        if (m.open.sockets.len == 0) continue;
        // The process's own tables: it may sit in another network namespace.
        inline for (.{ "tcp", "tcp6", "udp", "udp6", "raw", "raw6" }) |table| {
            var lines = std.mem.splitScalar(u8, try netTable(a, m.pid, table), '\n');
            while (lines.next()) |line| {
                const row = parseRow(line) orelse continue;
                if (std.mem.indexOfScalar(u64, m.open.sockets, row.inode) != null) return .listening;
            }
        }
        const local = try readProc(a, "/proc/{d}/net/unix", .{m.pid});
        for (m.open.sockets) |inode| if (!hasUnixInode(local, inode)) {
            unsure = true;
        };
    }
    return if (unsure) .unknown else .closed;
}

/// A kernel built without IPv6 has no `*6` tables.
fn netTable(a: A, pid: u32, comptime name: []const u8) ![]const u8 {
    return readProc(a, "/proc/{d}/net/" ++ name, .{pid}) catch |err|
        if (err == error.FileNotFound and name[name.len - 1] == '6') "" else err;
}

fn hasUnixInode(table: []const u8, inode: u64) bool {
    var lines = std.mem.splitScalar(u8, table, '\n');
    while (lines.next()) |line| {
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        for (0..6) |_| _ = it.next() orelse break;
        const n = std.fmt.parseInt(u64, it.next() orelse continue, 10) catch continue;
        if (n == inode) return true;
    }
    return false;
}

/// TCP listeners as `lsof -Fn` lines (`n127.0.0.1:3000`), so callers parse one
/// format: a process group's, or everyone's for null. Null when unreadable.
pub fn listeners(a: A, group: ?i32) ?[]const u8 {
    if (comptime builtin.os.tag != .linux) return null;
    return listenersInner(a, group) catch null;
}

fn listenersInner(a: A, group: ?i32) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (group) |g| {
        for (try members(a, g)) |m| if (m.open.sockets.len > 0) try appendListeners(&out, a, m.pid, m.open.sockets);
    } else try appendListeners(&out, a, @intCast(linux.getpid()), null);
    return out.items;
}

fn appendListeners(out: *std.ArrayList(u8), a: A, pid: u32, only: ?[]const u64) !void {
    inline for (.{ "tcp", "tcp6" }) |table| {
        var lines = std.mem.splitScalar(u8, try netTable(a, pid, table), '\n');
        while (lines.next()) |line| {
            const row = parseRow(line) orelse continue;
            if (!row.listening) continue;
            if (only) |inodes| if (std.mem.indexOfScalar(u64, inodes, row.inode) == null) continue;
            try out.append(a, 'n');
            try writeAddress(out, a, row.local);
            try out.append(a, '\n');
        }
    }
}

/// Which of these processes hold a TCP listener, as `lsof -Fp` lines.
pub fn listeningPids(a: A, pids: []const i32) ![]const u8 {
    if (comptime builtin.os.tag != .linux) return error.Unsupported;
    var inodes: std.ArrayList(u64) = .empty;
    inline for (.{ "tcp", "tcp6" }) |table| {
        var lines = std.mem.splitScalar(u8, try netTable(a, @intCast(linux.getpid()), table), '\n');
        while (lines.next()) |line| {
            const row = parseRow(line) orelse continue;
            if (row.listening) try inodes.append(a, row.inode);
        }
    }
    var out: std.ArrayList(u8) = .empty;
    for (pids) |pid| {
        const open = descriptors(a, @intCast(pid)) catch continue orelse continue; // not ours to read: not ours to report
        for (open.sockets) |s| if (std.mem.indexOfScalar(u64, inodes.items, s) != null) {
            try out.print(a, "p{d}\n", .{pid});
            break;
        };
    }
    return out.items;
}

const testing = std.testing;

test "ADR 0425: /proc socket rows and addresses read as lsof prints them" {
    const row = parseRow("   3: 0100007F:0BB8 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 48213 1 0000000000000000 100 0 0 10 0").?;
    try testing.expect(row.listening);
    try testing.expectEqual(@as(u64, 48213), row.inode);
    try testing.expect(!parseRow("   4: 0100007F:0BB8 0100007F:D2F0 01 00000000:00000000 00:00000000 00000000  1000        0 48214 1").?.listening);
    try testing.expect(parseRow("  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode") == null);
    try testing.expect(parseRow("") == null);
    if (builtin.cpu.arch.endian() == .little) {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        for ([_][]const u8{ row.local, "00000000:0050", "00000000000000000000000001000000:0BB8", "00000000000000000000000000000000:1F90" }) |local| {
            try writeAddress(&out, testing.allocator, local);
            try out.append(testing.allocator, ' ');
        }
        try testing.expectEqualStrings("127.0.0.1:3000 *:80 [::1]:3000 *:8080 ", out.items);
        for ([_][]const u8{ "", "0100007F", "0100007F:zz", "01007F:0050" }) |bad| try testing.expectError(error.Malformed, writeAddress(&out, testing.allocator, bad));
    }
    const stat = parseStat("77 (a) b (c)) S 1 42 42 0 -1").?;
    try testing.expectEqual(@as(i32, 42), stat.group);
    try testing.expectEqual(@as(u8, 'S'), stat.state);
    try testing.expect(hasUnixInode("Num RefCount Protocol Flags Type St Inode Path\n0000: 00000003 00000000 00000000 0001 03 991 /run/x\n", 991));
    try testing.expect(!hasUnixInode("0000: 00000003 00000000 00000000 0001 03 9911 /run/x\n", 991));
}

test "ADR 0425: a job's group is closed, listening or unknown without lsof" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqual(Probe.unknown, probeGroup(testing.allocator, std.math.maxInt(i32)));
    var quiet = try std.process.spawn(io, .{ .argv = &.{ "sleep", "30" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .pgid = 0 });
    defer quiet.kill(io);
    try testing.expectEqual(Probe.closed, probeGroup(testing.allocator, quiet.id.?));
    try testing.expectEqualStrings("", listeners(a, quiet.id.?).?);
    for ([_][]const u8{ "127.0.0.1:0", "[::1]:0" }) |literal| {
        var addr = try std.Io.net.IpAddress.parseLiteral(literal);
        var server = std.Io.net.IpAddress.listen(&addr, io, .{}) catch continue; // no IPv6 here
        defer server.deinit(io);
        // A child that inherits the listener is a server; its parent's group is not the point.
        const want = try std.fmt.allocPrint(a, "n{s}:{d}\n", .{ literal[0 .. literal.len - 2], server.socket.address.getPort() });
        try testing.expect(std.mem.indexOf(u8, listeners(a, null).?, want) != null);
        var holder = try std.process.spawn(io, .{ .argv = &.{ "sleep", "30" }, .stdin = .{ .file = .{ .handle = server.socket.handle, .flags = .{ .nonblocking = false } } }, .stdout = .ignore, .stderr = .ignore, .pgid = 0 });
        defer holder.kill(io);
        try testing.expectEqual(Probe.listening, probeGroup(testing.allocator, holder.id.?));
        try testing.expectEqualStrings(want, listeners(a, holder.id.?).?);
        const both = [_]i32{ quiet.id.?, holder.id.? };
        try testing.expectEqualStrings(try std.fmt.allocPrint(a, "p{d}\n", .{holder.id.?}), try listeningPids(a, &both));
    }
}
