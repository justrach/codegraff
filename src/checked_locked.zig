//! `Locked(T)`: a lock that owns the value it protects, over `std.Io.Mutex`.
//!
//! The value is reached only through the guard `lock` returns, and every use
//! of a guard is checked: one used or released after its release is
//! `LockNotHeld`, and taking the lock again on the thread that holds it is
//! `Deadlock` (an `Io.Mutex` would otherwise hang). Unlike `checked.Mutex`,
//! a waiter parks instead of spinning, so a `Locked` may be held across I/O
//! (a blocking write to stdout, say), and it carries a condition variable:
//! `Guard.wait` releases the lock while it waits for `signal` or `broadcast`.
const std = @import("std");
const Io = std.Io;
const thread = @import("checked_thread.zig");
const send = @import("checked_send.zig");
const word = @import("checked_state.zig");
const Violation = word.Violation;

fn fail(err: Violation) noreturn {
    @branchHint(.cold);
    std.debug.print("\nchecked: {s}\n  this thread: #{d} (OS thread id {d})\n  detected at:\n", .{
        word.describe(err),
        thread.current(),
        std.Thread.getCurrentId(),
    });
    @panic("checked: concurrency violation");
}

pub fn Locked(comptime T: type) type {
    return struct {
        mutex: Io.Mutex = .init,
        cond: Io.Condition = .init,
        /// Odd while held. Bumped under the mutex by every lock and release,
        /// so a guard's copy tells whether it is still the live one.
        epoch: std.atomic.Value(u64) = .init(0),
        /// The checked number of the holding thread, or 0.
        holder: std.atomic.Value(u32) = .init(0),
        /// The protected value. Reach it through `lock`; using it directly
        /// bypasses every check.
        unprotected: T,

        const Self = @This();
        pub const checked_kind: send.Kind = .mutex;
        pub const Child = T;

        pub fn init(value: T) Self {
            return .{ .unprotected = value };
        }

        /// Waits for the lock (parking, not spinning). Release the guard
        /// exactly once.
        pub fn lock(self: *Self, io: Io) Guard {
            return self.tryLock(io) catch |err| fail(err);
        }

        /// `lock`, returning `error.Deadlock` instead of panicking when the
        /// calling thread already holds it.
        pub fn tryLock(self: *Self, io: Io) Violation!Guard {
            const me = thread.current();
            if (self.holder.load(.monotonic) == me) return error.Deadlock;
            self.mutex.lockUncancelable(io);
            return self.enter(me);
        }

        /// The lock if it is free right now, without waiting.
        pub fn tryLockNow(self: *Self) ?Guard {
            if (!self.mutex.tryLock()) return null;
            return self.enter(thread.current());
        }

        fn enter(self: *Self, me: u32) Guard {
            self.holder.store(me, .monotonic);
            const epoch = self.epoch.load(.monotonic) + 1;
            self.epoch.store(epoch, .monotonic);
            return .{ .locked = self, .epoch = epoch };
        }

        /// Wakes one thread waiting in `Guard.wait`.
        pub fn signal(self: *Self, io: Io) void {
            self.cond.signal(io);
        }

        /// Wakes every thread waiting in `Guard.wait`.
        pub fn broadcast(self: *Self, io: Io) void {
            self.cond.broadcast(io);
        }

        /// Proof of holding the lock.
        pub const Guard = struct {
            locked: *Self,
            /// The lock's epoch while this guard holds it.
            epoch: u64,

            pub const checked_kind: send.Kind = .lock_guard;

            fn holds(g: Guard) bool {
                return g.locked.epoch.load(.monotonic) == g.epoch and g.locked.holder.load(.monotonic) == thread.current();
            }

            /// The protected value. Do not keep the pointer past `release`
            /// or across `wait`.
            pub fn tryGet(g: Guard) Violation!*T {
                if (!g.holds()) return error.LockNotHeld;
                return &g.locked.unprotected;
            }

            pub fn get(g: Guard) *T {
                return g.tryGet() catch |err| fail(err);
            }

            pub fn tryRelease(g: Guard, io: Io) Violation!void {
                if (!g.holds()) return error.LockNotHeld;
                const l = g.locked;
                l.holder.store(0, .monotonic);
                l.epoch.store(g.epoch + 1, .monotonic);
                l.mutex.unlock(io);
            }

            pub fn release(g: Guard, io: Io) void {
                g.tryRelease(io) catch |err| fail(err);
            }

            /// Releases the lock until `signal` or `broadcast` wakes this
            /// thread, then holds it again. Spurious wakeups happen: wait in a
            /// loop on the condition. This guard stays the live one; copies
            /// of it taken before the wait do not.
            pub fn tryWait(g: *Guard, io: Io) Violation!void {
                if (!g.holds()) return error.LockNotHeld;
                const l = g.locked;
                const me = l.holder.load(.monotonic);
                l.holder.store(0, .monotonic);
                l.epoch.store(g.epoch + 1, .monotonic);
                l.cond.waitUncancelable(io, &l.mutex);
                g.* = l.enter(me);
            }

            pub fn wait(g: *Guard, io: Io) void {
                g.tryWait(io) catch |err| fail(err);
            }
        };
    };
}

