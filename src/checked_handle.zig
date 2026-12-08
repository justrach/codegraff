//! Checked handles to heap allocations: `Box`, `Ref`, `Buf`, `BufRef` and
//! the borrow guards `Shared` and `Mut`. Every access goes through a
//! generation check against the slot in `checked_core.zig`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const thread = @import("checked_thread.zig");
const send = @import("checked_send.zig");
const word = @import("checked_state.zig");
const Violation = word.Violation;
const borrow_bits = word.borrow_bits;
const exclusive_bit = word.exclusive_bit;
const sameGen = word.sameGen;
const addShared = word.addShared;
const addExclusive = word.addExclusive;
const dropShared = word.dropShared;
const dropExclusive = word.dropExclusive;
const endGen = word.endGen;

pub fn Handles(comptime threaded: bool) type {
    return struct {
        const core = @import("checked_core.zig").Core(threaded);
        const Slot = core.Slot;
        const Heap = core.Heap;
        const fail = core.fail;
        const admit = core.admit;
        const admitOwned = core.admitOwned;
        const update = core.update;
        const isCurrent = core.isCurrent;
        const freeError = core.freeError;
        const needsThreads = core.needsThreads;
        const transferSlot = core.transferSlot;
        const claimSlot = core.claimSlot;
        const shareSlot = core.shareSlot;
        const checks_thread = core.checks_thread;
        const me = core.me;

        const Shape = enum { one, many };

        /// Owning handle to a single `T`. Whoever holds the `Box` must `destroy` it.
        pub fn Box(comptime T: type) type {
            return Handle(T, .one, true);
        }

        /// Non-owning handle to a single `T`. Never dangles silently: access after
        /// the owner frees it is reported.
        pub fn Ref(comptime T: type) type {
            return Handle(T, .one, false);
        }

        /// Owning handle to a run of `T`. `resize` invalidates every other handle
        /// and borrow, which is what catches pointers held across a reallocation.
        pub fn Buf(comptime T: type) type {
            return Handle(T, .many, true);
        }

        /// Non-owning handle to a run of `T`.
        pub fn BufRef(comptime T: type) type {
            return Handle(T, .many, false);
        }

        /// Shared (read-only) borrow of a `Box(T)`. Any number may be active at once.
        pub fn Shared(comptime T: type) type {
            return Guard(*const T, false);
        }

        /// Exclusive borrow of a `Box(T)`. Nothing else may touch the value until
        /// it is released.
        pub fn Mut(comptime T: type) type {
            return Guard(*T, true);
        }

        fn Guard(comptime P: type, comptime exclusive: bool) type {
            return struct {
                ptr: P,
                slot: *Slot,
                gen: u64,

                const Self = @This();
                pub const checked_kind: send.Kind = .borrow_guard;
                pub const checked_local = !threaded;

                /// Ends the borrow. On an allocation that is not shared, only the
                /// owning thread may release it.
                pub fn tryRelease(self: Self) Violation!void {
                    const slot = self.slot;
                    if (!threaded and checks_thread and slot.owner.load(.monotonic) != me()) return error.WrongThread;
                    if (slot.gen.load(.monotonic) != self.gen) return error.BorrowNotActive;
                    const owner = if (threaded) slot.owner.load(.acquire) else undefined;
                    const contended = threaded and owner == thread.shared;
                    if (threaded and !contended and owner != me()) return error.WrongThread;
                    _ = try update(slot, self.gen, if (exclusive) dropExclusive else dropShared, contended);
                }

                pub fn release(self: Self) void {
                    self.tryRelease() catch |err| fail(self.slot, self.gen, err);
                }
            };
        }

        fn Handle(comptime T: type, comptime shape: Shape, comptime owning: bool) type {
            if (@sizeOf(T) == 0) @compileError("checked handles need a type with a size, got " ++ @typeName(T));
            return struct {
                slot: *Slot,
                gen: u64,

                const Self = @This();
                pub const View = if (shape == .one) *T else []T;
                pub const ConstView = if (shape == .one) *const T else []const T;
                pub const SharedGuard = Guard(ConstView, false);
                pub const MutGuard = Guard(View, true);
                pub const Weak = Handle(T, shape, false);
                pub const checked_kind: send.Kind = .handle;
                pub const checked_local = !threaded;
                pub const Child = T;

                fn view(self: Self) View {
                    const slot = self.slot;
                    return switch (shape) {
                        .one => @ptrCast(@alignCast(slot.ptr)),
                        .many => @as([*]T, @ptrCast(@alignCast(slot.ptr)))[0..@divExact(slot.bytes.load(.monotonic), @sizeOf(T))],
                    };
                }

                /// True while the allocation this handle was made for is still valid.
                pub fn isAlive(self: Self) bool {
                    return isCurrent(self.slot, self.gen);
                }

                /// A non-owning handle to the same allocation.
                pub fn ref(self: Self) Weak {
                    return .{ .slot = self.slot, .gen = self.gen };
                }

                /// Read-write access for immediate use. Fails if any borrow is active,
                /// on any thread but the owner, and on a shared allocation.
                /// Do not keep the returned pointer; hold the handle instead.
                pub fn tryGet(self: Self) Violation!View {
                    if (try admit(self.slot, self.gen)) return error.SharedWithoutBorrow;
                    if (self.slot.state.load(.monotonic) & borrow_bits != 0) return error.BorrowConflict;
                    return self.view();
                }

                pub fn get(self: Self) View {
                    return self.tryGet() catch |err| fail(self.slot, self.gen, err);
                }

                /// Read-only access for immediate use. Fails under an exclusive
                /// borrow, on any thread but the owner, and on a shared allocation.
                pub fn tryPeek(self: Self) Violation!ConstView {
                    if (try admit(self.slot, self.gen)) return error.SharedWithoutBorrow;
                    if (self.slot.state.load(.monotonic) & exclusive_bit != 0) return error.BorrowConflict;
                    return self.view();
                }

                pub fn peek(self: Self) ConstView {
                    return self.tryPeek() catch |err| fail(self.slot, self.gen, err);
                }

                /// Starts a shared borrow. While any are active the value cannot be
                /// mutated, resized or destroyed. On a shared allocation any thread
                /// may borrow.
                pub fn tryBorrow(self: Self) Violation!SharedGuard {
                    const contended = try admit(self.slot, self.gen);
                    _ = try update(self.slot, self.gen, addShared, contended);
                    return .{ .ptr = self.view(), .slot = self.slot, .gen = self.gen };
                }

                pub fn borrow(self: Self) SharedGuard {
                    return self.tryBorrow() catch |err| fail(self.slot, self.gen, err);
                }

                /// Starts an exclusive borrow. Until released, every other access to
                /// the value, from any thread, is a violation.
                pub fn tryBorrowMut(self: Self) Violation!MutGuard {
                    const contended = try admit(self.slot, self.gen);
                    _ = try update(self.slot, self.gen, addExclusive, contended);
                    return .{ .ptr = self.view(), .slot = self.slot, .gen = self.gen };
                }

                pub fn borrowMut(self: Self) MutGuard {
                    return self.tryBorrowMut() catch |err| fail(self.slot, self.gen, err);
                }

                /// Number of elements. On a shared allocation this needs no borrow.
                pub fn len(self: Self) usize {
                    if (shape != .many) @compileError("len() is only for Buf and BufRef");
                    return self.lenImpl() catch |err| fail(self.slot, self.gen, err);
                }

                fn lenImpl(self: Self) Violation!usize {
                    const slot = self.slot;
                    if (!try admit(slot, self.gen)) {
                        if (slot.state.load(.monotonic) & exclusive_bit != 0) return error.BorrowConflict;
                        return @divExact(slot.bytes.load(.monotonic), @sizeOf(T));
                    }
                    // A resize on another thread moves the state on before it
                    // stores the new length.
                    const bytes = slot.bytes.load(.acquire);
                    if (!sameGen(slot.state.load(.monotonic), self.gen)) return error.UseAfterFree;
                    return @divExact(bytes, @sizeOf(T));
                }

                /// Bounds-checked element access.
                pub fn tryAt(self: Self, index: usize) Violation!*T {
                    if (shape != .many) @compileError("at() is only for Buf and BufRef");
                    const items = try self.tryGet();
                    if (index >= items.len) return error.IndexOutOfBounds;
                    return &items[index];
                }

                pub fn at(self: Self, index: usize) *T {
                    return self.tryAt(index) catch |err| fail(self.slot, self.gen, err);
                }

                /// Changes the element count, always into fresh memory. This handle
                /// is updated; every other handle to the old memory goes stale.
                /// New elements are undefined.
                pub fn tryResize(self: *Self, n: usize) (Violation || Allocator.Error)!void {
                    if (shape != .many) @compileError("resize() is only for Buf");
                    if (!owning) @compileError("BufRef is non-owning; resize through the Buf");
                    return self.resizeImpl(n, @returnAddress());
                }

                pub fn resize(self: *Self, n: usize) Allocator.Error!void {
                    if (shape != .many) @compileError("resize() is only for Buf");
                    if (!owning) @compileError("BufRef is non-owning; resize through the Buf");
                    self.resizeImpl(n, @returnAddress()) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => |v| fail(self.slot, self.gen, v),
                    };
                }

                fn resizeImpl(self: *Self, n: usize, ra: usize) (Violation || Allocator.Error)!void {
                    const slot = self.slot;
                    const contended = try admit(slot, self.gen);
                    if (slot.state.load(.monotonic) & borrow_bits != 0) return error.FreeWhileBorrowed;
                    const heap = slot.heap;
                    const bytes = std.math.mul(usize, n, @sizeOf(T)) catch return error.OutOfMemory;
                    const new_ptr = core.heapLockedAlloc(heap, @max(bytes, 1), slot.alignment, ra) orelse return error.OutOfMemory;
                    _ = update(slot, self.gen, endGen, contended) catch |err| {
                        core.heapLockedFree(heap, new_ptr[0..@max(bytes, 1)], slot.alignment, ra);
                        return err;
                    };
                    const keep = @min(bytes, slot.bytes.load(.monotonic));
                    @memcpy(new_ptr[0..keep], slot.ptr[0..keep]);
                    core.heapReleaseMemory(heap, slot);
                    core.heapSetFreeTrace(heap, slot, ra);
                    slot.ptr = new_ptr;
                    slot.bytes.store(bytes, .release);
                    slot.gen.store(self.gen + 1, .release);
                    self.gen += 1;
                }

                pub fn tryDestroy(self: Self) Violation!void {
                    if (!owning) @compileError("this handle is non-owning; destroy the Box or Buf it came from");
                    return self.destroyImpl(@returnAddress());
                }

                /// Frees the allocation. Every handle to it, including this one,
                /// becomes stale. On a shared allocation any thread may destroy it
                /// once nothing is borrowed.
                pub fn destroy(self: Self) void {
                    if (!owning) @compileError("this handle is non-owning; destroy the Box or Buf it came from");
                    self.destroyImpl(@returnAddress()) catch |err| fail(self.slot, self.gen, err);
                }

                fn destroyImpl(self: Self, ra: usize) Violation!void {
                    const slot = self.slot;
                    const contended = admit(slot, self.gen) catch |err| return freeError(err);
                    _ = update(slot, self.gen, endGen, contended) catch |err| return freeError(err);
                    core.heapRetire(slot.heap, slot, self.gen, ra);
                }

                /// Hands the allocation over to whichever thread next calls `claim`.
                /// Until then no thread may use it, this one included. Fails while
                /// anything is borrowed.
                pub fn tryTransfer(self: Self) Violation!void {
                    needsThreads("transfer()");
                    if (!owning) @compileError("this handle is non-owning; transfer the Box or Buf it came from");
                    return transferSlot(self.slot, self.gen);
                }

                pub fn transfer(self: Self) void {
                    needsThreads("transfer()");
                    if (!owning) @compileError("this handle is non-owning; transfer the Box or Buf it came from");
                    transferSlot(self.slot, self.gen) catch |err| fail(self.slot, self.gen, err);
                }

                /// Makes the calling thread the owner of an allocation handed over
                /// with `transfer`. Claiming one's own allocation does nothing.
                pub fn tryClaim(self: Self) Violation!void {
                    needsThreads("claim()");
                    if (!owning) @compileError("this handle is non-owning; claim the Box or Buf it came from");
                    return claimSlot(self.slot, self.gen);
                }

                pub fn claim(self: Self) void {
                    needsThreads("claim()");
                    if (!owning) @compileError("this handle is non-owning; claim the Box or Buf it came from");
                    claimSlot(self.slot, self.gen) catch |err| fail(self.slot, self.gen, err);
                }

                /// Lets every thread borrow the allocation, and destroy or resize it
                /// when nothing is borrowed. From then on `get`, `peek` and `at` are
                /// refused on every thread, this one included, because the pointers
                /// they return cannot be checked against other threads. Permanent
                /// for this allocation.
                pub fn tryShare(self: Self) Violation!void {
                    needsThreads("share()");
                    if (!owning) @compileError("this handle is non-owning; share the Box or Buf it came from");
                    return shareSlot(self.slot, self.gen);
                }

                pub fn share(self: Self) void {
                    needsThreads("share()");
                    if (!owning) @compileError("this handle is non-owning; share the Box or Buf it came from");
                    shareSlot(self.slot, self.gen) catch |err| fail(self.slot, self.gen, err);
                }
            };
        }
    };
}
