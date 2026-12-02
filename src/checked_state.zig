//! The errors the checked types report, and the per-allocation state word
//! (generation and borrow count) every check reads. See `checked.zig`.
const std = @import("std");

pub const Violation = error{
    /// The allocation was freed, resized, or its region was reset or closed.
    UseAfterFree,
    /// `destroy` or `deinit` was called on something already released.
    DoubleFree,
    /// The access overlaps an active borrow that excludes it.
    BorrowConflict,
    /// Destroying or resizing while borrows are still active.
    FreeWhileBorrowed,
    /// Index past the end of a `Buf` or `RegionSlice`.
    IndexOutOfBounds,
    /// A borrow guard was released twice.
    BorrowNotActive,
    /// The allocation belongs to another thread, or was handed off with
    /// `transfer` and has not been claimed yet.
    WrongThread,
    /// `get`, `peek` or `at` on a shared allocation. They return a bare
    /// pointer that other threads' borrows cannot see; borrow instead.
    SharedWithoutBorrow,
    /// A lock guard was used or released after it was released.
    LockNotHeld,
    /// The calling thread is waiting for a lock it already holds.
    Deadlock,
};

pub fn describe(err: Violation) []const u8 {
    return switch (err) {
        error.UseAfterFree => "use after free: this handle's memory was freed, resized, or its region was reset",
        error.DoubleFree => "double free: this handle was already released",
        error.BorrowConflict => "borrow conflict: access overlaps an active borrow",
        error.FreeWhileBorrowed => "free while borrowed: borrows of this allocation are still active",
        error.IndexOutOfBounds => "index out of bounds",
        error.BorrowNotActive => "borrow released twice",
        error.WrongThread => "wrong thread: this allocation belongs to another thread",
        error.SharedWithoutBorrow => "unchecked access to a shared allocation: use borrow() or borrowMut(), not get(), peek() or at()",
        error.LockNotHeld => "lock guard used or released after it was released",
        error.Deadlock => "deadlock: this thread is waiting for a lock it already holds",
    };
}

pub const trace_frames = 12;

pub const Trace = struct {
    addrs: [trace_frames]usize = undefined,
    len: u8 = 0,

    pub fn capture(enabled: bool, first_address: usize) Trace {
        var t: Trace = .{};
        if (!enabled) return t;
        const st = std.debug.captureCurrentStackTrace(.{ .first_address = first_address }, &t.addrs);
        t.len = @intCast(@min(st.return_addresses.len, trace_frames));
        return t;
    }

    pub fn dump(t: *const Trace) void {
        if (t.len == 0) {
            std.debug.print("    (no trace captured)\n", .{});
            return;
        }
        var copy = t.*;
        const st: std.debug.StackTrace = .{ .return_addresses = copy.addrs[0..copy.len], .skipped = .none };
        std.debug.dumpStackTrace(&st);
    }
};

pub const Kind = enum(u8) { free, one, many, region, arc };

/// A slot's `state` word: the low 32 bits of its generation, then the
/// exclusive-borrow bit, then the shared-borrow count (an `Arc`'s reference
/// count). They change together, so a borrow and a free racing on two
/// threads cannot both succeed.
pub const count_mask: u64 = (1 << 31) - 1;
pub const exclusive_bit: u64 = 1 << 31;
pub const borrow_bits: u64 = exclusive_bit | count_mask;

pub fn stateFor(gen: u64) u64 {
    return gen << 32;
}

pub fn sameGen(state: u64, gen: u64) bool {
    return state >> 32 == gen & 0xffff_ffff;
}

pub fn addShared(state: u64, gen: u64) Violation!u64 {
    if (!sameGen(state, gen)) return error.UseAfterFree;
    if (state & exclusive_bit != 0) return error.BorrowConflict;
    if (state & count_mask == count_mask) @panic("checked: too many borrows of one allocation");
    return state + 1;
}

pub fn addExclusive(state: u64, gen: u64) Violation!u64 {
    if (!sameGen(state, gen)) return error.UseAfterFree;
    if (state & borrow_bits != 0) return error.BorrowConflict;
    return state | exclusive_bit;
}

pub fn dropShared(state: u64, gen: u64) Violation!u64 {
    if (!sameGen(state, gen) or state & exclusive_bit != 0 or state & count_mask == 0) return error.BorrowNotActive;
    return state - 1;
}

pub fn dropExclusive(state: u64, gen: u64) Violation!u64 {
    if (!sameGen(state, gen) or state & exclusive_bit == 0) return error.BorrowNotActive;
    return state & ~exclusive_bit;
}

pub fn endGen(state: u64, gen: u64) Violation!u64 {
    if (!sameGen(state, gen)) return error.UseAfterFree;
    if (state & borrow_bits != 0) return error.FreeWhileBorrowed;
    return stateFor(gen + 1);
}

pub fn addRef(state: u64, gen: u64) Violation!u64 {
    if (!sameGen(state, gen) or state & count_mask == 0) return error.UseAfterFree;
    if (state & count_mask == count_mask) @panic("checked: Arc reference count overflow");
    return state + 1;
}

pub fn dropRef(state: u64, gen: u64) Violation!u64 {
    if (!sameGen(state, gen) or state & count_mask == 0) return error.DoubleFree;
    if (state & count_mask == 1) return stateFor(gen + 1);
    return state - 1;
}
