//! Multi-threaded stress tests of the threaded heap, the locks and `Arc`,
//! and the thread checks of the heap without thread support.
const std = @import("std");
const builtin = @import("builtin");
const checked = @import("checked.zig").threaded;
const local = @import("checked.zig");
const testing = std.testing;
const Heap = checked.Heap;
const Box = checked.Box;
const Violation = checked.Violation;
const elsewhere = @import("checked_thread_tests.zig").elsewhere;

const quiet: Heap.Options = .{ .capture_traces = false };

const threads = 6;

fn spawnAll(comptime f: anytype, args: anytype) ![threads]std.Thread {
    var ts: [threads]std.Thread = undefined;
    for (&ts, 0..) |*t, i| t.* = try checked.spawn(.{}, f, args ++ .{i});
    return ts;
}

fn joinAll(ts: [threads]std.Thread) void {
    for (ts) |t| t.join();
}

const Pair = struct { a: u64, b: u64 };

test "stress: borrows of one shared allocation from many threads" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var heap = Heap.init(testing.allocator, quiet);
    defer _ = heap.deinit();
    const box = try heap.create(Pair, .{ .a = 0, .b = 0 });
    box.share();
    var writes: std.atomic.Value(u64) = .init(0);
    var torn: std.atomic.Value(u64) = .init(0);
    joinAll(try spawnAll(struct {
        fn run(b: Box(Pair), w: *std.atomic.Value(u64), t: *std.atomic.Value(u64), id: usize) void {
            for (0..20_000) |i| {
                if ((i + id) % 4 == 0) {
                    const m = b.tryBorrowMut() catch continue;
                    m.ptr.a += 1;
                    m.ptr.b += 1;
                    _ = w.fetchAdd(1, .monotonic);
                    m.release();
                } else {
                    const s = b.tryBorrow() catch continue;
                    if (s.ptr.a != s.ptr.b) _ = t.fetchAdd(1, .monotonic);
                    s.release();
                }
            }
        }
    }.run, .{ box, &writes, &torn }));
    const s = box.borrow();
    try testing.expectEqual(@as(u64, 0), torn.load(.monotonic));
    try testing.expectEqual(writes.load(.monotonic), s.ptr.a);
    try testing.expectEqual(s.ptr.a, s.ptr.b);
    s.release();
    box.destroy();
}

test "stress: destroy races with borrows on other threads" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var heap = Heap.init(testing.allocator, quiet);
    defer _ = heap.deinit();
    var bad: std.atomic.Value(u64) = .init(0);
    for (0..50) |_| {
        const box = try heap.create(u64, 42);
        box.share();
        const ts = try spawnAll(struct {
            fn run(b: Box(u64), out: *std.atomic.Value(u64), id: usize) void {
                if (id == 0) {
                    while (true) {
                        b.tryDestroy() catch |err| {
                            if (err != error.FreeWhileBorrowed) _ = out.fetchAdd(1, .monotonic);
                            std.atomic.spinLoopHint();
                            continue;
                        };
                        break;
                    }
                    return;
                }
                for (0..100_000) |_| {
                    const s = b.tryBorrow() catch |err| {
                        if (err != error.UseAfterFree) _ = out.fetchAdd(1, .monotonic);
                        return;
                    };
                    // Poisoned or reused memory would show here.
                    if (s.ptr.* != 42) _ = out.fetchAdd(1, .monotonic);
                    s.release();
                }
            }
        }.run, .{ box, &bad });
        joinAll(ts);
        try testing.expectError(error.UseAfterFree, box.tryBorrow());
    }
    try testing.expectEqual(@as(u64, 0), bad.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), heap.liveCount());
}

