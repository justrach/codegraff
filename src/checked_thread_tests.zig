//! Thread ownership, transfer, sharing, locks, `Arc` and `isSend` for the
//! checked types.
const std = @import("std");
const builtin = @import("builtin");
const checked = @import("checked.zig").threaded;
const local = @import("checked.zig");
const testing = std.testing;
const Heap = checked.Heap;
const Box = checked.Box;
const Violation = checked.Violation;

const quiet: Heap.Options = .{ .capture_traces = false };

/// Runs `f(args)` on a new thread and returns its result.
pub fn elsewhere(comptime f: anytype, args: anytype) !void {
    if (builtin.single_threaded) return error.SkipZigTest;
    const Args = @TypeOf(args);
    var result: Violation!void = {};
    const t = try std.Thread.spawn(.{}, struct {
        fn run(a: Args, out: *Violation!void) void {
            out.* = @call(.auto, f, a);
        }
    }.run, .{ args, &result });
    t.join();
    return result;
}

const Op = enum { get, peek, borrow, borrow_mut, destroy, transfer, share, claim, ref_get };

fn attempt(box: Box(u32), op: Op) Violation!void {
    switch (op) {
        .get => _ = try box.tryGet(),
        .peek => _ = try box.tryPeek(),
        .borrow => try (try box.tryBorrow()).tryRelease(),
        .borrow_mut => try (try box.tryBorrowMut()).tryRelease(),
        .destroy => try box.tryDestroy(),
        .transfer => try box.tryTransfer(),
        .share => try box.tryShare(),
        .claim => try box.tryClaim(),
        .ref_get => _ = try box.ref().tryGet(),
    }
}

test "threads: an allocation belongs to the thread that made it" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var heap = Heap.init(testing.allocator, quiet);
    defer _ = heap.deinit();
    const box = try heap.create(u32, 1);
    for ([_]Op{ .get, .peek, .borrow, .borrow_mut, .destroy, .transfer, .share, .claim, .ref_get }) |op| {
        try testing.expectError(error.WrongThread, elsewhere(attempt, .{ box, op }));
    }
    // The owner is unaffected.
    box.get().* += 1;
    try testing.expectEqual(@as(u32, 2), box.peek().*);
    box.destroy();
    // A stale handle is a stale handle on every thread.
    try testing.expectError(error.UseAfterFree, elsewhere(attempt, .{ box, .get }));
    try testing.expectError(error.DoubleFree, elsewhere(attempt, .{ box, .destroy }));
}

test "threads: transfer hands an allocation to the thread that claims it" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var heap = Heap.init(testing.allocator, quiet);
    defer _ = heap.deinit();
    const box = try heap.create(u32, 1);
    box.transfer();
    // In transit: nobody may use it, the sender included.
    try testing.expectError(error.WrongThread, box.tryGet());
    try testing.expectError(error.WrongThread, box.tryTransfer());
    try elsewhere(struct {
        fn run(b: Box(u32)) Violation!void {
            try b.tryClaim();
            (try b.tryGet()).* = 10;
            try b.tryTransfer();
        }
    }.run, .{box});
    box.claim();
    box.claim(); // claiming one's own allocation does nothing
    try testing.expectEqual(@as(u32, 10), box.get().*);
    // Claimed elsewhere, it is no longer the sender's.
    box.transfer();
    var step: std.atomic.Value(u8) = .init(0);
    const t = try std.Thread.spawn(.{}, struct {
        fn run(b: Box(u32), s: *std.atomic.Value(u8)) void {
            b.claim();
            s.store(1, .release);
            while (s.load(.acquire) != 2) std.Thread.yield() catch {};
            b.destroy();
        }
    }.run, .{ box, &step });
    while (step.load(.acquire) != 1) std.Thread.yield() catch {};
    try testing.expectError(error.WrongThread, box.tryClaim());
    try testing.expectError(error.WrongThread, box.tryGet());
    step.store(2, .release);
    t.join();
    try testing.expectError(error.UseAfterFree, box.tryGet());
}

