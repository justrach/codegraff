//! Tests for the guard allocator. They run in `zig build test` on targets
//! with mmap and mprotect; the allocator itself backs `-Dguard-tests`.
const std = @import("std");
const posix = std.posix;
const GuardAllocator = @import("guard.zig").GuardAllocator;

test "allocations are usable, aligned and end at the guard page" {
    var guard: GuardAllocator = .init;
    const gpa = guard.allocator();
    const page = std.heap.pageSize();

    const bytes = try gpa.alloc(u8, 100);
    @memset(bytes, 0xAB);
    try std.testing.expectEqual(@as(usize, 0), (@intFromPtr(bytes.ptr) + bytes.len) % page);

    const words = try gpa.alloc(u64, 3);
    for (words, 0..) |*w, i| w.* = i;
    try std.testing.expect(std.mem.isAligned(@intFromPtr(words.ptr), @alignOf(u64)));

    const big = try gpa.alloc(u8, page * 3 + 7);
    big[big.len - 1] = 1;

    gpa.free(bytes);
    gpa.free(words);
    gpa.free(big);
    try std.testing.expectEqual(@as(usize, 0), guard.deinit());
}

test "realloc moves and keeps contents" {
    var guard: GuardAllocator = .init;
    const gpa = guard.allocator();
    var items = try gpa.alloc(u32, 4);
    for (items, 0..) |*x, i| x.* = @intCast(i * 10);
    const before = @intFromPtr(items.ptr);
    items = try gpa.realloc(items, 8);
    try std.testing.expect(@intFromPtr(items.ptr) != before);
    try std.testing.expectEqualSlices(u32, &.{ 0, 10, 20, 30 }, items[0..4]);
    gpa.free(items);
    try std.testing.expectEqual(@as(usize, 0), guard.deinit());
}

test "works under std containers and reports unfreed allocations" {
    var guard: GuardAllocator = .init;
    const gpa = guard.allocator();
    var list: std.ArrayList(u16) = .empty;
    for (0..2000) |i| try list.append(gpa, @intCast(i));
    try std.testing.expectEqual(@as(u16, 1999), list.items[1999]);
    try std.testing.expectEqual(@as(usize, 1), guard.deinit());
}

test "quarantine capacity is configurable and the oldest entry is evicted" {
    var guard: GuardAllocator = .initOptions(.{ .quarantine = 4 });
    const gpa = guard.allocator();
    var addrs: [10]usize = undefined;
    for (&addrs) |*addr| {
        const b = try gpa.alloc(u8, 8);
        addr.* = @intFromPtr(b.ptr);
        gpa.free(b);
    }
    try std.testing.expectEqual(@as(usize, 4), guard.count);
    try std.testing.expectEqual(@as(usize, 4), guard.quarantine.len);
    // Evicted mappings go back to the OS and their addresses may be handed
    // out again, so check the ring's contents rather than absence.
    for (addrs[6..], 0..) |addr, i| {
        try std.testing.expectEqual(addr, guard.quarantine[(guard.head + i) % 4].start);
    }
    try std.testing.expectEqual(@as(usize, 0), guard.deinit());
}

test "the default quarantine holds 8192 freed allocations in its own mapping" {
    var guard: GuardAllocator = .init;
    try std.testing.expectEqual(@as(usize, 8192), guard.quarantine_capacity);
    try std.testing.expectEqual(@as(usize, 0), guard.quarantine.len);
    const gpa = guard.allocator();
    gpa.free(try gpa.alloc(u8, 1));
    try std.testing.expectEqual(@as(usize, 8192), guard.quarantine.len);
    try std.testing.expect(std.mem.isAligned(@intFromPtr(guard.quarantine.ptr), std.heap.pageSize()));
    try std.testing.expectEqual(@as(usize, 0), guard.deinit());
}

test "a zero quarantine returns freed memory at once" {
    var guard: GuardAllocator = .initOptions(.{ .quarantine = 0 });
    const gpa = guard.allocator();
    for (0..100) |_| gpa.free(try gpa.alloc(u8, 32));
    try std.testing.expectEqual(@as(usize, 0), guard.count);
    try std.testing.expectEqual(@as(usize, 0), guard.deinit());
}