const testing = std.testing;
const builtin = @import("builtin");

test "locked: guards are checked and relocking on the holding thread is a deadlock" {
    const io = testing.io;
    var l: Locked(u32) = .init(1);
    const g = l.lock(io);
    g.get().* += 1;
    try testing.expectError(error.Deadlock, l.tryLock(io));
    g.release(io);
    try testing.expectError(error.LockNotHeld, g.tryGet());
    try testing.expectError(error.LockNotHeld, g.tryRelease(io));
    const again = l.lock(io);
    // An old guard stays dead while the lock is held again.
    try testing.expectError(error.LockNotHeld, g.tryGet());
    try testing.expectEqual(@as(u32, 2), again.get().*);
    again.release(io);
}

test "locked: many threads, one consistent value" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const io = testing.io;
    const Pair = struct { a: u64 = 0, b: u64 = 0 };
    var l: Locked(Pair) = .init(.{});
    var ts: [6]std.Thread = undefined;
    for (&ts) |*t| t.* = try std.Thread.spawn(.{}, struct {
        fn run(lk: *Locked(Pair), tio: Io) void {
            for (0..5_000) |_| {
                const g = lk.lock(tio);
                g.get().a += 1;
                g.get().b += 1;
                g.release(tio);
            }
        }
    }.run, .{ &l, io });
    for (ts) |t| t.join();
    const g = l.lock(io);
    defer g.release(io);
    try testing.expectEqual(@as(u64, 30_000), g.get().a);
    try testing.expectEqual(g.get().a, g.get().b);
}

test "locked: wait releases the lock until a signal" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const io = testing.io;
    var l: Locked(?u32) = .init(null);
    const t = try std.Thread.spawn(.{}, struct {
        fn run(lk: *Locked(?u32), tio: Io) void {
            const g = lk.lock(tio);
            g.get().* = 7;
            g.release(tio);
            lk.signal(tio);
        }
    }.run, .{ &l, io });
    var g = l.lock(io);
    const before = g;
    while (g.get().* == null) g.wait(io);
    try testing.expectEqual(@as(?u32, 7), g.get().*);
    if (before.epoch != g.epoch) try testing.expectError(error.LockNotHeld, before.tryGet());
    g.release(io);
    t.join();
}

test "locked: a guard copied onto another thread cannot use the lock" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const io = testing.io;
    var l: Locked(u32) = .init(1);
    const g = l.lock(io);
    var leaked = std.atomic.Value(bool).init(false);
    const t = try std.Thread.spawn(.{}, struct {
        fn run(guard: Locked(u32).Guard, tio: Io, flag: *std.atomic.Value(bool)) void {
            if (guard.tryGet()) |_| {
                flag.store(true, .release);
            } else |_| if (guard.tryRelease(tio)) |_| {
                flag.store(true, .release);
            } else |_| return;
        }
    }.run, .{ g, io, &leaked });
    t.join();
    try testing.expect(!leaked.load(.acquire));
    try testing.expectEqual(@as(u32, 1), g.get().*);
    g.release(io);
}

test "locked: send checks treat it like a mutex" {
    comptime {
        std.debug.assert(send.isSync(Locked(u32)));
        std.debug.assert(send.isSend(*Locked(u32)));
        std.debug.assert(!send.isSend(*Locked([]u8)));
        std.debug.assert(!send.isSend(Locked(u32).Guard));
    }
}