test "threads: transfer is refused while borrowed" {
    var heap = Heap.init(testing.allocator, quiet);
    defer _ = heap.deinit();
    const box = try heap.create(u32, 1);
    const view = box.borrow();
    try testing.expectError(error.BorrowConflict, box.tryTransfer());
    view.release();
    const m = box.borrowMut();
    try testing.expectError(error.BorrowConflict, box.tryTransfer());
    m.release();
    box.destroy();
}

test "threads: shared allocations are reached through borrows only" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var heap = Heap.init(testing.allocator, quiet);
    defer _ = heap.deinit();
    const box = try heap.create(u32, 7);
    box.share();
    box.share(); // sharing twice does nothing
    try testing.expectError(error.SharedWithoutBorrow, box.tryGet());
    try testing.expectError(error.SharedWithoutBorrow, box.tryPeek());
    try testing.expectError(error.SharedWithoutBorrow, elsewhere(attempt, .{ box, .get }));
    try testing.expectError(error.SharedWithoutBorrow, elsewhere(attempt, .{ box, .ref_get }));
    try testing.expectError(error.WrongThread, box.tryTransfer());
    try elsewhere(attempt, .{ box, .borrow });
    try elsewhere(attempt, .{ box, .borrow_mut });

    // Borrows conflict across threads exactly as they do on one.
    const m = box.borrowMut();
    m.ptr.* = 8;
    try testing.expectError(error.BorrowConflict, elsewhere(attempt, .{ box, .borrow }));
    try testing.expectError(error.BorrowConflict, elsewhere(attempt, .{ box, .borrow_mut }));
    try testing.expectError(error.FreeWhileBorrowed, elsewhere(attempt, .{ box, .destroy }));
    m.release();
    const s = box.borrow();
    try testing.expectError(error.BorrowConflict, elsewhere(attempt, .{ box, .borrow_mut }));
    try elsewhere(attempt, .{ box, .borrow });
    try testing.expectEqual(@as(u32, 8), s.ptr.*);
    s.release();

    // Any thread may destroy it once nothing is borrowed.
    try elsewhere(attempt, .{ box, .destroy });
    try testing.expectError(error.UseAfterFree, box.tryBorrow());
    try testing.expectError(error.DoubleFree, box.tryDestroy());
}

test "threads: shared bufs" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var heap = Heap.init(testing.allocator, quiet);
    defer _ = heap.deinit();
    var buf = try heap.dupe(u8, "abc");
    buf.share();
    try testing.expectError(error.SharedWithoutBorrow, buf.tryAt(0));
    try testing.expectEqual(@as(usize, 3), buf.len());
    const stale = buf;
    try elsewhere(struct {
        fn run(b: checked.Buf(u8)) Violation!void {
            const g = try b.tryBorrowMut();
            g.ptr[0] = 'x';
            try g.tryRelease();
        }
    }.run, .{buf});
    try buf.resize(5);
    try testing.expectEqual(@as(usize, 5), buf.len());
    try testing.expectError(error.UseAfterFree, stale.tryBorrow());
    const g = buf.borrow();
    try testing.expectEqualStrings("xbc", g.ptr[0..3]);
    g.release();
    buf.destroy();
}

test "threads: a borrow of an unshared allocation is released by its owner" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var heap = Heap.init(testing.allocator, quiet);
    defer _ = heap.deinit();
    const box = try heap.create(u32, 1);
    const g = box.borrowMut();
    try testing.expectError(error.WrongThread, elsewhere(struct {
        fn run(guard: checked.Mut(u32)) Violation!void {
            try guard.tryRelease();
        }
    }.run, .{g}));
    g.release();
    box.destroy();
}

