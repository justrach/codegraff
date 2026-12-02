//! Handle, borrow, buffer and region tests, run against both heaps.
const std = @import("std");
const testing = std.testing;

// Each case runs against both heaps. The cases are plain functions so that
// every `test` is declared once at the top level and counted once.
const Plain = Suite(@import("checked.zig"));
const Threaded = Suite(@import("checked.zig").threaded);

fn Suite(comptime lib: type) type {
    return struct {
        const Heap = lib.Heap;

        const quiet: Heap.Options = .{ .capture_traces = false };

        fn case1() !void {
            var heap = Heap.init(testing.allocator, .{});
            const box = try heap.create(u32, 41);
            box.get().* += 1;
            try testing.expectEqual(@as(u32, 42), box.peek().*);
            box.destroy();
            try testing.expectEqual(@as(usize, 0), heap.deinit());
        }

        fn case2() !void {
            var heap = Heap.init(testing.allocator, quiet);
            defer _ = heap.deinit();
            const box = try heap.create(u32, 1);
            const weak = box.ref();
            try testing.expect(weak.isAlive());
            box.destroy();
            try testing.expect(!weak.isAlive());
            try testing.expectError(error.UseAfterFree, box.tryGet());
            try testing.expectError(error.UseAfterFree, weak.tryGet());
            try testing.expectError(error.UseAfterFree, weak.tryPeek());
            try testing.expectError(error.UseAfterFree, weak.tryBorrow());
        }

        fn case3() !void {
            var heap = Heap.init(testing.allocator, quiet);
            defer _ = heap.deinit();
            const old = try heap.create(u32, 1);
            old.destroy();
            // Churn through enough allocations to recycle the old slot many times.
            for (0..500) |i| {
                const b = try heap.create(u32, @intCast(i));
                try testing.expectError(error.UseAfterFree, old.tryGet());
                b.destroy();
            }
        }

        fn case4() !void {
            var heap = Heap.init(testing.allocator, quiet);
            defer _ = heap.deinit();
            const box = try heap.create(u8, 0);
            box.destroy();
            try testing.expectError(error.DoubleFree, box.tryDestroy());
        }

        fn case5() !void {
            var heap = Heap.init(testing.allocator, quiet);
            defer _ = heap.deinit();
            const box = try heap.create(u32, 7);
            defer box.destroy();

            const a = box.borrow();
            const b = box.borrow();
            try testing.expectEqual(@as(u32, 7), a.ptr.* + b.ptr.* - 7);
            try testing.expectEqual(@as(u32, 7), box.peek().*); // reading is fine
            try testing.expectError(error.BorrowConflict, box.tryGet()); // writing is not
            try testing.expectError(error.BorrowConflict, box.tryBorrowMut());
            a.release();
            b.release();

            const m = box.borrowMut();
            m.ptr.* = 9;
            try testing.expectError(error.BorrowConflict, box.tryPeek());
            try testing.expectError(error.BorrowConflict, box.tryBorrow());
            try testing.expectError(error.BorrowConflict, box.ref().tryBorrowMut());
            m.release();
            try testing.expectEqual(@as(u32, 9), box.get().*);
        }

        fn case6() !void {
            var heap = Heap.init(testing.allocator, quiet);
            defer _ = heap.deinit();
            const box = try heap.create(u32, 7);
            const shared = box.borrow();
            try testing.expectError(error.FreeWhileBorrowed, box.tryDestroy());
            shared.release();
            try testing.expectError(error.BorrowNotActive, shared.tryRelease());
            const exclusive = box.borrowMut();
            exclusive.release();
            try testing.expectError(error.BorrowNotActive, exclusive.tryRelease());
            box.destroy();
        }

        fn case7() !void {
            var heap = Heap.init(testing.allocator, quiet);
            defer _ = heap.deinit();
            const buf = try heap.dupe(u8, "hello");
            defer buf.destroy();
            try testing.expectEqual(@as(usize, 5), buf.len());
            buf.at(0).* = 'j';
            try testing.expectEqualStrings("jello", buf.peek());
            try testing.expectError(error.IndexOutOfBounds, buf.tryAt(5));
        }

        fn case8() !void {
            var heap = Heap.init(testing.allocator, quiet);
            defer _ = heap.deinit();
            var buf = try heap.alloc(u32, 2);
            defer buf.destroy();
            buf.at(0).* = 10;
            buf.at(1).* = 20;
            const before = buf.ref();

            try buf.resize(100);
            try testing.expectEqual(@as(usize, 100), buf.len());
            try testing.expectEqual(@as(u32, 20), buf.at(1).*);
            // The classic bug: a view taken before the list grew.
            try testing.expectError(error.UseAfterFree, before.tryGet());
            try testing.expectError(error.UseAfterFree, before.tryAt(0));

            const view = buf.borrow();
            try testing.expectError(error.FreeWhileBorrowed, buf.tryResize(4));
            view.release();
        }

        fn case9() !void {
            var heap = Heap.init(testing.allocator, quiet);
            defer _ = heap.deinit();
            var region = try heap.region();
            const copy = region;

            const node = try region.create(u64, 5);
            const text = try region.dupe(u8, "scratch");
            try testing.expectEqual(@as(u64, 5), node.get().*);
            try testing.expectEqualStrings("scratch", text.get());
            try testing.expectError(error.IndexOutOfBounds, text.tryAt(7));

            region.reset();
            try testing.expectError(error.UseAfterFree, node.tryGet());
            try testing.expectError(error.UseAfterFree, text.tryGet());
            try testing.expect(!copy.isAlive()); // a copy taken before the reset is stale too

            const fresh = try region.create(u64, 6);
            try testing.expectEqual(@as(u64, 6), fresh.get().*);
            region.deinit();
            try testing.expectError(error.UseAfterFree, fresh.tryGet());
            try testing.expectError(error.DoubleFree, region.tryDeinit());
        }

        fn case10() !void {
            var heap = Heap.init(testing.allocator, quiet);
            _ = try heap.create(u32, 1);
            _ = try heap.alloc(u8, 16);
            _ = try heap.region();
            const kept = try heap.create(u32, 2);
            kept.destroy();
            try testing.expectEqual(@as(usize, 3), heap.liveCount());
            // testing.allocator would fail this test if deinit left anything behind.
            try testing.expectEqual(@as(usize, 3), heap.deinit());
        }
    };
}

test "box: normal use" {
    try Plain.case1();
    try Threaded.case1();
}

test "box: use after free through the owner and through a ref" {
    try Plain.case2();
    try Threaded.case2();
}

test "box: stale handle stays stale after its slot is reused" {
    try Plain.case3();
    try Threaded.case3();
}

test "box: double free" {
    try Plain.case4();
    try Threaded.case4();
}

test "borrows: many shared, or one exclusive" {
    try Plain.case5();
    try Threaded.case5();
}

test "borrows: cannot free while borrowed, cannot release twice" {
    try Plain.case6();
    try Threaded.case6();
}

test "buf: bounds and element access" {
    try Plain.case7();
    try Threaded.case7();
}

test "buf: resize keeps contents and invalidates other handles" {
    try Plain.case8();
    try Threaded.case8();
}

test "region: reset and deinit invalidate everything made from it" {
    try Plain.case9();
    try Threaded.case9();
}

test "leaks are counted and cleaned up" {
    try Plain.case10();
    try Threaded.case10();
}
