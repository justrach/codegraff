//! Locks that own the data they protect.
//!
//! The value inside a `Mutex` or `RwLock` is reached through the guard that
//! `lock`, `read` or `write` returns, and every use of a guard is checked: a
//! guard used or released after it was released is `LockNotHeld`. Waiting
//! for a `Mutex` the calling thread holds, or for an `RwLock` it holds for
//! writing, is `Deadlock`.
//!
//! Waiting spins briefly and then yields the processor. These locks favour
//! checking over throughput, and are not fair.
const std = @import("std");
const builtin = @import("builtin");
const thread = @import("checked_thread.zig");
const send = @import("checked_send.zig");
const describe = @import("checked_state.zig").describe;
const Violation = @import("checked_state.zig").Violation;

fn fail(err: Violation) noreturn {
    @branchHint(.cold);
    std.debug.print("\nchecked: {s}\n  this thread: #{d} (OS thread id {d})\n  detected at:\n", .{
        describe(err),
        thread.current(),
        std.Thread.getCurrentId(),
    });
    @panic("checked: concurrency violation");
}

/// Mutual exclusion around a `T` it owns.
pub fn Mutex(comptime T: type) type {
    return struct {
        /// Bit 0 is set while held. The rest counts how many times the lock
        /// has been taken, which tells a live guard from a released one.
        state: std.atomic.Value(u64) = .init(0),
        /// The checked number (`checked_thread.current`) of the holding thread, or 0.
        holder: std.atomic.Value(u32) = .init(0),
        /// The protected value. Reach it through `lock`; using it directly
        /// bypasses every check.
        unprotected: T,

        const Self = @This();
        const held: u64 = 1;
        pub const checked_kind: send.Kind = .mutex;
        pub const Child = T;

        pub fn init(value: T) Self {
            return .{ .unprotected = value };
        }

        /// Waits for the lock. The guard is the only way to the value;
        /// release it exactly once.
        pub fn lock(self: *Self) Guard {
            return self.tryLock() catch |err| fail(err);
        }

        /// `lock`, returning `error.Deadlock` instead of panicking when the
        /// calling thread already holds it. It still waits while another
        /// thread holds it.
        pub fn tryLock(self: *Self) Violation!Guard {
            const me = thread.current();
            var backoff: thread.Backoff = .{};
            var old = self.state.load(.monotonic);
            while (true) {
                if (old & held != 0) {
                    if (builtin.single_threaded or self.holder.load(.monotonic) == me) return error.Deadlock;
                    backoff.wait();
                    old = self.state.load(.monotonic);
                    continue;
                }
                const new = (old + 2) | held;
                old = self.state.cmpxchgWeak(old, new, .acquire, .monotonic) orelse {
                    self.holder.store(me, .monotonic);
                    return .{ .mutex = self, .state = new };
                };
            }
        }

        /// Proof of holding the lock.
        pub const Guard = struct {
            mutex: *Self,
            /// The mutex's state while this guard holds it.
            state: u64,

            pub const checked_kind: send.Kind = .lock_guard;

            /// The protected value. Do not keep the pointer past `release`.
            pub fn tryGet(g: Guard) Violation!*T {
                // The state token is shared by a copy. The holder is not.
                if (g.mutex.holder.load(.monotonic) != thread.current()) return error.LockNotHeld;
                if (g.mutex.state.load(.monotonic) != g.state) return error.LockNotHeld;
                return &g.mutex.unprotected;
            }

            pub fn get(g: Guard) *T {
                return g.tryGet() catch |err| fail(err);
            }

            pub fn tryRelease(g: Guard) Violation!void {
                const m = g.mutex;
                if (m.holder.load(.monotonic) != thread.current()) return error.LockNotHeld;
                if (m.state.load(.monotonic) != g.state) return error.LockNotHeld;
                m.holder.store(0, .monotonic);
                if (m.state.cmpxchgStrong(g.state, g.state & ~held, .release, .monotonic) != null) return error.LockNotHeld;
            }

            pub fn release(g: Guard) void {
                g.tryRelease() catch |err| fail(err);
            }
        };
    };
}