test "threads: a region and its handles belong to one thread" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var heap = Heap.init(testing.allocator, quiet);
    defer _ = heap.deinit();
    var region = try heap.region();
    const node = try region.create(u64, 5);
    try testing.expectError(error.WrongThread, elsewhere(struct {
        fn run(n: checked.RegionRef(u64)) Violation!void {
            _ = try n.tryGet();
        }
    }.run, .{node}));
    try testing.expectError(error.WrongThread, elsewhere(checked.Region.tryDeinit, .{region}));
    region.transfer();
    try testing.expectError(error.WrongThread, node.tryGet());
    try elsewhere(struct {
        fn run(r: checked.Region, n: checked.RegionRef(u64)) Violation!void {
            try r.tryClaim();
            (try n.tryGet()).* += 1;
            const more = r.create(u64, 6) catch unreachable;
            if ((try more.tryGet()).* != 6) unreachable;
            try r.tryTransfer();
        }
    }.run, .{ region, node });
    region.claim();
    try testing.expectEqual(@as(u64, 6), node.get().*);
    region.deinit();
}

test "mutex: a guard copied onto another thread cannot use the lock" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var m: checked.Mutex(u32) = .init(1);
    const g = m.lock();
    var leaked = std.atomic.Value(bool).init(false);
    const t = try std.Thread.spawn(.{}, struct {
        fn run(guard: checked.Mutex(u32).Guard, flag: *std.atomic.Value(bool)) void {
            if (guard.tryGet()) |_| {
                flag.store(true, .release);
            } else |_| if (guard.tryRelease()) |_| {
                flag.store(true, .release);
            } else |_| return;
        }
    }.run, .{ g, &leaked });
    t.join();
    try testing.expect(!leaked.load(.acquire));
    try testing.expectEqual(@as(u32, 1), g.get().*);
    g.release();
}

test "mutex: guards are checked" {
    var m: checked.Mutex(u32) = .init(1);
    const g = m.lock();
    g.get().* += 1;
    try testing.expectError(error.Deadlock, m.tryLock());
    g.release();
    try testing.expectError(error.LockNotHeld, g.tryRelease());
    try testing.expectError(error.LockNotHeld, g.tryGet());
    const again = m.lock();
    // An old guard stays dead while the lock is held again.
    try testing.expectError(error.LockNotHeld, g.tryGet());
    try testing.expectError(error.LockNotHeld, g.tryRelease());
    try testing.expectEqual(@as(u32, 2), again.get().*);
    again.release();
}

test "rwlock: guards are checked" {
    var l: checked.RwLock(u32) = .init(1);
    const w = l.write();
    w.get().* = 2;
    try testing.expectError(error.Deadlock, l.tryRead());
    try testing.expectError(error.Deadlock, l.tryWrite());
    w.release();
    try testing.expectError(error.LockNotHeld, w.tryRelease());
    try testing.expectError(error.LockNotHeld, w.tryGet());

    const r1 = l.read();
    const r2 = l.read();
    try testing.expectEqual(@as(u32, 2), r1.get().* + r2.get().* - 2);
    r1.release();
    r2.release();
    try testing.expectError(error.LockNotHeld, r1.tryRelease());
    try testing.expectError(error.LockNotHeld, r1.tryGet());
    // A guard from an earlier read phase stays dead in a later one.
    const r3 = l.read();
    try testing.expectError(error.LockNotHeld, r1.tryGet());
    try testing.expectError(error.LockNotHeld, w.tryGet());
    r3.release();
}

test "rwlock: releasing one reader twice does not admit a writer" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var l: checked.RwLock(u32) = .init(1);
    const r1 = l.read();
    const r2 = l.read();
    r1.release();
    try testing.expectError(error.LockNotHeld, r1.tryRelease());
    try testing.expectError(error.LockNotHeld, r1.tryGet());
    try testing.expectEqual(@as(u32, 1), r2.get().*);
    var acquired = std.atomic.Value(bool).init(false);
    const t = try std.Thread.spawn(.{}, struct {
        fn run(lock: *checked.RwLock(u32), got: *std.atomic.Value(bool)) void {
            const w = lock.write();
            got.store(true, .release);
            w.release();
        }
    }.run, .{ &l, &acquired });
    std.testing.io.sleep(.fromMilliseconds(30), .awake) catch {};
    try testing.expect(!acquired.load(.acquire));
    r2.release();
    t.join();
    try testing.expect(acquired.load(.acquire));
}

