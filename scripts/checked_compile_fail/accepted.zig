//! Control: everything here must compile.
const std = @import("std");
const checked = @import("checked").threaded;

fn work(counter: *checked.Mutex(u64), job: Job, shared: checked.Arc(checked.Mutex(u64)), heap: *checked.Heap, gpa: checked.AssumeSend(std.mem.Allocator)) void {
    _ = counter;
    _ = job;
    _ = heap;
    _ = gpa;
    shared.release();
}

const Job = struct { id: u32, name: []const u8, hits: *std.atomic.Value(u32), next: ?*const Job };

test {
    var heap = checked.Heap.init(std.testing.allocator, .{});
    defer _ = heap.deinit();
    var counter: checked.Mutex(u64) = .init(0);
    var hits: std.atomic.Value(u32) = .init(0);
    const shared = try heap.arc(checked.Mutex(u64), .init(0));
    const job: Job = .{ .id = 1, .name = "x", .hits = &hits, .next = null };
    const t = try checked.spawn(.{}, work, .{ &counter, job, shared, &heap, checked.assumeSend(std.testing.allocator) });
    t.join();
}
