//! `Arc` (counted shared ownership across threads) and `Region` (an arena
//! whose handles go stale together on `reset` or `deinit`), on the heap in
//! `checked_core.zig`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const send = @import("checked_send.zig");
const word = @import("checked_state.zig");
const Violation = word.Violation;
const count_mask = word.count_mask;
const sameGen = word.sameGen;
const stateFor = word.stateFor;
const addRef = word.addRef;
const dropRef = word.dropRef;

pub fn Regions(comptime threaded: bool) type {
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

        /// Shared ownership of one `T` by any number of threads. `clone` adds a
        /// reference and `release` drops one; the last release frees the value.
        /// Through an `Arc` the value is read-only, unless `T` is safe to use from
        /// many threads at once (`checked.isSync`), such as a `checked.Mutex`:
        /// `Arc(Mutex(T))` is how to share mutable state.
        ///
        /// References are counted, not tracked one by one, so releasing the same
        /// copy twice drops another holder's reference. Once the count reaches
        /// zero every use is `UseAfterFree` and every release `DoubleFree`.
        pub fn Arc(comptime T: type) type {
            needsThreads("Arc");
            if (@sizeOf(T) == 0) @compileError("checked.Arc needs a type with a size, got " ++ @typeName(T));
            if (send.problem(T)) |issue| @compileError("checked.Arc(" ++ @typeName(T) ++ "): the value is shared between threads, but " ++ issue);
            return struct {
                slot: *Slot,
                gen: u64,

                const Self = @This();
                pub const checked_kind: send.Kind = .arc;
                pub const Child = T;
                /// What `get` returns: `*T` when `T` is safe to use from many
                /// threads at once, otherwise `*const T`.
                pub const Ptr = if (send.isSync(T)) *T else *const T;

                /// The value, for as long as this reference is held.
                pub fn tryGet(self: Self) Violation!Ptr {
                    const state = self.slot.state.load(.acquire);
                    if (!sameGen(state, self.gen) or state & count_mask == 0) return error.UseAfterFree;
                    if (self.slot.gen.load(.monotonic) != self.gen) return error.UseAfterFree;
                    return @ptrCast(@alignCast(self.slot.ptr));
                }

                pub fn get(self: Self) Ptr {
                    return self.tryGet() catch |err| fail(self.slot, self.gen, err);
                }

                /// Adds a reference. Release each one exactly once.
                pub fn tryClone(self: Self) Violation!Self {
                    if (self.slot.gen.load(.monotonic) != self.gen) return error.UseAfterFree;
                    _ = try update(self.slot, self.gen, addRef, true);
                    return self;
                }

                pub fn clone(self: Self) Self {
                    return self.tryClone() catch |err| fail(self.slot, self.gen, err);
                }

                /// Drops this reference, freeing the value if it was the last one.
                pub fn tryRelease(self: Self) Violation!void {
                    return self.releaseImpl(@returnAddress());
                }

                pub fn release(self: Self) void {
                    self.releaseImpl(@returnAddress()) catch |err| fail(self.slot, self.gen, err);
                }

                fn releaseImpl(self: Self, ra: usize) Violation!void {
                    if (self.slot.gen.load(.monotonic) != self.gen) return error.DoubleFree;
                    const old = try update(self.slot, self.gen, dropRef, true);
                    if (old & count_mask == 1) core.heapRetire(self.slot.heap, self.slot, self.gen, ra);
                }

                /// References currently held, or 0 once the value has been freed.
                pub fn refCount(self: Self) usize {
                    const state = self.slot.state.load(.monotonic);
                    if (!sameGen(state, self.gen) or self.slot.gen.load(.monotonic) != self.gen) return 0;
                    return @intCast(state & count_mask);
                }
            };
        }

        /// An arena tied to a `Heap`. Handles made from it are checked against the
        /// region's generation, so anything kept across `reset` or `deinit` is caught.
        /// `Region` is itself a small copyable handle. It and everything made from
        /// it belong to one thread; move them with `transfer` and `claim`.
        pub const Region = struct {
            slot: *Slot,
            gen: u64,

            pub const checked_kind: send.Kind = .region;
            pub const checked_local = !threaded;

            fn arena(self: Region) Violation!*std.heap.ArenaAllocator {
                try admitOwned(self.slot, self.gen);
                return @ptrCast(@alignCast(self.slot.ptr));
            }

            fn arenaOrFail(self: Region) *std.heap.ArenaAllocator {
                return self.arena() catch |err| fail(self.slot, self.gen, err);
            }

            pub fn isAlive(self: Region) bool {
                return isCurrent(self.slot, self.gen);
            }

            pub fn create(self: Region, comptime T: type, value: T) Allocator.Error!RegionRef(T) {
                const p = try self.arenaOrFail().allocator().create(T);
                p.* = value;
                return .{ .ptr = p, .slot = self.slot, .gen = self.gen };
            }

            pub fn alloc(self: Region, comptime T: type, n: usize) Allocator.Error!RegionSlice(T) {
                const items = try self.arenaOrFail().allocator().alloc(T, n);
                return .{ .ptr = items, .slot = self.slot, .gen = self.gen };
            }

            pub fn dupe(self: Region, comptime T: type, src: []const T) Allocator.Error!RegionSlice(T) {
                const items = try self.arenaOrFail().allocator().dupe(T, src);
                return .{ .ptr = items, .slot = self.slot, .gen = self.gen };
            }

            /// Unchecked escape hatch for APIs that need a plain `Allocator`. Memory
            /// obtained this way is not tracked, and the allocator must stay on the
            /// region's thread.
            pub fn allocator(self: Region) Allocator {
                return self.arenaOrFail().allocator();
            }

            /// Frees everything allocated so far. Handles made before the reset go
            /// stale; this `Region` value is updated and stays usable.
            pub fn reset(self: *Region) void {
                const a = self.arenaOrFail();
                _ = a.reset(.free_all);
                const slot = self.slot;
                slot.state.store(stateFor(self.gen + 1), .monotonic);
                core.heapSetFreeTrace(slot.heap, slot, @returnAddress());
                slot.gen.store(self.gen + 1, .release);
                self.gen += 1;
            }

            pub fn tryDeinit(self: Region) Violation!void {
                return self.deinitImpl(@returnAddress());
            }

            pub fn deinit(self: Region) void {
                self.deinitImpl(@returnAddress()) catch |err| fail(self.slot, self.gen, err);
            }

            fn deinitImpl(self: Region, ra: usize) Violation!void {
                admitOwned(self.slot, self.gen) catch |err| return freeError(err);
                self.slot.state.store(stateFor(self.gen + 1), .monotonic);
                core.heapRetire(self.slot.heap, self.slot, self.gen, ra);
            }

            /// Hands the region, and everything made from it, over to whichever
            /// thread next calls `claim`.
            pub fn tryTransfer(self: Region) Violation!void {
                needsThreads("transfer()");
                return transferSlot(self.slot, self.gen);
            }

            pub fn transfer(self: Region) void {
                needsThreads("transfer()");
                transferSlot(self.slot, self.gen) catch |err| fail(self.slot, self.gen, err);
            }

            pub fn tryClaim(self: Region) Violation!void {
                needsThreads("claim()");
                return claimSlot(self.slot, self.gen);
            }

            pub fn claim(self: Region) void {
                needsThreads("claim()");
                claimSlot(self.slot, self.gen) catch |err| fail(self.slot, self.gen, err);
            }
        };

        /// Checked pointer into a `Region`.
        pub fn RegionRef(comptime T: type) type {
            return RegionHandle(*T);
        }

        /// Checked slice into a `Region`.
        pub fn RegionSlice(comptime T: type) type {
            return RegionHandle([]T);
        }

        fn RegionHandle(comptime P: type) type {
            return struct {
                ptr: P,
                slot: *Slot,
                gen: u64,

                const Self = @This();
                const is_slice = @typeInfo(P).pointer.size == .slice;
                pub const Child = @typeInfo(P).pointer.child;
                pub const checked_kind: send.Kind = .region_handle;
                pub const checked_local = !threaded;

                pub fn isAlive(self: Self) bool {
                    return isCurrent(self.slot, self.gen);
                }

                pub fn tryGet(self: Self) Violation!P {
                    try admitOwned(self.slot, self.gen);
                    return self.ptr;
                }

                pub fn get(self: Self) P {
                    return self.tryGet() catch |err| fail(self.slot, self.gen, err);
                }

                pub fn tryAt(self: Self, index: usize) Violation!*Child {
                    if (!is_slice) @compileError("at() is only for RegionSlice");
                    const items = try self.tryGet();
                    if (index >= items.len) return error.IndexOutOfBounds;
                    return &items[index];
                }

                pub fn at(self: Self, index: usize) *Child {
                    return self.tryAt(index) catch |err| fail(self.slot, self.gen, err);
                }
            };
        }
    };
}
