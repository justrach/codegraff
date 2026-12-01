//! Thread identity and waiting, shared by the heap and the locks.
const std = @import("std");
const builtin = @import("builtin");

/// Owner of an allocation handed off with `transfer` and not yet claimed.
pub const in_transit: usize = 0;
/// Owner of an allocation that any thread may borrow.
pub const shared: usize = std.math.maxInt(usize);

threadlocal var current_id: u32 = 0;
var next_id: std.atomic.Value(u32) = .init(1);

/// The checked types' number for the calling thread: assigned on first use, starting
/// at 1, and never reused within the process. Reports name threads by it.
pub fn current() u32 {
    const id = current_id;
    if (id != 0) return id;
    return assign();
}

fn assign() u32 {
    @branchHint(.cold);
    const id = next_id.fetchAdd(1, .monotonic);
    if (id == std.math.maxInt(u32)) @panic("checked: thread numbers exhausted");
    current_id = id;
    return id;
}

/// Identifies the calling thread among the threads alive right now, from
/// the thread pointer register where the target has one. Cheaper than
/// `current`, but a thread that has exited may share its value with a
/// later one. Never 0.
pub inline fn pointer() usize {
    if (builtin.single_threaded) return 1;
    switch (builtin.os.tag) {
        // With libc linked, libc owns thread-local storage and std's own
        // accessor is unavailable; the marker's address serves instead.
        .linux => if (!builtin.link_libc) return std.os.linux.tls.getThreadPointer(),
        .macos, .ios, .tvos, .watchos, .visionos => if (builtin.cpu.arch == .aarch64) {
            // The low bits may hold the CPU number.
            return asm ("mrs %[ret], tpidrro_el0"
                : [ret] "=r" (-> usize),
            ) & ~@as(usize, 7);
        },
        else => {},
    }
    return @intFromPtr(&pointer_marker);
}

threadlocal var pointer_marker: u8 = 0;

/// The methods of `std.atomic.Value` the checked heap uses, without atomicity,
/// for state only one thread ever touches.
pub fn Plain(comptime T: type) type {
    return struct {
        raw: T,

        const Self = @This();
        const Order = std.builtin.AtomicOrder;

        pub fn init(value: T) Self {
            return .{ .raw = value };
        }

        pub inline fn load(self: *const Self, comptime _: Order) T {
            return self.raw;
        }

        pub inline fn store(self: *Self, value: T, comptime _: Order) void {
            self.raw = value;
        }

        pub inline fn fetchAdd(self: *Self, operand: T, comptime _: Order) T {
            defer self.raw += operand;
            return self.raw;
        }

        pub inline fn fetchSub(self: *Self, operand: T, comptime _: Order) T {
            defer self.raw -= operand;
            return self.raw;
        }

        pub inline fn cmpxchgWeak(self: *Self, expected: T, new: T, comptime _: Order, comptime _: Order) ?T {
            if (self.raw != expected) return self.raw;
            self.raw = new;
            return null;
        }
    };
}

/// Prints who may use an allocation, next to the calling thread.
pub fn printOwnership(owner: usize) void {
    switch (owner) {
        in_transit => std.debug.print("  owner: none; it was handed off with transfer() and the receiving thread has not called claim()\n", .{}),
        shared => std.debug.print("  owner: shared between threads (reach it through borrow() or borrowMut())\n", .{}),
        else => std.debug.print("  owner: thread #{d}\n", .{owner}),
    }
    std.debug.print("  this thread: #{d} (OS thread id {d})\n", .{ current(), std.Thread.getCurrentId() });
}

/// Spins briefly, then yields the processor, while waiting for another
/// thread to change a word.
pub const Backoff = struct {
    rounds: u8 = 0,

    pub fn wait(b: *Backoff) void {
        if (b.rounds < 7) {
            for (0..@as(u32, 1) << @intCast(b.rounds)) |_| std.atomic.spinLoopHint();
            b.rounds += 1;
        } else {
            std.Thread.yield() catch {};
        }
    }
};

/// A lock for short critical sections that never block on anything else.
pub const SpinLock = struct {
    locked: std.atomic.Value(bool) = .init(false),

    pub fn lock(l: *SpinLock) void {
        var backoff: Backoff = .{};
        while (l.locked.swap(true, .acquire)) {
            while (l.locked.load(.monotonic)) backoff.wait();
        }
    }

    pub fn unlock(l: *SpinLock) void {
        l.locked.store(false, .release);
    }
};

test "thread numbers are distinct and stable" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const here = current();
    try std.testing.expectEqual(here, current());
    var there: u32 = 0;
    const t = try std.Thread.spawn(.{}, struct {
        fn run(out: *u32) void {
            out.* = current();
        }
    }.run, .{&there});
    t.join();
    try std.testing.expect(there != here and there != in_transit and there != shared);
}

test "thread pointers differ between live threads" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const here = pointer();
    try std.testing.expectEqual(here, pointer());
    var there: usize = 0;
    const t = try std.Thread.spawn(.{}, struct {
        fn run(out: *usize) void {
            out.* = pointer();
        }
    }.run, .{&there});
    t.join();
    // This thread was alive throughout, so the two cannot coincide.
    try std.testing.expect(there != here and there != 0);
}