test "arc: counted references, freed at zero" {
    var heap = Heap.init(testing.allocator, quiet);
    defer _ = heap.deinit();
    const a = try heap.arc(u64, 5);
    const b = a.clone();
    try testing.expectEqual(@as(usize, 2), a.refCount());
    comptime std.debug.assert(@TypeOf(a.get()) == *const u64);
    a.release();
    try testing.expectEqual(@as(u64, 5), b.get().*);
    try testing.expectEqual(@as(usize, 1), heap.liveCount());
    b.release();
    try testing.expectEqual(@as(usize, 0), heap.liveCount());
    try testing.expectEqual(@as(usize, 0), b.refCount());
    try testing.expectError(error.UseAfterFree, b.tryGet());
    try testing.expectError(error.UseAfterFree, b.tryClone());
    try testing.expectError(error.DoubleFree, b.tryRelease());
    try testing.expectError(error.DoubleFree, a.tryRelease());
}

test "arc: over-release is caught once the count reaches zero" {
    var heap = Heap.init(testing.allocator, quiet);
    defer _ = heap.deinit();
    const a = try heap.arc(u64, 5);
    const b = a.clone();
    a.release();
    a.release(); // b's reference, really
    try testing.expectError(error.UseAfterFree, b.tryGet());
    try testing.expectError(error.DoubleFree, b.tryRelease());
}

test "arc: mutable through a sync type" {
    var heap = Heap.init(testing.allocator, quiet);
    defer _ = heap.deinit();
    const a = try heap.arc(checked.Mutex(u64), .init(0));
    defer a.release();
    comptime std.debug.assert(@TypeOf(a.get()) == *checked.Mutex(u64));
    const g = a.get().lock();
    g.get().* += 1;
    g.release();
}

test "send: checked types" {
    const Mutex = checked.Mutex;
    comptime {
        std.debug.assert(checked.isSend(Box(u32)));
        std.debug.assert(checked.isSend(checked.Ref(u32)));
        std.debug.assert(checked.isSend(checked.Buf(u8)));
        std.debug.assert(checked.isSend(checked.Region));
        std.debug.assert(checked.isSend(checked.RegionSlice(u8)));
        std.debug.assert(!checked.isSend(Box(*u32)));
        std.debug.assert(!checked.isSend(*Box(u32)));
        std.debug.assert(checked.isSend(*const Box(u32)));
        std.debug.assert(!checked.isSend(checked.Shared(u32)));
        std.debug.assert(!checked.isSend(checked.Mut(u32)));
        std.debug.assert(checked.isSend(Mutex(u32)));
        std.debug.assert(checked.isSend(*Mutex(u32)));
        std.debug.assert(checked.isSend(*checked.RwLock([]const u8)));
        std.debug.assert(!checked.isSend(*Mutex([]u8)));
        std.debug.assert(!checked.isSend(Mutex(u32).Guard));
        std.debug.assert(!checked.isSend(checked.RwLock(u32).ReadGuard));
        std.debug.assert(!checked.isSend(checked.RwLock(u32).WriteGuard));
        std.debug.assert(checked.isSend(checked.Arc(Mutex(u32))));
        std.debug.assert(!checked.isSend(*checked.Arc(u32)));
        std.debug.assert(checked.isSend(*Heap));
        std.debug.assert(checked.isSync(Mutex(u32)));
        std.debug.assert(!checked.isSync(Box(u32)));
    }
}