test "stress: one Box passed around by transfer and claim" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var heap = Heap.init(testing.allocator, quiet);
    defer _ = heap.deinit();
    const box = try heap.create(u64, 0);
    box.transfer();
    var mailbox: checked.Mutex(?Box(u64)) = .init(box);
    const rounds = 2_000;
    joinAll(try spawnAll(struct {
        fn run(mb: *checked.Mutex(?Box(u64)), id: usize) void {
            _ = id;
            var done: usize = 0;
            while (done < rounds) {
                const g = mb.lock();
                const taken = g.get().*;
                g.get().* = null;
                g.release();
                const b = taken orelse {
                    std.Thread.yield() catch {};
                    continue;
                };
                b.claim();
                b.get().* += 1;
                b.transfer();
                const put = mb.lock();
                put.get().* = b;
                put.release();
                done += 1;
            }
        }
    }.run, .{&mailbox}));
    box.claim();
    try testing.expectEqual(@as(u64, threads * rounds), box.get().*);
    box.destroy();
}

test "stress: Mutex and RwLock keep their values consistent" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var counter: checked.Mutex(u64) = .init(0);
    var pair: checked.RwLock(Pair) = .init(.{ .a = 0, .b = 0 });
    var torn: std.atomic.Value(u64) = .init(0);
    joinAll(try spawnAll(struct {
        fn run(c: *checked.Mutex(u64), p: *checked.RwLock(Pair), t: *std.atomic.Value(u64), id: usize) void {
            for (0..10_000) |_| {
                const g = c.lock();
                g.get().* += 1;
                g.release();
                if (id % 2 == 0) {
                    const w = p.write();
                    w.get().a += 1;
                    w.get().b += 1;
                    w.release();
                } else {
                    const r = p.read();
                    if (r.get().a != r.get().b) _ = t.fetchAdd(1, .monotonic);
                    r.release();
                }
            }
        }
    }.run, .{ &counter, &pair, &torn }));
    try testing.expectEqual(@as(u64, threads * 10_000), counter.lock().get().*);
    const r = pair.read();
    try testing.expectEqual(@as(u64, threads / 2 * 10_000), r.get().a);
    try testing.expectEqual(@as(u64, 0), torn.load(.monotonic));
    r.release();
}

test "stress: Arc cloned and released from many threads" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var heap = Heap.init(testing.allocator, quiet);
    defer _ = heap.deinit();
    const shared = try heap.arc(checked.Mutex(u64), .init(0));
    var ts: [threads]std.Thread = undefined;
    for (&ts) |*t| t.* = try checked.spawn(.{}, struct {
        fn run(mine: checked.Arc(checked.Mutex(u64))) void {
            for (0..5_000) |_| {
                const c = mine.clone();
                const g = c.get().lock();
                g.get().* += 1;
                g.release();
                c.release();
            }
            mine.release();
        }
    }.run, .{shared.clone()});
    joinAll(ts);
    try testing.expectEqual(@as(usize, 1), shared.refCount());
    const g = shared.get().lock();
    try testing.expectEqual(@as(u64, threads * 5_000), g.get().*);
    g.release();
    shared.release();
    try testing.expectEqual(@as(usize, 0), heap.liveCount());
}

test "stress: many threads allocate from one heap" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var heap = Heap.init(testing.allocator, quiet);
    joinAll(try spawnAll(struct {
        fn run(h: *Heap, id: usize) void {
            for (0..2_000) |i| {
                const b = h.create(u64, i) catch unreachable;
                var buf = h.alloc(u32, 4) catch unreachable;
                buf.at(3).* = @intCast(id);
                buf.resize(64) catch unreachable;
                if (buf.at(3).* != id or b.get().* != i) unreachable;
                var r = h.region() catch unreachable;
                _ = r.dupe(u8, "scratch") catch unreachable;
                r.reset();
                r.deinit();
                buf.destroy();
                b.destroy();
            }
        }
    }.run, .{&heap}));
    try testing.expectEqual(@as(usize, 0), heap.liveCount());
    try testing.expectEqual(@as(usize, 0), heap.deinit());
}

test "handles are 16 bytes on 64-bit targets" {
    if (@sizeOf(usize) != 8) return error.SkipZigTest;
    try testing.expectEqual(16, @sizeOf(Box(u8)));
    try testing.expectEqual(16, @sizeOf(checked.Buf(u8)));
    try testing.expectEqual(16, @sizeOf(checked.Region));
    try testing.expectEqual(16, @sizeOf(checked.Arc(u8)));
    try testing.expectEqual(16, @sizeOf(checked.Mutex(u8).Guard));
}