test "live table survives growth and removal in any order" {
    var guard: GuardAllocator = .initOptions(.{ .quarantine = 16 });
    const gpa = guard.allocator();
    var bufs: [3000][]u8 = undefined;
    for (&bufs, 0..) |*b, i| {
        b.* = try gpa.alloc(u8, i % 50 + 1);
        @memset(b.*, @truncate(i));
    }
    try std.testing.expectEqual(@as(usize, bufs.len), guard.live_count);
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    prng.random().shuffle([]u8, &bufs);
    for (bufs[0..2000]) |b| gpa.free(b);
    try std.testing.expectEqual(@as(usize, 1000), guard.live_count);
    for (bufs[2000..]) |b| try std.testing.expect(guard.liveFind(@intFromPtr(b.ptr)) != null);
    for (bufs[2000..]) |b| gpa.free(b);
    try std.testing.expectEqual(@as(usize, 0), guard.live_count);
    for (guard.live) |entry| try std.testing.expectEqual(@as(usize, 0), entry.start);
    try std.testing.expectEqual(@as(usize, 0), guard.deinit());
}

test "fault addresses are classified" {
    var guard: GuardAllocator = .init;
    const gpa = guard.allocator();
    const page = std.heap.pageSize();
    var buf: [256]u8 = undefined;
    var trace: [GuardAllocator.free_trace_frames]usize = undefined;
    const contains = struct {
        fn f(haystack: []const u8, needle: []const u8) bool {
            return std.mem.indexOf(u8, haystack, needle) != null;
        }
    }.f;

    const live = try gpa.alloc(u8, 16);
    const live_at = @intFromPtr(live.ptr);
    var r = guard.describe(live_at + 16, &buf, &trace);
    try std.testing.expect(std.mem.startsWith(u8, r.line, "guard: heap buffer overrun: "));
    try std.testing.expect(contains(r.line, "is at offset 16 of a 16-byte allocation at 0x"));
    try std.testing.expectEqual(@as(usize, 0), r.free_trace.len);

    const whole = try gpa.alloc(u8, page);
    r = guard.describe(@intFromPtr(whole.ptr) - 1, &buf, &trace);
    try std.testing.expect(std.mem.startsWith(u8, r.line, "guard: heap buffer underrun: "));
    try std.testing.expect(contains(r.line, "is at offset -1 of a "));

    r = guard.describe(live_at + 3, &buf, &trace);
    try std.testing.expect(contains(r.line, "at offset 3 of a live 16-byte allocation"));

    gpa.free(live);
    r = guard.describe(live_at + 3, &buf, &trace);
    try std.testing.expect(std.mem.startsWith(u8, r.line, "guard: use after free (or double free): "));
    try std.testing.expect(contains(r.line, "is at offset 3 of a freed 16-byte allocation"));
    if (GuardAllocator.free_trace_frames != 0) try std.testing.expect(r.free_trace.len != 0);
    r = guard.describe(live_at + 16, &buf, &trace);
    try std.testing.expect(std.mem.startsWith(u8, r.line, "guard: heap buffer overrun: "));
    try std.testing.expect(contains(r.line, "of a freed 16-byte allocation"));

    r = guard.describe(@intFromPtr(&buf), &buf, &trace);
    try std.testing.expect(std.mem.endsWith(u8, r.line, "is not in memory managed by this GuardAllocator"));

    gpa.free(whole);
    try std.testing.expectEqual(@as(usize, 0), guard.deinit());
}

test "a busy allocator lock prints a fault line and does not walk the tables" {
    var buf: [128]u8 = undefined;
    const line = GuardAllocator.busyFaultLine(&buf, 0xabc);
    try std.testing.expectEqualStrings("guard: fault at 0xabc; allocator lock busy\n", line);
}

test "the fault handler keeps the previous one for chaining and deinit restores it" {
    var before: posix.Sigaction = undefined;
    posix.sigaction(.SEGV, null, &before);
    var guard: GuardAllocator = .init;
    guard.installFaultHandler();
    var during: posix.Sigaction = undefined;
    posix.sigaction(.SEGV, null, &during);
    try std.testing.expect(during.handler.sigaction == &GuardAllocator.fault_reporter.handle);
    try std.testing.expect(GuardAllocator.fault_reporter.previous[0].handler.sigaction == before.handler.sigaction);
    _ = guard.deinit();
    var after: posix.Sigaction = undefined;
    posix.sigaction(.SEGV, null, &after);
    try std.testing.expect(after.handler.sigaction == before.handler.sigaction);
}