/// Many readers or one writer around a `T` it owns.
pub fn RwLock(comptime T: type) type {
    return struct {
        /// High 32 bits: the phase, bumped by each write lock and by each
        /// read lock taken while there were no readers. Bit 31: a writer
        /// holds it. Low 31 bits: one bit per live reader. A guard releases
        /// only its own bit, so a second release cannot drop another reader.
        state: std.atomic.Value(u64) = .init(0),
        /// The checked number (`checked_thread.current`) of the writing thread, or 0.
        writer: std.atomic.Value(u32) = .init(0),
        /// The protected value. Reach it through `read` or `write`; using it
        /// directly bypasses every check.
        unprotected: T,

        const Self = @This();
        const writer_bit: u64 = 1 << 31;
        const reader_mask: u64 = (1 << 31) - 1;
        const phase_one: u64 = 1 << 32;
        pub const checked_kind: send.Kind = .rwlock;
        pub const Child = T;

        pub fn init(value: T) Self {
            return .{ .unprotected = value };
        }

        /// Waits until no thread is writing. Any number of readers may hold
        /// the lock at once.
        pub fn read(self: *Self) ReadGuard {
            return self.tryRead() catch |err| fail(err);
        }

        /// `read`, returning `error.Deadlock` instead of panicking when the
        /// calling thread holds the lock for writing.
        pub fn tryRead(self: *Self) Violation!ReadGuard {
            const me = thread.current();
            var backoff: thread.Backoff = .{};
            var old = self.state.load(.monotonic);
            while (true) {
                if (old & writer_bit != 0) {
                    if (builtin.single_threaded or self.writer.load(.monotonic) == me) return error.Deadlock;
                    backoff.wait();
                    old = self.state.load(.monotonic);
                    continue;
                }
                const readers = old & reader_mask;
                if (readers == reader_mask) @panic("checked: too many readers of one RwLock");
                const slot: u6 = @intCast(@ctz(~readers & reader_mask));
                const bit: u64 = @as(u64, 1) << slot;
                const new = if (readers == 0) (old + phase_one) | bit else old | bit;
                old = self.state.cmpxchgWeak(old, new, .acquire, .monotonic) orelse
                    return .{ .lock = self, .phase = new >> 32, .slot = slot };
            }
        }

        /// Waits until no thread holds the lock, then holds it alone.
        pub fn write(self: *Self) WriteGuard {
            return self.tryWrite() catch |err| fail(err);
        }

        /// `write`, returning `error.Deadlock` instead of panicking when the
        /// calling thread already holds the lock for writing. Waiting while
        /// the calling thread holds it for reading is not detected.
        pub fn tryWrite(self: *Self) Violation!WriteGuard {
            const me = thread.current();
            var backoff: thread.Backoff = .{};
            var old = self.state.load(.monotonic);
            while (true) {
                if (old & (writer_bit | reader_mask) != 0) {
                    if (builtin.single_threaded) return error.Deadlock;
                    if (old & writer_bit != 0 and self.writer.load(.monotonic) == me) return error.Deadlock;
                    backoff.wait();
                    old = self.state.load(.monotonic);
                    continue;
                }
                const new = (old + phase_one) | writer_bit;
                old = self.state.cmpxchgWeak(old, new, .acquire, .monotonic) orelse {
                    self.writer.store(me, .monotonic);
                    return .{ .lock = self, .state = new };
                };
            }
        }

        /// Proof of holding the lock for reading.
        pub const ReadGuard = struct {
            lock: *Self,
            phase: u64,
            /// Which low bit of `state` this acquisition owns.
            slot: u6,

            pub const checked_kind: send.Kind = .lock_guard;

            fn bit(g: ReadGuard) u64 {
                return @as(u64, 1) << g.slot;
            }

            fn holds(g: ReadGuard, state: u64) bool {
                return state >> 32 == g.phase and state & writer_bit == 0 and state & g.bit() != 0;
            }

            /// The protected value, read-only. Do not keep the pointer past
            /// `release`.
            pub fn tryGet(g: ReadGuard) Violation!*const T {
                if (!g.holds(g.lock.state.load(.monotonic))) return error.LockNotHeld;
                return &g.lock.unprotected;
            }

            pub fn get(g: ReadGuard) *const T {
                return g.tryGet() catch |err| fail(err);
            }

            /// Clears this acquisition's bit. A second release, or a copy
            /// released after the first, is `LockNotHeld` and leaves every
            /// other reader holding the lock.
            pub fn tryRelease(g: ReadGuard) Violation!void {
                var old = g.lock.state.load(.monotonic);
                while (true) {
                    if (!g.holds(old)) return error.LockNotHeld;
                    old = g.lock.state.cmpxchgWeak(old, old & ~g.bit(), .release, .monotonic) orelse return;
                }
            }

            pub fn release(g: ReadGuard) void {
                g.tryRelease() catch |err| fail(err);
            }
        };

        /// Proof of holding the lock for writing.
        pub const WriteGuard = struct {
            lock: *Self,
            state: u64,

            pub const checked_kind: send.Kind = .lock_guard;

            /// The protected value. Do not keep the pointer past `release`.
            pub fn tryGet(g: WriteGuard) Violation!*T {
                if (g.lock.writer.load(.monotonic) != thread.current()) return error.LockNotHeld;
                if (g.lock.state.load(.monotonic) != g.state) return error.LockNotHeld;
                return &g.lock.unprotected;
            }

            pub fn get(g: WriteGuard) *T {
                return g.tryGet() catch |err| fail(err);
            }

            pub fn tryRelease(g: WriteGuard) Violation!void {
                const l = g.lock;
                if (l.writer.load(.monotonic) != thread.current()) return error.LockNotHeld;
                if (l.state.load(.monotonic) != g.state) return error.LockNotHeld;
                l.writer.store(0, .monotonic);
                if (l.state.cmpxchgStrong(g.state, g.state & ~writer_bit, .release, .monotonic) != null) return error.LockNotHeld;
            }

            pub fn release(g: WriteGuard) void {
                g.tryRelease() catch |err| fail(err);
            }
        };
    };
}