const LocalOp = enum { get, peek, borrow, borrow_mut, destroy, ref_get };

fn attemptLocal(box: local.Box(u32), op: LocalOp) Violation!void {
    switch (op) {
        .get => _ = try box.tryGet(),
        .peek => _ = try box.tryPeek(),
        .borrow => try (try box.tryBorrow()).tryRelease(),
        .borrow_mut => try (try box.tryBorrowMut()).tryRelease(),
        .destroy => try box.tryDestroy(),
        .ref_get => _ = try box.ref().tryGet(),
    }
}

test "local heap: another thread's use is reported in safe builds" {
    if (builtin.single_threaded or !std.debug.runtime_safety) return error.SkipZigTest;
    var heap = local.Heap.init(testing.allocator, quiet_local);
    defer _ = heap.deinit();
    const box = try heap.create(u32, 1);
    for ([_]LocalOp{ .get, .peek, .borrow, .borrow_mut, .destroy, .ref_get }) |op| {
        try testing.expectError(error.WrongThread, elsewhere(attemptLocal, .{ box, op }));
    }
    const g = box.borrow();
    try testing.expectError(error.WrongThread, elsewhere(struct {
        fn run(guard: local.Shared(u32)) Violation!void {
            try guard.tryRelease();
        }
    }.run, .{g}));
    g.release();
    var region = try heap.region();
    const node = try region.create(u64, 5);
    try testing.expectError(error.WrongThread, elsewhere(struct {
        fn run(n: local.RegionRef(u64)) Violation!void {
            _ = try n.tryGet();
        }
    }.run, .{node}));
    try testing.expectError(error.WrongThread, elsewhere(local.Region.tryDeinit, .{region}));
    // The owning thread is unaffected.
    try testing.expectEqual(@as(u64, 5), node.get().*);
    region.deinit();
    box.get().* += 1;
    box.destroy();
}

test "local heap: it belongs to the thread that allocates first" {
    if (builtin.single_threaded or !std.debug.runtime_safety) return error.SkipZigTest;
    var heap = local.Heap.init(testing.allocator, quiet_local);
    defer _ = heap.deinit();
    var made: ?local.Box(u32) = null;
    var step: std.atomic.Value(u8) = .init(0);
    const t = try std.Thread.spawn(.{}, struct {
        fn run(h: *local.Heap, out: *?local.Box(u32), s: *std.atomic.Value(u8)) void {
            const b = h.create(u32, 7) catch unreachable;
            out.* = b;
            s.store(1, .release);
            while (s.load(.acquire) != 2) std.Thread.yield() catch {};
            b.destroy();
        }
    }.run, .{ &heap, &made, &step });
    while (step.load(.acquire) != 1) std.Thread.yield() catch {};
    try testing.expectError(error.WrongThread, made.?.tryGet());
    step.store(2, .release);
    t.join();
}

test "local heap: its types never cross threads" {
    comptime {
        std.debug.assert(!checked.isSend(local.Box(u32)));
        std.debug.assert(!checked.isSend(local.Ref(u32)));
        std.debug.assert(!checked.isSend(local.Region));
        std.debug.assert(!checked.isSend(local.RegionSlice(u8)));
        std.debug.assert(!checked.isSend(*local.Heap));
        std.debug.assert(!checked.isSend(*checked.Mutex(local.Box(u32))));
        std.debug.assert(checked.isSend(*Heap));
    }
}

test "local heap: handles are 16 bytes on 64-bit targets" {
    if (@sizeOf(usize) != 8) return error.SkipZigTest;
    try testing.expectEqual(16, @sizeOf(local.Box(u8)));
    try testing.expectEqual(16, @sizeOf(local.Buf(u8)));
    try testing.expectEqual(16, @sizeOf(local.Region));
}

const quiet_local: local.Heap.Options = .{ .capture_traces = false };
